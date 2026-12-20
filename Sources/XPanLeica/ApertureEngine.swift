import Foundation
import CoreImage
import CoreGraphics
import Metal

// MARK: - Aperture Simulation: Metal renderer
//
// Runs on the ungraded image, before `ImagePipeline.applyGrading`, so bokeh and sunstars inherit the film look,
// tone curve, halation and grain exactly as light through a real lens would.

final class ApertureEngine: @unchecked Sendable {
    static let shared = ApertureEngine()

    // Field order and types mirror the MSL structs (all scalar floats, so no padding surprises)
    private struct Uniforms {
        var halfW: Float = 0
        var halfH: Float = 0
        var maxRadius: Float = 0
        var focus: Float = 0
        var deadZone: Float = 0.08
        var fullAt: Float = 0.5
        var maskMean: Float = 1
        var catEye: Float = 0
        var personLock: Float = 0
        var highlight: Float = 9
        var taps: Float = 96
        var rayStrength: Float = 0
        var grain: Float = 0
        var seed: Float = 0
        var hasBokeh: Float = 0
        var aspect: Float = 1
    }

    private struct StreakUniforms {
        var dirX: Float
        var dirY: Float
        var stride: Float
        var falloff: Float
        var addAccum: Float
        var gain: Float
        var pad0: Float = 0
        var pad1: Float = 0
    }

    private struct MaskKey: Equatable {
        var style: ApertureStyle
        var roundness: Double
        var rotation: Double
    }

    private static let kernelNames = [
        "ap_guide", "ap_prepare", "ap_reduce", "ap_tiles", "ap_dilate", "ap_gather", "ap_bright", "ap_streak", "ap_composite"
    ]

    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let ciContext: CIContext?
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var psos: [String: MTLComputePipelineState] = [:]

    /// 1×1 stand-in for passes whose optional input is absent.
    private var blackTexture: MTLTexture?

    private let maskLock = NSLock()
    private var cachedMask: (key: MaskKey, texture: MTLTexture, mean: Float)?

    var isReady: Bool { psos.count == Self.kernelNames.count }

