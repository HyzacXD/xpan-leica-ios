import CoreGraphics
import CoreImage
import Foundation
import Metal

// MARK: - 2x sub-pixel shift-and-add for 12 MP Ultra Pixel bursts
//
// Hand shake places every frame at a slightly different sub-pixel position. Instead of enlarging frames and averaging
// them, each output pixel gathers the native pixels that really fell next to it. Works in horizontal strips: only the
// anchor is held as a full texture, moving frames are rendered one strip at a time and the result streams to a file.

final class SubPixelSuperResEngine: @unchecked Sendable {
    static let shared = SubPixelSuperResEngine()

    struct Frame {
        let image: CIImage          // native size, origin at zero
        let anchorToMoving: SRMatrix
        let gain: Float             // linear exposure match to the anchor
        let sharpness: Float
    }

    private static let stripHeight = 256 // output rows
    private static let labEdge = Double(ImagePipeline.labMasterEdge)

    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private var psos: [String: MTLComputePipelineState] = [:]

    var isReady: Bool { queue != nil && psos.count == SuperResShaders.kernelNames.count }

    private init() {
        device = LeicaApkEngine.shared.device
        queue = device?.makeCommandQueue()
        guard let dev = device else { return }
        do {
            let lib = try dev.makeLibrary(source: SuperResShaders.source, options: nil)
            for name in SuperResShaders.kernelNames {
                guard let fn = lib.makeFunction(name: name) else { NSLog("SuperRes: missing kernel \(name)"); continue }
                psos[name] = try dev.makeComputePipelineState(function: fn)
            }
        } catch {
            NSLog("SuperRes: shader compilation failed: \(error)")
        }
    }

    /// Merges `frames` into a picture twice the anchor's size plus a small ungraded copy for the Lab. nil on any GPU or disk failure.
    func merge2x(anchor: CIImage, frames: [Frame], iso: Float, context: CIContext, colorSpace: CGColorSpace) -> (image: CGImage, lab: CGImage)? {
        let w = Int(anchor.extent.width.rounded(.down)), h = Int(anchor.extent.height.rounded(.down))
        guard isReady, let dev = device, w > 64, h > 64, w <= 8192, h <= 8192 else { return nil }
        let outW = w * 2, outH = h * 2, stripH = Self.stripHeight
        let maxRows = SuperResGeometry.anchorRows(outputRows: stripH, stripH * 2, height: .max).count

        guard let anchorTex = colorTexture(w, h), let writer = StripImageWriter(width: outW, height: outH, labEdge: Self.labEdge, colorSpace: colorSpace),
              let acc = dev.makeBuffer(length: outW * stripH * 16, options: .storageModePrivate),
              let own = dev.makeBuffer(length: outW * stripH * 4, options: .storageModePrivate),
              let out = dev.makeBuffer(length: outW * stripH * 4, options: .storageModeShared),
              let tensor = texture(w, maxRows, .rgba16Float), let conf = texture(w, maxRows, .r8Unorm) else { return nil }
        for y in stride(from: 0, to: h, by: 512) {
            guard autoreleasepool(invoking: { upload(anchor, rows: y..<min(h, y + 512), into: anchorTex, atRow: y, context, colorSpace) }) else { return nil }
        }

        var u = SRUniforms()
        u.outWidth = UInt32(outW)
        // Same high-ISO tolerance as the resampling merge, capped so moving subjects never blend at night
        let isoBoost = max(1, min(1.5, (max(100, iso) / 100).squareRoot()))
        u.patchThr = 11 * isoBoost
        u.noise *= isoBoost * isoBoost
        var movTex: Pair?

        for y0 in stride(from: 0, to: outH, by: stripH) {
            let ok: Bool = autoreleasepool {
                let rows = min(stripH, outH - y0)
                let ar = SuperResGeometry.anchorRows(outputRows: y0, y0 + rows, height: h)
                u.outY0 = Float(y0)
                u.anchorY0 = Float(ar.lowerBound)

                // Anchor first: it defines the edge directions and the unit of coverage
                u.setMatrix(.identity)
                u.movY0 = 0; u.movRows = Float(h); u.movHeight = Float(h)
                u.gain = 1; u.sharp = 1; u.isAnchor = 1
                guard run({ cb in
                    guard let blit = cb.makeBlitCommandEncoder() else { return false }
                    blit.fill(buffer: acc, range: 0..<acc.length, value: 0)
                    blit.fill(buffer: own, range: 0..<own.length, value: 0)
                    blit.endEncoding()
                    return encode(cb, "sr_tensor_strip", [anchorTex.gamma, tensor], [], u, w, ar.count)
                        && encode(cb, "sr_splat_gather_2x", [anchorTex.linear, conf, tensor], [acc, own], u, outW, rows)
                }) else { return false }

                u.isAnchor = 0
                for f in frames {
                    let fh = Int(f.image.extent.height.rounded(.down)), fw = Int(f.image.extent.width.rounded(.down))
                    guard let mr = SuperResGeometry.movingRows(f.anchorToMoving, anchorRows: ar, width: w, height: fh) else { continue }
                    if movTex == nil || movTex!.gamma.width != fw || movTex!.gamma.height < mr.count { movTex = colorTexture(fw, mr.count + 32) }
                    guard let mov = movTex, upload(f.image, rows: mr, into: mov, atRow: 0, context, colorSpace) else { return false }
                    u.setMatrix(f.anchorToMoving)
                    u.movY0 = Float(mr.lowerBound); u.movRows = Float(mr.count); u.movHeight = Float(fh)
                    u.gain = f.gain; u.sharp = f.sharpness
                    guard run({ cb in
                        encode(cb, "sr_robustness_strip", [anchorTex.gamma, mov.gamma, conf], [], u, w, ar.count)
                            && encode(cb, "sr_splat_gather_2x", [mov.linear, conf, tensor], [acc, own], u, outW, rows)
                    }) else { return false }
                }
                guard run({ encode($0, "sr_finalize_strip", [anchorTex.linear], [acc, own, out], u, outW, rows) }) else { return false }
                return writer.append(out.contents(), rows: rows)
            }
            guard ok else { return nil }
        }
        return writer.finish()
    }

