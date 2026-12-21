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
        "ap_guide", "ap_prepare", "ap_reduce", "ap_tiles", "ap_dilate", "ap_gather", "ap_probe", "ap_bright", "ap_streak", "ap_composite"
    ]

    /// Stills and the viewfinder get their own queue and CIContext, so developing a photo cannot block live frames.
    private struct Lane {
        let queue: MTLCommandQueue
        let context: CIContext
        let live: Bool
    }

    private let device: MTLDevice?
    private var stillLane: Lane?
    private var liveLane: Lane?
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var psos: [String: MTLComputePipelineState] = [:]

    /// 1×1 stand-in for passes whose optional input is absent.
    private var blackTexture: MTLTexture?

    private let maskLock = NSLock()
    private var cachedMasks: [Bool: (key: MaskKey, texture: MTLTexture, mean: Float)] = [:]

    // Lights found in a recent viewfinder frame; one frame of lag instead of a GPU round trip per frame
    private let liveLock = NSLock()
    private let lightQueue = DispatchQueue(label: "com.xpanleica.aperture.lights", qos: .userInitiated)
    private var liveLights: ApertureLightMap?
    private var liveLightsTexture: MTLTexture?
    private var liveLightsTime: CFAbsoluteTime = 0
    private var liveLightsSize = (0, 0)
    /// Bumped by `resetLiveCaches`, so a probe still on the GPU cannot bring old lights back.
    private var liveLightsGeneration = 0
    private var lightsBusy = false
    private var slowestLiveFrame = 0.0
    private var lastStillTime = 0.0
    private var lastError: String?

    /// One line for Settings > hardware report.
    var diagnostics: String {
        liveLock.withLock {
            String(format: "slowest viewfinder frame %.0f ms · last photo %.1f s · %@", slowestLiveFrame * 1000, lastStillTime, lastError ?? "no GPU errors")
        }
    }

    var isReady: Bool { psos.count == Self.kernelNames.count }

    private init() {
        device = LeicaApkEngine.shared.device
        guard let dev = device else { return }
        func lane(live: Bool) -> Lane? {
            guard let q = dev.makeCommandQueue() else { return nil }
            return Lane(queue: q, context: CIContext(mtlDevice: dev, options: [
                .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
                .workingFormat: CIFormat.RGBAh,
                .cacheIntermediates: false
            ]), live: live)
        }
        stillLane = lane(live: false)
        liveLane = lane(live: true)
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
    func apply(to input: CIImage, params: ApertureParams, iso: Float, exposureSec: Double, lensAperture: Double, isPreview: Bool) -> CIImage {
        guard params.enabled, isReady, let lane = isPreview ? liveLane : stillLane else { return input }
        let started = CFAbsoluteTimeGetCurrent()
        defer {
            let t = CFAbsoluteTimeGetCurrent() - started
            liveLock.withLock { if isPreview { slowestLiveFrame = max(slowestLiveFrame, t) } else { lastStillTime = t } }
        }
        let e = input.extent
        let w = Int(e.width.rounded()), h = Int(e.height.rounded())
        guard w > 64, h > 64, w <= 16384, h <= 16384 else { return input }

        let optics = ApertureOptics.resolve(params)
        let wantsBokeh = optics.blurFraction * Double(max(w, h)) > 1.5
        let wantsStars = optics.rayStrength > 0.01
        if isPreview && !wantsBokeh { ApertureDepthEstimator.shared.clearLiDAR() }
        guard wantsBokeh || wantsStars else { return input }

        let estimator = ApertureDepthEstimator.shared
        let scene: ApertureDepthEstimator.Scene? = !wantsBokeh ? nil
            : (isPreview ? estimator.previewScene(for: input, params: params) : estimator.analyzeStill(input, params: params))
        guard scene != nil || wantsStars else { return input }

        return autoreleasepool {
            render(input, width: w, height: h, params: params, optics: optics, scene: scene, stars: wantsStars, iso: iso,
                   ev100: ApertureLightMap.ev100(iso: iso, exposureSec: exposureSec, aperture: lensAperture), lane: lane)
        } ?? input
    }

    /// Forgets everything carried over between viewfinder frames. Call when the effect is switched off or the lens changes.
    func resetLiveCaches() {
        liveLock.withLock {
            liveLights = nil
            liveLightsTexture = nil
            liveLightsTime = 0
            liveLightsGeneration += 1
        }
    }

    // MARK: Rendering

    private func render(
        _ input: CIImage, width w: Int, height h: Int, params: ApertureParams, optics: ApertureOptics,
        scene: ApertureDepthEstimator.Scene?, stars: Bool, iso: Float, ev100: Float, lane: Lane
    ) -> CIImage? {
        let isPreview = lane.live
        // Half-float keeps RAW highlight headroom; very large frames drop to 8-bit to stay clear of jetsam
        let format: MTLPixelFormat = w * h > 20_000_000 ? .bgra8Unorm : .rgba16Float
        guard let src = renderToTexture(input, width: w, height: h, format: format, lane: lane),
              let out = texture(w, h, format),
              let black = blackTexture else { return nil }
        let lights = lightTexture(src: src, ev100: ev100, lane: lane)

        let rotation = (params.rotationDeg + (isPreview ? params.viewfinderRotationDeg : 0)) * .pi / 180
        var u = Uniforms()
        u.aspect = Float(w) / Float(h)
        u.seed = isPreview ? 0 : Float.random(in: 0..<512)

        var blurred: MTLTexture = black
        if let scene = scene {
            let (hw, hh) = ApertureOptics.bokehBuffer(width: w, height: h)
            u.halfW = Float(hw)
            u.halfH = Float(hh)
            u.maxRadius = Float(optics.blurFraction) * Float(max(hw, hh))
            u.focus = scene.focus
            u.catEye = Float(optics.catEye)
            u.taps = isPreview ? 96 : 600
            // Re-add roughly the sensor noise the blur averaged away
            u.grain = isPreview ? 0 : min(0.020, 0.0035 * (max(iso, 50) / 100).squareRoot())
            guard let mask = maskTexture(style: params.style, roundness: optics.roundness, rotation: rotation, live: isPreview),
                  let b = renderBokeh(src: src, lights: lights ?? black, scene: scene, mask: mask.texture, maskMean: mask.mean, black: black,
                                      uniforms: &u, width: hw, height: hh, strips: isPreview ? 1 : 16, lane: lane) else { return nil }
            blurred = b
            u.hasBokeh = 1
        }

        var starTex: MTLTexture = black
        if stars, let lights = lights {
            let directions = ApertureMask.rayDirections(spec: params.style.spec, rotation: rotation)
            if let s = renderStars(src: src, lights: lights, directions: directions, lane: lane) {
                starTex = s
                u.rayStrength = Float(optics.rayStrength)
            }
        }

        guard let cb = lane.queue.makeCommandBuffer() else { return nil }
        encode(cb, "ap_composite", [src, blurred, starTex, out], w, h) { enc in
            enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        }
        guard finish(cb, lane, last: true) else { return nil }
        return LeicaApkEngine.shared.textureToCIImage(out, origin: input.extent.origin)
    }

    private func renderBokeh(
        src: MTLTexture, lights: MTLTexture, scene: ApertureDepthEstimator.Scene, mask: MTLTexture, maskMean: Float, black: MTLTexture,
        uniforms u: inout Uniforms, width hw: Int, height hh: Int, strips: Int, lane: Lane
    ) -> MTLTexture? {
        let d = scene.depth
        let tw = max(1, (hw + 15) / 16), th = max(1, (hh + 15) / 16)
        let w1 = (hw + 1) / 2, h1 = (hh + 1) / 2, w2 = (w1 + 1) / 2, h2 = (h1 + 1) / 2
        guard let depthTex = texture(d.width, d.height, .r32Float, .shared),
              let guide = texture(d.width, d.height, .rgba16Float),
              let l0 = texture(hw, hh, .rgba16Float), let l1 = texture(w1, h1, .rgba16Float), let l2 = texture(w2, h2, .rgba16Float),
              let t0 = texture(tw, th, .r16Float), let t1 = texture(tw, th, .r16Float),
              let out = texture(hw, hh, .rgba16Float),
              let cb = lane.queue.makeCommandBuffer() else { return nil }
        d.values.withUnsafeBytes { p in
            depthTex.replace(region: MTLRegionMake2D(0, 0, d.width, d.height), mipmapLevel: 0, withBytes: p.baseAddress!, bytesPerRow: d.width * 4)
        }

        var matteTex = black
        if let matte = scene.personMatte {
            let mw = Int(matte.extent.width), mh = Int(matte.extent.height)
            if mw > 1, mh > 1, let t = renderToTexture(matte, width: mw, height: mh, format: .bgra8Unorm, lane: lane) {
                matteTex = t
                u.personLock = 1
            }
        }
        u.maskMean = maskMean
        var un = u
        let bind: (MTLComputeCommandEncoder) -> Void = { $0.setBytes(&un, length: MemoryLayout<Uniforms>.stride, index: 0) }

        encode(cb, "ap_guide", [src, depthTex, guide], d.width, d.height)
        encode(cb, "ap_prepare", [src, guide, matteTex, lights, l0], hw, hh, bind)
        encode(cb, "ap_reduce", [l0, l1], w1, h1)
        encode(cb, "ap_reduce", [l1, l2], w2, h2)
        encode(cb, "ap_tiles", [l2, t0], tw, th)
        encode(cb, "ap_dilate", [t0, t1], tw, th)
        guard finish(cb, lane) else { return nil }

        // Full-res gathers are split so no single command buffer can trip the GPU watchdog
        let rows = (hh + strips - 1) / strips
        for s in 0..<strips {
            let y0 = s * rows
            let count = min(rows, hh - y0)
            guard count > 0 else { break }
            guard let gcb = lane.queue.makeCommandBuffer() else { return nil }
            encode(gcb, "ap_gather", [l0, l1, l2, t1, mask, out], hw, count) { enc in
                bind(enc)
                var offset = UInt32(y0)
                enc.setBytes(&offset, length: 4, index: 1)
            }
            guard finish(gcb, lane) else { return nil }
        }
        return out
    }

    private func renderStars(
        src: MTLTexture, lights: MTLTexture, directions: [(x: Double, y: Double)], lane: Lane
    ) -> MTLTexture? {
        guard !directions.isEmpty else { return nil }
        let long = max(src.width, src.height)
        let target = lane.live ? 720 : 1440
        let scale = min(1, Double(target) / Double(long))
        let w = max(32, Int(Double(src.width) * scale)), h = max(32, Int(Double(src.height) * scale))
        guard let bright = texture(w, h, .rgba16Float),
              let a = texture(w, h, .rgba16Float), let b = texture(w, h, .rgba16Float),
              var acc = texture(w, h, .rgba16Float), var accNext = texture(w, h, .rgba16Float),
              let cb = lane.queue.makeCommandBuffer() else { return nil }
        encode(cb, "ap_bright", [src, lights, bright], w, h)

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
        return finish(cb, lane) ? acc : nil
    }

    /// e-folding ray length of 3% of the long edge at any buffer size.
    static func streakFalloff(longEdge: Int) -> Float { exp(-1 / (0.030 * Float(longEdge))) }
    /// Normalizes the streak sum so ray brightness does not depend on buffer resolution.
    static func streakGain(falloff: Float) -> Float { (1 - falloff) * 14 }

    // MARK: Lights

    /// Confidence map of real light sources, or nil when there are none.
    private func lightTexture(src: MTLTexture, ev100: Float, lane: Lane) -> MTLTexture? {
        let k = Float(ApertureLightMap.longEdge) / Float(max(src.width, src.height))
        let w = max(1, Int(Float(src.width) * k)), h = max(1, Int(Float(src.height) * k))
        if lane.live {
            let now = CFAbsoluteTimeGetCurrent()
            let (go, current, previous, generation): (Bool, MTLTexture?, [ApertureLight], Int) = liveLock.withLock {
                if now - liveLightsTime > 1 || liveLightsSize != (w, h) {
                    liveLights = nil
                    liveLightsTexture = nil
                }
                let g = !lightsBusy
                if g { lightsBusy = true }
                return (g, liveLightsTexture, liveLights?.lights ?? [], liveLightsGeneration)
            }
            guard go else { return current }
            guard let probe = texture(w, h, .rgba32Float, .shared), let cb = lane.queue.makeCommandBuffer() else {
                liveLock.withLock { lightsBusy = false }
                return current
            }
            encode(cb, "ap_probe", [src, probe], w, h)
            cb.addCompletedHandler { [self] done in
                // A failed pass leaves garbage in `probe`
                guard done.status == .completed, done.error == nil else {
                    liveLock.withLock { lightsBusy = false }
                    return
                }
                lightQueue.async { [self] in
                    var map = detect(probe, ev100: ev100, previous: previous)
                    liveLock.withLock {
                        guard generation == liveLightsGeneration else { lightsBusy = false; return }
                        // Fade instead of popping; stale cells are harmless because the pixel must also be bright
                        if let old = liveLights, old.mask.count == map.mask.count {
                            for i in map.mask.indices { map.mask[i] = max(map.mask[i], UInt8(Float(old.mask[i]) * 0.7)) }
                        }
                        liveLights = map
                        liveLightsTime = CFAbsoluteTimeGetCurrent()
                        liveLightsSize = (w, h)
                        liveLightsTexture = map.mask.contains { $0 > 3 } ? upload(map) : nil
                        lightsBusy = false
                    }
                }
            }
            cb.commit()
            return current
        }
        guard let probe = texture(w, h, .rgba32Float, .shared), let cb = lane.queue.makeCommandBuffer() else { return nil }
        encode(cb, "ap_probe", [src, probe], w, h)
        guard finish(cb, lane) else { return nil }
        let map = detect(probe, ev100: ev100)
        return map.lights.isEmpty ? nil : upload(map)
    }

    private func detect(_ probe: MTLTexture, ev100: Float, previous: [ApertureLight] = []) -> ApertureLightMap {
        var v = [Float](repeating: 0, count: probe.width * probe.height * 4)
        v.withUnsafeMutableBytes {
            probe.getBytes($0.baseAddress!, bytesPerRow: probe.width * 16, from: MTLRegionMake2D(0, 0, probe.width, probe.height), mipmapLevel: 0)
        }
        return ApertureLightMap.detect(probe: v, width: probe.width, height: probe.height, ev100: ev100, previousLights: previous)
    }

    private func upload(_ map: ApertureLightMap) -> MTLTexture? {
        let t = texture(map.width, map.height, .r8Unorm, .shared)
        t?.replace(region: MTLRegionMake2D(0, 0, map.width, map.height), mipmapLevel: 0, withBytes: map.mask, bytesPerRow: map.width)
        return t
    }

    // MARK: Helpers

    private func texture(_ w: Int, _ h: Int, _ format: MTLPixelFormat, _ storage: MTLStorageMode = .private) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = storage
        return device?.makeTexture(descriptor: d)
    }

    private func maskTexture(style: ApertureStyle, roundness: Double, rotation: Double, live: Bool) -> (texture: MTLTexture, mean: Float)? {
        let key = MaskKey(style: style, roundness: (roundness * 100).rounded() / 100, rotation: (rotation * 1000).rounded() / 1000)
        maskLock.lock()
        defer { maskLock.unlock() }
        if let c = cachedMasks[live], c.key == key { return (c.texture, c.mean) }
        let n = ApertureMask.size
        let bytes = ApertureMask.bake(spec: style.spec, roundness: key.roundness, rotation: key.rotation)
        guard let t = texture(n, n, .r8Unorm, .shared) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: bytes, bytesPerRow: n)
        let mean = Float(ApertureMask.meanOverDisc(bytes))
        cachedMasks[live] = (key, t, mean)
        return (t, mean)
    }

    private func renderToTexture(_ ci: CIImage, width: Int, height: Int, format: MTLPixelFormat, lane: Lane) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        d.storageMode = .private
        guard let tex = device?.makeTexture(descriptor: d), let cb = lane.queue.makeCommandBuffer() else { return nil }
        let e = ci.extent
        let dest = CIRenderDestination(width: width, height: height, pixelFormat: format, commandBuffer: cb, mtlTextureProvider: { tex })
        dest.colorSpace = colorSpace
        dest.isFlipped = true // top of the picture at row 0, matching LeicaApkEngine.textureToCIImage
        let shifted = ci.transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
        guard (try? lane.context.startTask(toRender: shifted, from: CGRect(x: 0, y: 0, width: width, height: height), to: dest, at: .zero)) != nil else { return nil }
        return finish(cb, lane) ? tex : nil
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

    /// Live frames only wait once, on their last pass: Metal already orders passes within a queue.
    private func finish(_ cb: MTLCommandBuffer, _ lane: Lane, last: Bool = false) -> Bool {
        cb.commit()
        if lane.live && !last { return true }
        cb.waitUntilCompleted()
        if let err = cb.error {
            NSLog("Aperture: GPU pass failed: \(err.localizedDescription)")
            liveLock.withLock { lastError = err.localizedDescription }
            return false
        }
        return true
    }
}