    private init() {
        device = LeicaApkEngine.shared.device
        queue = device?.makeCommandQueue()
        guard let dev = device else { ciContext = nil; return }
        ciContext = CIContext(mtlDevice: dev, options: [
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false
        ])
        if let t = texture(1, 1, .rgba8Unorm, .shared) {
            var zero: UInt32 = 0
            t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 4)
            blackTexture = t
        }
        do {
            let lib = try dev.makeLibrary(source: ApertureShaders.source, options: nil)
            for name in Self.kernelNames {
                guard let fn = lib.makeFunction(name: name) else { NSLog("Aperture: missing kernel \(name)"); continue }
                psos[name] = try dev.makeComputePipelineState(function: fn)
            }
        } catch {
            NSLog("Aperture: shader compilation failed: \(error)")
        }
    }

    // MARK: Public entry point

    /// Returns `input` untouched whenever the effect is off or cannot run.
    func apply(to input: CIImage, params: ApertureParams, iso: Float, isPreview: Bool) -> CIImage {
        guard params.enabled, isReady else { return input }
        let e = input.extent
        let w = Int(e.width.rounded()), h = Int(e.height.rounded())
        guard w > 64, h > 64, w <= 16384, h <= 16384 else { return input }

        let optics = ApertureOptics.resolve(params)
        let wantsBokeh = optics.blurFraction * Double(max(w, h)) > 1.5
        let wantsStars = optics.rayStrength > 0.01
        guard wantsBokeh || wantsStars else { return input }

        let estimator = ApertureDepthEstimator.shared
        let scene: ApertureDepthEstimator.Scene? = !wantsBokeh ? nil
            : (isPreview ? estimator.previewScene(for: input, params: params) : estimator.analyzeStill(input, params: params))
        guard scene != nil || wantsStars else { return input }

        return autoreleasepool {
            render(input, width: w, height: h, params: params, optics: optics, scene: scene, stars: wantsStars, iso: iso, isPreview: isPreview)
        } ?? input
    }

    // MARK: Rendering

    private func render(
        _ input: CIImage, width w: Int, height h: Int, params: ApertureParams, optics: ApertureOptics,
        scene: ApertureDepthEstimator.Scene?, stars: Bool, iso: Float, isPreview: Bool
    ) -> CIImage? {
        // Half-float keeps RAW highlight headroom; very large frames drop to 8-bit to stay clear of jetsam
        let format: MTLPixelFormat = w * h > 20_000_000 ? .bgra8Unorm : .rgba16Float
        guard let queue = queue,
              let src = renderToTexture(input, width: w, height: h, format: format),
              let out = texture(w, h, format),
              let black = blackTexture else { return nil }

        let rotation = (params.rotationDeg + (isPreview ? params.viewfinderRotationDeg : 0)) * .pi / 180
        var u = Uniforms()
        u.aspect = Float(w) / Float(h)
        u.seed = isPreview ? 0 : Float.random(in: 0..<512)

        var blurred: MTLTexture = black
        if let scene = scene {
            let hw = (w + 1) / 2, hh = (h + 1) / 2
            u.halfW = Float(hw)
            u.halfH = Float(hh)
            u.maxRadius = Float(optics.blurFraction) * Float(max(hw, hh))
            u.focus = scene.focus
            u.catEye = Float(optics.catEye)
            u.taps = isPreview ? 96 : 600
            // Re-add roughly the sensor noise the blur averaged away
            u.grain = isPreview ? 0 : min(0.020, 0.0035 * (max(iso, 50) / 100).squareRoot())
            guard let mask = maskTexture(style: params.style, roundness: optics.roundness, rotation: rotation),
                  let b = renderBokeh(src: src, scene: scene, mask: mask.texture, maskMean: mask.mean, black: black,
                                      uniforms: &u, width: hw, height: hh, strips: isPreview ? 1 : 8, queue: queue) else { return nil }
            blurred = b
            u.hasBokeh = 1
        }

        var starTex: MTLTexture = black
        if stars {
            let directions = ApertureMask.rayDirections(spec: params.style.spec, rotation: rotation)
            if let s = renderStars(src: src, directions: directions, uniforms: u, isPreview: isPreview, queue: queue) {
                starTex = s
                u.rayStrength = Float(optics.rayStrength)
            }
        }

        guard let cb = queue.makeCommandBuffer() else { return nil }
        encode(cb, "ap_composite", [src, blurred, starTex, out], w, h) { enc in
            enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        }
        guard finish(cb) else { return nil }
        return LeicaApkEngine.shared.textureToCIImage(out, origin: input.extent.origin)
    }

    private func renderBokeh(
        src: MTLTexture, scene: ApertureDepthEstimator.Scene, mask: MTLTexture, maskMean: Float, black: MTLTexture,
        uniforms u: inout Uniforms, width hw: Int, height hh: Int, strips: Int, queue: MTLCommandQueue
    ) -> MTLTexture? {
        let d = scene.depth
        let tw = max(1, (hw + 15) / 16), th = max(1, (hh + 15) / 16)
        let w1 = (hw + 1) / 2, h1 = (hh + 1) / 2, w2 = (w1 + 1) / 2, h2 = (h1 + 1) / 2
        guard let depthTex = texture(d.width, d.height, .r32Float, .shared),
              let guide = texture(d.width, d.height, .rgba16Float),
              let l0 = texture(hw, hh, .rgba16Float), let l1 = texture(w1, h1, .rgba16Float), let l2 = texture(w2, h2, .rgba16Float),
              let t0 = texture(tw, th, .r16Float), let t1 = texture(tw, th, .r16Float),
              let out = texture(hw, hh, .rgba16Float),
              let cb = queue.makeCommandBuffer() else { return nil }
        d.values.withUnsafeBytes { p in
            depthTex.replace(region: MTLRegionMake2D(0, 0, d.width, d.height), mipmapLevel: 0, withBytes: p.baseAddress!, bytesPerRow: d.width * 4)
        }

        var matteTex = black
        if let matte = scene.personMatte {
            let mw = Int(matte.extent.width), mh = Int(matte.extent.height)
            if mw > 1, mh > 1, let t = renderToTexture(matte, width: mw, height: mh, format: .bgra8Unorm) {
                matteTex = t
                u.personLock = 1
            }
        }
        u.maskMean = maskMean
        var un = u
        let bind: (MTLComputeCommandEncoder) -> Void = { $0.setBytes(&un, length: MemoryLayout<Uniforms>.stride, index: 0) }

        encode(cb, "ap_guide", [src, depthTex, guide], d.width, d.height)
        encode(cb, "ap_prepare", [src, guide, matteTex, l0], hw, hh, bind)
        encode(cb, "ap_reduce", [l0, l1], w1, h1)
        encode(cb, "ap_reduce", [l1, l2], w2, h2)
        encode(cb, "ap_tiles", [l2, t0], tw, th)
        encode(cb, "ap_dilate", [t0, t1], tw, th)
        guard finish(cb) else { return nil }

        // Full-res gathers are split so no single command buffer can trip the GPU watchdog
        let rows = (hh + strips - 1) / strips
        for s in 0..<strips {
            let y0 = s * rows
            let count = min(rows, hh - y0)
            guard count > 0 else { break }
            guard let gcb = queue.makeCommandBuffer() else { return nil }
            encode(gcb, "ap_gather", [l0, l1, l2, t1, mask, out], hw, count) { enc in
                bind(enc)
                var offset = UInt32(y0)
                enc.setBytes(&offset, length: 4, index: 1)
            }
            guard finish(gcb) else { return nil }
        }
        return out
    }

    private func renderStars(
        src: MTLTexture, directions: [(x: Double, y: Double)], uniforms: Uniforms, isPreview: Bool, queue: MTLCommandQueue
    ) -> MTLTexture? {
        guard !directions.isEmpty else { return nil }
        let long = max(src.width, src.height)
        let target = isPreview ? 720 : 1440
        let scale = min(1, Double(target) / Double(long))
        let w = max(32, Int(Double(src.width) * scale)), h = max(32, Int(Double(src.height) * scale))
        guard let bright = texture(w, h, .rgba16Float),
              let a = texture(w, h, .rgba16Float), let b = texture(w, h, .rgba16Float),
              var acc = texture(w, h, .rgba16Float), var accNext = texture(w, h, .rgba16Float),
              let cb = queue.makeCommandBuffer() else { return nil }
        var u = uniforms
        encode(cb, "ap_bright", [src, bright], w, h) { $0.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0) }

        let falloff = Self.streakFalloff(longEdge: max(w, h))
        let passes = 4
        for (index, d) in directions.enumerated() {
            var input = bright
            for pass in 0..<passes {
                let last = pass == passes - 1
                let output = last ? accNext : (pass % 2 == 0 ? a : b)
                var k = StreakUniforms(
                    dirX: Float(d.x), dirY: Float(d.y), stride: Float(1 << (2 * pass)), falloff: falloff,
                    addAccum: last && index > 0 ? 1 : 0, gain: last ? Self.streakGain(falloff: falloff) : 1
                )
                encode(cb, "ap_streak", [input, acc, output], w, h) { $0.setBytes(&k, length: MemoryLayout<StreakUniforms>.stride, index: 0) }
                input = output
            }
            swap(&acc, &accNext)
        }
        return finish(cb) ? acc : nil
    }

    /// e-folding ray length of 3% of the long edge at any buffer size.
    static func streakFalloff(longEdge: Int) -> Float { exp(-1 / (0.030 * Float(longEdge))) }
    /// Normalizes the streak sum so ray brightness does not depend on buffer resolution.
    static func streakGain(falloff: Float) -> Float { (1 - falloff) * 14 }

    // MARK: Helpers

    private func texture(_ w: Int, _ h: Int, _ format: MTLPixelFormat, _ storage: MTLStorageMode = .private) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = storage
        return device?.makeTexture(descriptor: d)
    }

    private func maskTexture(style: ApertureStyle, roundness: Double, rotation: Double) -> (texture: MTLTexture, mean: Float)? {
        let key = MaskKey(style: style, roundness: (roundness * 100).rounded() / 100, rotation: (rotation * 1000).rounded() / 1000)
        maskLock.lock()
        defer { maskLock.unlock() }
        if let c = cachedMask, c.key == key { return (c.texture, c.mean) }
        let n = ApertureMask.size
        let bytes = ApertureMask.bake(spec: style.spec, roundness: key.roundness, rotation: key.rotation)
        guard let t = texture(n, n, .r8Unorm, .shared) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: bytes, bytesPerRow: n)
        let mean = Float(ApertureMask.meanOverDisc(bytes))
        cachedMask = (key, t, mean)
        return (t, mean)
    }

    private func renderToTexture(_ ci: CIImage, width: Int, height: Int, format: MTLPixelFormat) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        d.storageMode = .private
        guard let ctx = ciContext, let tex = device?.makeTexture(descriptor: d), let cb = queue?.makeCommandBuffer() else { return nil }
        let e = ci.extent
        let dest = CIRenderDestination(width: width, height: height, pixelFormat: format, commandBuffer: cb, mtlTextureProvider: { tex })
        dest.colorSpace = colorSpace
        dest.isFlipped = true // top of the picture at row 0, matching LeicaApkEngine.textureToCIImage
        let shifted = ci.transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
        guard (try? ctx.startTask(toRender: shifted, from: CGRect(x: 0, y: 0, width: width, height: height), to: dest, at: .zero)) != nil else { return nil }
        return finish(cb) ? tex : nil
    }

    private func encode(
        _ cb: MTLCommandBuffer, _ kernel: String, _ textures: [MTLTexture], _ w: Int, _ h: Int,
        _ configure: ((MTLComputeCommandEncoder) -> Void)? = nil
    ) {
        guard let pso = psos[kernel], let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(pso)
        for (i, t) in textures.enumerated() { enc.setTexture(t, index: i) }
        configure?(enc)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
    }

    private func finish(_ cb: MTLCommandBuffer) -> Bool {
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error {
            NSLog("Aperture: GPU pass failed: \(err.localizedDescription)")
            return false
        }
        return true
    }
}