    // MARK: Helpers

    /// The same pixels seen as stored (gamma) and as linear light, decoded by the GPU's texture unit.
    private struct Pair { let gamma: MTLTexture; let linear: MTLTexture }

    private func colorTexture(_ w: Int, _ h: Int) -> Pair? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .pixelFormatView]
        d.storageMode = .shared
        guard let t = device?.makeTexture(descriptor: d), let l = t.makeTextureView(pixelFormat: .rgba8Unorm_srgb) else { return nil }
        return Pair(gamma: t, linear: l)
    }

    private func texture(_ w: Int, _ h: Int, _ format: MTLPixelFormat) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        return device?.makeTexture(descriptor: d)
    }

    /// Copies picture rows (counted from the top) into a texture. Only call while the GPU is not reading it.
    private func upload(_ ci: CIImage, rows: Range<Int>, into t: Pair, atRow y: Int, _ context: CIContext, _ colorSpace: CGColorSpace) -> Bool {
        let w = t.gamma.width, n = rows.count
        let height = ci.extent.height.rounded(.down)
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: w * n * 4, alignment: 64)
        defer { bytes.deallocate() }
        bytes.initializeMemory(as: UInt8.self, repeating: 0, count: w * n * 4)
        context.render(ci, toBitmap: bytes, rowBytes: w * 4,
                       bounds: CGRect(x: 0, y: height - CGFloat(rows.upperBound), width: CGFloat(w), height: CGFloat(n)), format: .RGBA8, colorSpace: colorSpace)
        t.gamma.replace(region: MTLRegionMake2D(0, y, w, n), mipmapLevel: 0, withBytes: bytes, bytesPerRow: w * 4)
        return true
    }

    private func encode(_ cb: MTLCommandBuffer, _ kernel: String, _ textures: [MTLTexture], _ buffers: [MTLBuffer], _ uniforms: SRUniforms, _ w: Int, _ h: Int) -> Bool {
        guard let pso = psos[kernel], let enc = cb.makeComputeCommandEncoder() else { return false }
        enc.setComputePipelineState(pso)
        for (i, t) in textures.enumerated() { enc.setTexture(t, index: i) }
        var u = uniforms
        enc.setBytes(&u, length: MemoryLayout<SRUniforms>.stride, index: 0)
        for (i, b) in buffers.enumerated() { enc.setBuffer(b, offset: 0, index: i + 1) }
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        return true
    }

    private func run(_ body: (MTLCommandBuffer) -> Bool) -> Bool {
        guard let cb = queue?.makeCommandBuffer(), body(cb) else { return false }
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error { NSLog("SuperRes: GPU pass failed: \(err.localizedDescription)") }
        return cb.status == .completed
    }
}

/// Streams RGBA rows into an unlinked temporary file, so a 48 MP result costs evictable file pages instead of 195 MB of
/// memory, and draws a small copy along the way.
private final class StripImageWriter {
    private let width: Int, height: Int
    private let colorSpace: CGColorSpace
    private var fd: Int32
    private let lab: CGContext
    private var y = 0

    init?(width: Int, height: Int, labEdge: Double, colorSpace: CGColorSpace) {
        let s = min(1, labEdge / Double(max(width, height)))
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("xpan_sr_\(UUID().uuidString).rgba").path
        guard let ctx = CGContext(data: nil, width: max(1, Int((Double(width) * s).rounded())), height: max(1, Int((Double(height) * s).rounded())),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let file = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard file >= 0 else { return nil }
        _ = unlink(path) // the space is freed as soon as the file is closed, even after a crash
        ctx.interpolationQuality = .high
        (self.width, self.height, self.colorSpace, self.fd, self.lab) = (width, height, colorSpace, file, ctx)
    }

    deinit { if fd >= 0 { _ = close(fd) } }

    func append(_ bytes: UnsafeRawPointer, rows: Int) -> Bool {
        let total = width * rows * 4
        var done = 0
        while done < total {
            let n = write(fd, bytes + done, total - done)
            if n > 0 { done += n } else if n < 0 && errno == EINTR { continue } else { return false }
        }
        // A copy, because CoreGraphics may keep the provider longer than this strip lives
        guard let provider = CGDataProvider(data: Data(bytes: bytes, count: total) as CFData), let strip = image(rows: rows, provider) else { return false }
        let k = Double(lab.height) / Double(height)
        let top = (Double(height - y) * k).rounded(), bottom = (Double(height - y - rows) * k).rounded()
        lab.draw(strip, in: CGRect(x: 0, y: bottom, width: Double(lab.width), height: max(1, top - bottom)))
        y += rows
        return true
    }

    func finish() -> (image: CGImage, lab: CGImage)? {
        let size = width * height * 4
        guard y == height, let map = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else { return nil }
        guard let provider = CGDataProvider(dataInfo: nil, data: map, size: size, releaseData: { _, p, n in _ = munmap(UnsafeMutableRawPointer(mutating: p), n) }) else {
            _ = munmap(map, size)
            return nil
        }
        guard let full = image(rows: height, provider), let small = lab.makeImage() else { return nil }
        return (full, small)
    }

    private func image(rows: Int, _ provider: CGDataProvider) -> CGImage? {
        CGImage(width: width, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
