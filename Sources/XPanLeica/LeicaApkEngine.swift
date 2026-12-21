import Foundation
import UIKit
import CoreImage
import CoreGraphics
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph

// MARK: - Scene Stats & Exact FilmTone Formulas (Verbatim port of classes11.dex & classes13.dex from leica.apk)

struct LeicaSceneMetrics {
    var p10: Float = 0.08
    var p50: Float = 0.45
    var p998: Float = 0.96
    var estimatedCCT: Float = 5200.0
    var estimatedLux: Float = 400.0
    var wbGainR: Float = 1.0
    var wbGainG: Float = 1.0
    var wbGainB: Float = 1.0
    var isDaylight: Bool = true
    var isIndoor: Bool = false
    var iso: Float = 100.0
    var exposureSec: Double = 1.0 / 120.0
    var dynamicRange: Float = 30.0

    @inline(__always)
    static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        guard edge1 != edge0 else { return x >= edge1 ? 1.0 : 0.0 }
        let t = max(0.0, min(1.0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// Exact FilmTone.denoise(iso) from classes11.dex
    static func filmDenoise(iso: Float) -> Float {
        guard iso.isFinite && iso > 0 else { return 0.0 }
        return smoothstep(400.0, 2400.0, iso)
    }

    /// Exact FilmTone.detailStrength(hist, iso) from classes11.dex
    static func filmDetailStrength(p50: Float, iso: Float) -> Float {
        let sIso: Float = (iso.isFinite && iso > 0) ? smoothstep(400.0, 1600.0, iso) : 0.40
        return (1.0 - sIso) * 0.12 * smoothstep(0.08, 0.35, p50)
    }

    /// Exact FilmTone.gamma(hist, iso) from classes11.dex
    static func filmGamma(p50: Float, iso: Float) -> Float {
        let darkF = 1.0 - smoothstep(0.18, 0.55, p50)
        let isoF: Float = (iso.isFinite && iso > 0) ? smoothstep(200.0, 1600.0, iso) : 0.0
        return 1.08 + darkF * (0.14 - 0.07 * isoF)
    }

    /// Exact FilmTone.whitePoint(hist) from classes11.dex
    static func filmWhitePoint(p10: Float, p998: Float) -> Float {
        if p998 >= 0.82 && p998 < 0.98 && (p998 - p10) >= 0.25 {
            return max(0.90, p998 + 0.015)
        }
        return 1.0
    }

    /// Exact LeicaDaylight.isDaylight(iso, expNs) from classes13.dex: iso in 1..64 && expNs in 1..12_000_000 (12ms)
    static func daylightFlag(iso: Float, exposureSec: Double) -> Bool {
        let expNs = Int64((exposureSec * 1_000_000_000.0).rounded())
        return iso > 0 && iso <= 64.0 && expNs > 0 && expNs <= 12_000_000
    }

    /// Exact LeicaDaylight.isIndoor(iso, expNs) from classes13.dex: iso >= 160 || expNs >= 12_000_000
    static func indoorFlag(iso: Float, exposureSec: Double) -> Bool {
        let expNs = Int64((exposureSec * 1_000_000_000.0).rounded())
        return iso >= 160.0 || expNs >= 12_000_000
    }

    /// Exact LeicaDaylight.finish HDR gainmap ratioMax (classes13.dex)
    var hdrGainmapRatioMax: Float {
        isIndoor ? 1.0 : 1.06
    }
}

// MARK: - Genuine leica.apk Core Processing Engine
// Verbatim ports of: FilmInput (classes11), m9_distill.onnx (aspect-fit + two-stage Resize MPSGraph),
// B43Tone (libb43tone.so), LeicaDaylight (classes13), M3Mono (classes24), PreviewTone (classes15), MadridShader (frag_madrid.c)

final class LeicaApkEngine {
    static let shared = LeicaApkEngine()

    static let modeM9Legendary = 1
    static let modeM9Vibrant   = 2
    static let modeM3Monopan   = 3

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let ciContext: CIContext
    private let previewCIContext: CIContext
    private let previewRenderLock = NSLock()
    private let captureRenderLock = NSLock()
    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Compiled Metal compute pipelines
    private var filmInputPSO: MTLComputePipelineState?
    private var m9ApplyPSO: MTLComputePipelineState?
    private var leicaDaylightPSO: MTLComputePipelineState?
    private var m3MonoPSO: MTLComputePipelineState?
    private var madridFinishPSO: MTLComputePipelineState?
    private var previewLmLookPSO: MTLComputePipelineState?

    // Exact B43Tone 17^3 3D LUT loaded directly from libb43tone.so .rodata (b43tone_lut17.bin)
    private(set) var b43Cube: CubePayload?

    // Genuine m9_distill.onnx weights (654,684 B exact float32 tensors) + per-aspect-ratio compiled MPSGraph cache!
    private struct M9ShapeKey: Hashable {
        let width: Int
        let height: Int
    }
    private struct CompiledM9Graph {
        let graph: MPSGraph
        let lowresPh: MPSGraphTensor
        let grid12MidOut: MPSGraphTensor // Two-stage Resize Stage 1: [1, 12, H/4, W/4]
        let res3Out: MPSGraphTensor      // [1, 3, H/4, W/4]
        let lowW: Int
        let lowH: Int
    }
    private var m9WeightsBlob: Data?
    private let graphCacheLock = NSLock()
    private var m9GraphCache: [M9ShapeKey: CompiledM9Graph] = [:]
    private var isM9Loaded = false

    // Live viewfinder cache for m9_distill (synchronous first-frame warm-up + async refresh every ~0.22s)
    private let previewLock = NSLock()
    private var cachedGridA0: MTLTexture?
    private var cachedGridA1: MTLTexture?
    private var cachedGridA2: MTLTexture?
    private var cachedResTex: MTLTexture?
    private var cachedShapeKey: M9ShapeKey?
    private var lastInferTime: CFAbsoluteTime = 0
    private var inferBusy = false
    private let inferQueue = DispatchQueue(label: "com.xpanleica.m9distill", qos: .userInitiated)
    private var frameCounter: Float = 0

    var isNeuralModelReady: Bool { isM9Loaded }

    private init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        if let d = dev {
            let opts: [CIContextOption: Any] = [
                .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
                .workingFormat: CIFormat.RGBAh,
                .cacheIntermediates: false
            ]
            self.ciContext = CIContext(mtlDevice: d, options: opts)
            self.previewCIContext = CIContext(mtlDevice: d, options: opts)
        } else {
            self.ciContext = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB()])
            self.previewCIContext = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB()])
        }

        compileMetalShaders()
        loadB43ToneCube()
        loadM9DistillWeights()
    }

    // MARK: - 1. Load Exact B43Tone 17x17x17 Delta LUT (libb43tone.so .rodata)

    private func loadB43ToneCube() {
        guard let url = Bundle.module.url(forResource: "b43tone_lut17", withExtension: "bin", subdirectory: "leica_engine"),
              let raw = try? Data(contentsOf: url),
              raw.count == 17 * 17 * 17 * 3 else {
            return
        }

        let dim = 17
        var floats = [Float](repeating: 1.0, count: dim * dim * dim * 4)
        let inv16: Float = 1.0 / 16.0
        let inv255: Float = 1.0 / 255.0

        var dst = 0
        raw.withUnsafeBytes { ptr in
            let bytes = ptr.bindMemory(to: Int8.self)
            for bi in 0..<dim {
                let b0 = Float(bi) * inv16
                for gi in 0..<dim {
                    let g0 = Float(gi) * inv16
                    for ri in 0..<dim {
                        let r0 = Float(ri) * inv16
                        let src = ((ri * dim + gi) * dim + bi) * 3
                        let dr = Float(bytes[src]) * inv255
                        let dg = Float(bytes[src + 1]) * inv255
                        let db = Float(bytes[src + 2]) * inv255
                        floats[dst] = max(0, min(1, r0 + dr))
                        floats[dst + 1] = max(0, min(1, g0 + dg))
                        floats[dst + 2] = max(0, min(1, b0 + db))
                        floats[dst + 3] = 1.0
                        dst += 4
                    }
                }
            }
        }
        let cubeData = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        self.b43Cube = CubePayload(dimension: dim, data: cubeData)
    }

    // MARK: - 2. Load m9_distill.onnx Weights & Build Aspect-Preserving MPSGraph (with Two-Stage Resize)

    private func loadM9DistillWeights() {
        guard device != nil,
              let url = Bundle.module.url(forResource: "m9_distill_weights", withExtension: "bin", subdirectory: "leica_engine"),
              let blob = try? Data(contentsOf: url),
              blob.count == 654_684 else {
            return
        }
        self.m9WeightsBlob = blob
        self.isM9Loaded = true
        // Pre-warm standard portrait 3:4 (192x256) graph for zero first-frame hitch
        _ = compiledGraph(forWidth: 192, height: 256)
    }

    /// Exact aspect-preserving M9Distill.fit() dimension calculator: long edge 256, both edges 16-aligned in [64, 256].
    private func fitLowresShape(width: CGFloat, height: CGFloat) -> M9ShapeKey {
        let w = max(1.0, Double(width))
        let h = max(1.0, Double(height))
        let longEdge = 256.0
        let scale = longEdge / max(w, h)
        let rawW = w * scale
        let rawH = h * scale
        let align16: (Double) -> Int = { val in
            let q = Int((val / 16.0).rounded()) * 16
            return max(64, min(256, q))
        }
        return M9ShapeKey(width: align16(rawW), height: align16(rawH))
    }

    private func compiledGraph(forWidth lowW: Int, height lowH: Int) -> CompiledM9Graph? {
        let key = M9ShapeKey(width: lowW, height: lowH)
        graphCacheLock.lock()
        if let existing = m9GraphCache[key] {
            graphCacheLock.unlock()
            return existing
        }
        graphCacheLock.unlock()

        guard let blob = m9WeightsBlob else { return nil }
        let graph = MPSGraph()
        let input = graph.placeholder(
            shape: [1, 3, NSNumber(value: lowH), NSNumber(value: lowW)],
            dataType: .float32,
            name: "lowres"
        )

        var cursor = 0
        func nextTensor(shape: [Int], name: String) -> MPSGraphTensor {
            let elemCount = shape.reduce(1, *)
            let byteCount = elemCount * 4
            let slice = blob.subdata(in: cursor..<(cursor + byteCount))
            cursor += byteCount
            let nsShape = shape.map { NSNumber(value: $0) }
            return graph.constant(slice, shape: nsShape, dataType: .float32)
        }

        func conv3x3(_ x: MPSGraphTensor, outC: Int, inC: Int, stride: Int, relu: Bool, name: String) -> MPSGraphTensor {
            let w = nextTensor(shape: [outC, inC, 3, 3], name: "\(name)_w")
            let b = nextTensor(shape: [1, outC, 1, 1], name: "\(name)_b")
            guard let desc = MPSGraphConvolution2DOpDescriptor(
                strideInX: stride, strideInY: stride,
                dilationRateInX: 1, dilationRateInY: 1,
                groups: 1,
                paddingLeft: 1, paddingRight: 1, paddingTop: 1, paddingBottom: 1,
                paddingStyle: .explicit,
                dataLayout: .NCHW,
                weightsLayout: .OIHW
            ) else { return x }
            var y = graph.convolution2D(x, weights: w, descriptor: desc, name: name)
            y = graph.addition(y, b, name: "\(name)_add")
            if relu {
                y = graph.reLU(with: y, name: "\(name)_relu")
            }
            return y
        }

        // Exact 8-layer encoder from assets/donor120/m9_distill.onnx
        var h = conv3x3(input, outC: 48, inC: 3, stride: 2, relu: true, name: "enc0")
        h = conv3x3(h, outC: 48, inC: 48, stride: 2, relu: true, name: "enc2")
        h = conv3x3(h, outC: 48, inC: 48, stride: 2, relu: true, name: "enc4")
        h = conv3x3(h, outC: 48, inC: 48, stride: 2, relu: true, name: "enc6") // [1, 48, lowH/16, lowW/16]
        h = conv3x3(h, outC: 48, inC: 48, stride: 1, relu: true, name: "enc8_0")
        h = conv3x3(h, outC: 48, inC: 48, stride: 1, relu: true, name: "enc8_2")
        h = conv3x3(h, outC: 48, inC: 48, stride: 1, relu: true, name: "enc9_0")
        h = conv3x3(h, outC: 48, inC: 48, stride: 1, relu: true, name: "enc9_2")

        // Branch A: head_grid Conv1x1 (48 -> 12) => [1, 12, lowH/16, lowW/16]
        let hgW = nextTensor(shape: [12, 48, 1, 1], name: "head_grid_w")
        let hgB = nextTensor(shape: [1, 12, 1, 1], name: "head_grid_b")
        let hgDesc = MPSGraphConvolution2DOpDescriptor(
            strideInX: 1, strideInY: 1,
            dilationRateInX: 1, dilationRateInY: 1,
            groups: 1,
            paddingLeft: 0, paddingRight: 0, paddingTop: 0, paddingBottom: 0,
            paddingStyle: .explicit,
            dataLayout: .NCHW,
            weightsLayout: .OIHW
        )!
        let grid12 = graph.addition(graph.convolution2D(h, weights: hgW, descriptor: hgDesc, name: "head_grid"), hgB, name: "head_grid_add")

        // Exact ONNX two-stage Resize: Stage 1 upsamples grid12 [lowH/16, lowW/16] -> [lowH/4, lowW/4] bilinearly (half_pixel)!
        let midH = NSNumber(value: lowH / 4)
        let midW = NSNumber(value: lowW / 4)
        let grid12Mid = graph.resize(grid12, size: [midH, midW], mode: .bilinear, centerResult: true, alignCorners: false, layout: .NCHW, name: "grid12_stage1")

        // Branch B: dec (2x bilinear -> Conv3x3 48->24 ReLU -> 2x bilinear -> Conv3x3 24->24 ReLU -> Conv3x3 24->3)
        let d0 = graph.resize(h, size: [NSNumber(value: lowH / 8), NSNumber(value: lowW / 8)], mode: .bilinear, centerResult: true, alignCorners: false, layout: .NCHW, name: "dec0")
        let d1 = conv3x3(d0, outC: 24, inC: 48, stride: 1, relu: true, name: "dec1")
        let d3 = graph.resize(d1, size: [midH, midW], mode: .bilinear, centerResult: true, alignCorners: false, layout: .NCHW, name: "dec3")
        let d4 = conv3x3(d3, outC: 24, inC: 24, stride: 1, relu: true, name: "dec4")
        let res3 = conv3x3(d4, outC: 3, inC: 24, stride: 1, relu: false, name: "dec6")

        guard cursor == blob.count else { return nil }

        let compiled = CompiledM9Graph(
            graph: graph,
            lowresPh: input,
            grid12MidOut: grid12Mid,
            res3Out: res3,
            lowW: lowW,
            lowH: lowH
        )
        graphCacheLock.lock()
        if m9GraphCache.count > 8 { m9GraphCache.removeAll() }
        m9GraphCache[key] = compiled
        graphCacheLock.unlock()
        return compiled
    }

    // MARK: - 3. Compile Verbatim leica.apk Shaders into Native Metal Compute Kernels

    private func compileMetalShaders() {
        guard let dev = device else { return }
        guard let lib = try? dev.makeLibrary(source: Self.leicaMetalShaderSource, options: nil) else { return }
        if let f = lib.makeFunction(name: "leica_film_input") {
            filmInputPSO = try? dev.makeComputePipelineState(function: f)
        }
        if let f = lib.makeFunction(name: "leica_m9_apply_affine") {
            m9ApplyPSO = try? dev.makeComputePipelineState(function: f)
        }
        if let f = lib.makeFunction(name: "leica_daylight_exact") {
            leicaDaylightPSO = try? dev.makeComputePipelineState(function: f)
        }
        if let f = lib.makeFunction(name: "leica_m3_mono_convert") {
            m3MonoPSO = try? dev.makeComputePipelineState(function: f)
        }
        if let f = lib.makeFunction(name: "leica_madrid_finish") {
            madridFinishPSO = try? dev.makeComputePipelineState(function: f)
        }
        if let f = lib.makeFunction(name: "leica_preview_lm_look") {
            previewLmLookPSO = try? dev.makeComputePipelineState(function: f)
        }
    }

    // MARK: - 4. Scene Metrics Analyzer (Histogram Percentiles + Image-Stat CCT + Exact Daylight/Indoor Flags)

    func analyzeScene(_ ciImage: CIImage, iso: Float, exposureSec: Double = 1.0 / 120.0, aperture: Double = 1.8) -> LeicaSceneMetrics {
        let sw = 64, sh = 64
        let e = ciImage.extent
        guard e.width > 4, e.height > 4 else { return LeicaSceneMetrics() }
        let scaled = ciImage
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / e.width, y: CGFloat(sh) / e.height))
        var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
        ciContext.render(scaled, toBitmap: &rgba, rowBytes: sw * 4, bounds: CGRect(x: 0, y: 0, width: sw, height: sh), format: .RGBA8, colorSpace: colorSpace)

        var hist = [Int](repeating: 0, count: 256)
        var sumR: Double = 0, sumG: Double = 0, sumB: Double = 0
        var neutralCnt = 0
        let n = sw * sh

        for i in 0..<n {
            let p = i * 4
            let r = Float(rgba[p]) / 255.0
            let g = Float(rgba[p + 1]) / 255.0
            let b = Float(rgba[p + 2]) / 255.0
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            hist[max(0, min(255, Int(y * 255.0)))] += 1

            let mx = max(r, max(g, b))
            let mn = min(r, min(g, b))
            if y > 0.10 && y < 0.88 && (mx - mn) < 0.30 {
                sumR += Double(r); sumG += Double(g); sumB += Double(b)
                neutralCnt += 1
            }
        }

        func pct(_ frac: Float) -> Float {
            let target = Int(Float(n) * frac)
            var acc = 0
            for v in 0..<256 {
                acc += hist[v]
                if acc >= target { return Float(v) / 255.0 }
            }
            return 1.0
        }

        let p05 = max(0.005, pct(0.05))
        let p10 = pct(0.10)
        let p50 = pct(0.50)
        let p95 = pct(0.95)
        let p998 = pct(0.998)
        let dr = max(1.0, min(300.0, (p95 / p05) * 4.0))

        var cct: Float = 5200.0
        var wbR: Float = 1.0, wbB: Float = 1.0
        if neutralCnt >= 16 && sumR > 0.01 && sumB > 0.01 && sumG > 0.01 {
            let mr = Float(sumR / Double(neutralCnt))
            let mg = Float(sumG / Double(neutralCnt))
            let mb = Float(sumB / Double(neutralCnt))
            let rbRatio = mr / max(mb, 0.01)
            cct = max(2400.0, min(9000.0, 5200.0 / max(0.50, min(2.0, rbRatio))))
            wbR = max(0.92, min(1.08, pow(mg / max(mr, 0.01), 0.18)))
            wbB = max(0.92, min(1.08, pow(mg / max(mb, 0.01), 0.18)))
        }

        let ev100 = LunaAiEngine.ev100(aperture: aperture, exposureSec: exposureSec, iso: Double(iso))
        let estLux = Float(max(1.0, min(100_000.0, 2.5 * pow(2.0, ev100))))
        let isDay = LeicaSceneMetrics.daylightFlag(iso: iso, exposureSec: exposureSec)
        let isInd = LeicaSceneMetrics.indoorFlag(iso: iso, exposureSec: exposureSec)

        return LeicaSceneMetrics(
            p10: p10,
            p50: p50,
            p998: p998,
            estimatedCCT: cct,
            estimatedLux: estLux,
            wbGainR: wbR,
            wbGainG: 1.0,
            wbGainB: wbB,
            isDaylight: isDay,
            isIndoor: isInd,
            iso: iso,
            exposureSec: exposureSec,
            dynamicRange: dr
        )
    }

    // MARK: - 5. Full Legendary Post-Processing Chain (Zero Approximations!)

    /// Executes the authentic `leica.apk` Legendary pipeline:
    /// - Mode 1 (`M9 Legendary`): FilmInput -> aspect-fit m9_distill (two-stage Resize) -> B43Tone -> exact LeicaDaylight -> optional Reference/StockShading
    /// - Mode 2 (`M9 Vibrant`):   FilmInput -> aspect-fit m9_distill -> B43Tone -> exact LeicaDaylight (vibrant)
    /// - Mode 3 (`M3 Monopan`):   Authentic M3Mono silver-halide pipeline (`M3Mono.convert` from classes24.dex + `leica_filter_param_m3.bin`!)
    /// Note: `applyInternalMadrid` defaults to `false` so `ImagePipeline` Stage 5 composes Madrid finish ONCE without ever double-applying!
    func applyLeicaNeuralLook(
        to input: CIImage,
        mode: Int,
        strength: Double,
        iso: Float,
        exposureSec: Double = 1.0 / 120.0,
        aperture: Double = 1.8,
        zoomRatio: Float = 1.0,
        isPreview: Bool,
        applyInternalMadrid: Bool = false
    ) -> CIImage {
        let s = Float(max(0, min(1, strength)))
        guard s > 0.002 else { return input }

        let extent = input.extent
        guard extent.width > 16, extent.height > 16 else { return input }
        let normalized = (abs(extent.origin.x) > 0.01 || abs(extent.origin.y) > 0.01)
            ? input.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            : input
        let rect = CGRect(origin: .zero, size: extent.size)

        let isMono = (mode == Self.modeM3Monopan)
        let isVibrant = (mode == Self.modeM9Vibrant)
        let metrics = analyzeScene(normalized, iso: iso, exposureSec: exposureSec, aperture: aperture)

        var working = normalized

        // === Authentic M3 Monopan Pipeline (M3Mono.convert from classes24.dex + leica_filter_param_m3.bin!) ===
        if isMono {
            if !isPreview {
                // Full-res: FilmInput pre-grade (mono=false to preserve R/G/B weights for 0.54R+0.40G+0.06B orange filter!)
                if let pre = runFilmInputMetal(working, metrics: metrics, iso: iso, mono: false) {
                    working = pre
                }
            }
            // Apply real leica_filter_param_m3.bin adaptive LUT + shading before silver-halide S-curve & grain!
            if let m3Bin = LeicaParamsShadingEngine.shared.applyAdaptiveLookupAndShading(
                to: working,
                useM3: true,
                metrics: metrics,
                zoomRatio: zoomRatio,
                sceneName: "common",
                applyShading: !isPreview
            ) {
                working = m3Bin
            }
            // Exact M3Mono.convert: 0.54R + 0.40G + 0.06B -> 256-step S-curve -> bilinear 1400px silver grain!
            if let monoOut = runM3MonoMetal(working, grainScale: isPreview ? 0.55 : 1.0) {
                working = monoOut
            }
            if applyInternalMadrid {
                if let madrid = applyMadridFinish(to: working, vignetteStrength: 0.72, noiseDensity: isPreview ? 0.0 : 0.025) {
                    working = madrid
                }
            }
            let blended = blendCI(original: normalized, filtered: working, amount: Double(s)).cropped(to: rect)
            return restoreOrigin(blended, origin: extent.origin)
        }

        // === Authentic M9 Legendary / Vibrant Pipeline ===
        // 1. Exact FilmInput Pre-Grade (Full-res: 5x5 + 9x9 joint-bilateral + white-point + center micro-light + ISO gamma + skin-safe WB)
        if !isPreview {
            if let preGraded = runFilmInputMetal(working, metrics: metrics, iso: iso, mono: false) {
                working = preGraded
            }
        }

        // 2. Genuine m9_distill Neural Network (Aspect-preserving fit() + two-stage Resize MPSGraph -> Metal affine + residual!)
        if isM9Loaded {
            let shape = fitLowresShape(width: working.extent.width, height: working.extent.height)
            if isPreview {
                // First frame warms synchronously (~10ms) so frame #1 is NEVER unstyled; subsequent refreshes run async every ~0.22s!
                ensureOrRefreshPreviewM9Grids(from: working, shape: shape)
                if let neuralOut = applyCachedM9Grids(to: working) {
                    working = neuralOut
                }
            } else {
                if let grids = runM9DistillInference(on: working, shape: shape),
                   let neuralOut = applyM9Grids(grids, to: working) {
                    working = neuralOut
                }
            }
        }

        // 3. Exact B43Tone (17^3 signed-delta 3D LUT from libb43tone.so .rodata!)
        if let b43 = b43Cube {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = working
            f.cubeDimension = Float(b43.dimension)
            f.cubeData = b43.data
            f.colorSpace = colorSpace
            if let res = f.outputImage {
                working = res
            }
        }

        // 4. Exact Verbatim LeicaDaylight (classes13.dex) — runs on BOTH live preview and full-res capture!
        if let dl = runLeicaDaylightMetal(working, metrics: metrics, isVibrant: isVibrant) {
            working = dl
        }

        // 5. Full-res Adaptive M9ReferenceTone (leica-color-v3.rgb + scene-transfer.bin LCT1) + StockShading (.bin) + Lm9Stats
        if !isPreview {
            working = SceneColorTransferAndReferenceEngine.shared.applyAdaptiveReferenceTone(
                to: working,
                metrics: metrics,
                strength: isVibrant ? 0.42 : 0.55
            )
            if let shaded = LeicaParamsShadingEngine.shared.applyAdaptiveLookupAndShading(
                to: working,
                useM3: false,
                metrics: metrics,
                zoomRatio: zoomRatio,
                sceneName: "common",
                applyShading: true,
                lutStrength: 0.28,
                shadingStrength: 0.72
            ) {
                working = shaded
            }
        } else if isVibrant {
            // Exact PreviewTone lmLook(mode=3) vibrant punch on preview
            if let pv = applyPreviewLmLook(to: working, mode: 3, strength: 0.45) {
                working = pv
            }
        }

        if applyInternalMadrid {
            let vigStrength: Float = isVibrant ? 0.42 : 0.72
            let grainDensity: Float = isPreview ? 0.0 : 0.042
            if let madrid = applyMadridFinish(to: working, vignetteStrength: vigStrength, noiseDensity: grainDensity) {
                working = madrid
            }
        }

        let blended = blendCI(original: normalized, filtered: working, amount: Double(s)).cropped(to: rect)
        return restoreOrigin(blended, origin: extent.origin)
    }

    // MARK: - 6. Public Standalone Building Blocks (Called by ImagePipeline & Authentic Lighting)

    /// Exact verbatim `FilmInput` shader from classes11.dex (exposed for Authentic Lighting & full captures).
    func applyFilmInput(to input: CIImage, metrics: LeicaSceneMetrics, iso: Float, mono: Bool = false) -> CIImage? {
        runFilmInputMetal(input, metrics: metrics, iso: iso, mono: mono)
    }

    /// Exact verbatim `LeicaDaylight.apply` from classes13.dex (exposed for Leica Authentic/Vibrant & Authentic Lighting!).
    func applyLeicaDaylight(to input: CIImage, metrics: LeicaSceneMetrics, isVibrant: Bool = false) -> CIImage? {
        runLeicaDaylightMetal(input, metrics: metrics, isVibrant: isVibrant)
    }

    /// Exact verbatim `M3Mono.convert` from classes24.dex.
    func applyM3Mono(to input: CIImage, grainScale: Float = 1.0) -> CIImage? {
        runM3MonoMetal(input, grainScale: grainScale)
    }

    /// Exact verbatim `PreviewTone` `lmLook(c, uv, mode)` from classes15.dex (modes 1..7).
    func applyPreviewLmLook(to input: CIImage, mode: Int, strength: Float = 1.0) -> CIImage? {
        guard mode >= 1 && mode <= 7, strength > 0.002 else { return input }
        guard let queue = commandQueue, let pso = previewLmLookPSO else { return nil }
        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return nil }

        guard let inTex = renderCIImageToTexture(input, width: w, height: h),
              let outTex = makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            return nil
        }

        var u = PreviewLmUniforms(mode: Int32(mode), strength: max(0, min(1, strength)), _p0: 0, _p1: 0)
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<PreviewLmUniforms>.stride, index: 0)
        dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return textureToCIImage(outTex, origin: ext.origin)
    }

    /// Applies the exact `assets/shading_script/frag_madrid.c` optical density vignette & 6-tap hash grain on Metal GPU.
    func applyMadridFinish(
        to input: CIImage,
        vignetteStrength: Float,
        noiseDensity: Float
    ) -> CIImage? {
        guard vignetteStrength > 0.005 || noiseDensity > 0.002 else { return input }
        guard device != nil, let queue = commandQueue, let pso = madridFinishPSO else { return nil }

        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return nil }

        guard let inTex = renderCIImageToTexture(input, width: w, height: h),
              let outTex = makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            return nil
        }

        frameCounter = (frameCounter + 1.0).truncatingRemainder(dividingBy: 10000.0)
        var params = MadridUniforms(
            vignetteStrength: max(0, min(1.5, vignetteStrength)),
            noiseDensity: max(0, min(0.5, noiseDensity)),
            frameNumberCount: frameCounter,
            _pad: 0
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&params, length: MemoryLayout<MadridUniforms>.stride, index: 0)
        dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return textureToCIImage(outTex, origin: ext.origin)
    }

    // MARK: - Internal Metal & MPSGraph Runners

    private struct M9GridTextures {
        let a0: MTLTexture // (lowW/4 x lowH/4) RGBA32F (Stage-1 upsampled A[0,*], B[0])
        let a1: MTLTexture // (lowW/4 x lowH/4) RGBA32F (Stage-1 upsampled A[1,*], B[1])
        let a2: MTLTexture // (lowW/4 x lowH/4) RGBA32F (Stage-1 upsampled A[2,*], B[2])
        let res: MTLTexture // (lowW/4 x lowH/4) RGBA32F (resR, resG, resB, 0)
    }

    private func ensureOrRefreshPreviewM9Grids(from ciImage: CIImage, shape: M9ShapeKey) {
        let now = CFAbsoluteTimeGetCurrent()
        previewLock.lock()
        let needSyncWarmup = (cachedGridA0 == nil || cachedShapeKey != shape)
        let shouldAsyncRefresh = !needSyncWarmup && !inferBusy && (now - lastInferTime >= 0.22)
        if needSyncWarmup || shouldAsyncRefresh {
            inferBusy = true
            lastInferTime = now
        }
        previewLock.unlock()

        if needSyncWarmup {
            // Synchronous first-frame warm-up (~8-14ms on Apple GPU) so frame #1 is immediately styled!
            if let lowresData = prepareLowresNCHW(from: ciImage, shape: shape),
               let grids = executeM9Graph(lowresNCHW: lowresData, shape: shape) {
                previewLock.lock()
                cachedGridA0 = grids.a0
                cachedGridA1 = grids.a1
                cachedGridA2 = grids.a2
                cachedResTex = grids.res
                cachedShapeKey = shape
                inferBusy = false
                previewLock.unlock()
            } else {
                previewLock.lock(); inferBusy = false; previewLock.unlock()
            }
            return
        }

        guard shouldAsyncRefresh else { return }
        guard let lowresData = prepareLowresNCHW(from: ciImage, shape: shape) else {
            previewLock.lock(); inferBusy = false; previewLock.unlock()
            return
        }

        inferQueue.async { [weak self] in
            guard let self = self else { return }
            let grids = self.executeM9Graph(lowresNCHW: lowresData, shape: shape)
            self.previewLock.lock()
            if let g = grids {
                self.cachedGridA0 = g.a0
                self.cachedGridA1 = g.a1
                self.cachedGridA2 = g.a2
                self.cachedResTex = g.res
                self.cachedShapeKey = shape
            }
            self.inferBusy = false
            self.previewLock.unlock()
        }
    }

    private func applyCachedM9Grids(to ciImage: CIImage) -> CIImage? {
        previewLock.lock()
        let g: M9GridTextures?
        if let a0 = cachedGridA0, let a1 = cachedGridA1, let a2 = cachedGridA2, let r = cachedResTex {
            g = M9GridTextures(a0: a0, a1: a1, a2: a2, res: r)
        } else {
            g = nil
        }
        previewLock.unlock()
        guard let grids = g else { return nil }
        return applyM9Grids(grids, to: ciImage)
    }

    private func runM9DistillInference(on ciImage: CIImage, shape: M9ShapeKey) -> M9GridTextures? {
        guard let lowresData = prepareLowresNCHW(from: ciImage, shape: shape) else { return nil }
        return executeM9Graph(lowresNCHW: lowresData, shape: shape)
    }

    private func prepareLowresNCHW(from ciImage: CIImage, shape: M9ShapeKey) -> Data? {
        let lw = shape.width
        let lh = shape.height
        let e = ciImage.extent
        guard e.width > 4, e.height > 4 else { return nil }
        let scaled = ciImage
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(lw) / e.width, y: CGFloat(lh) / e.height))
        var rgba = [UInt8](repeating: 0, count: lw * lh * 4)
        // ciContext.render(toBitmap:) places TOP of image at row 0, matching our isFlipped=true Metal texture!
        let isSmall = max(e.width, e.height) <= 1280
        let ctx = isSmall ? previewCIContext : ciContext
        let lock = isSmall ? previewRenderLock : captureRenderLock
        lock.withLock {
            ctx.render(scaled, toBitmap: &rgba, rowBytes: lw * 4, bounds: CGRect(x: 0, y: 0, width: lw, height: lh), format: .RGBA8, colorSpace: colorSpace)
        }

        let plane = lw * lh
        var nchw = [Float](repeating: 0, count: 3 * plane)
        let inv255: Float = 1.0 / 255.0
        for i in 0..<plane {
            let p = i * 4
            nchw[i] = Float(rgba[p]) * inv255
            nchw[plane + i] = Float(rgba[p + 1]) * inv255
            nchw[2 * plane + i] = Float(rgba[p + 2]) * inv255
        }
        return nchw.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func executeM9Graph(lowresNCHW: Data, shape: M9ShapeKey) -> M9GridTextures? {
        guard let dev = device,
              let queue = commandQueue,
              let compiled = compiledGraph(forWidth: shape.width, height: shape.height) else {
            return nil
        }

        let mpsDev = MPSGraphDevice(mtlDevice: dev)
        let inputData = MPSGraphTensorData(
            device: mpsDev,
            data: lowresNCHW,
            shape: [1, 3, NSNumber(value: compiled.lowH), NSNumber(value: compiled.lowW)],
            dataType: .float32
        )

        let results = compiled.graph.run(
            with: queue,
            feeds: [compiled.lowresPh: inputData],
            targetTensors: [compiled.grid12MidOut, compiled.res3Out],
            targetOperations: nil
        )

        guard let gridTD = results[compiled.grid12MidOut],
              let resTD = results[compiled.res3Out] else { return nil }

        let midW = compiled.lowW / 4
        let midH = compiled.lowH / 4
        let plane = midW * midH

        var gBuf = [Float](repeating: 0, count: 12 * plane)
        gridTD.mpsndarray().readBytes(&gBuf, strideBytes: nil)

        var rBuf = [Float](repeating: 0, count: 3 * plane)
        resTD.mpsndarray().readBytes(&rBuf, strideBytes: nil)

        var a0 = [Float](repeating: 0, count: plane * 4)
        var a1 = [Float](repeating: 0, count: plane * 4)
        var a2 = [Float](repeating: 0, count: plane * 4)
        var resRGBA = [Float](repeating: 0, count: plane * 4)
        for i in 0..<plane {
            let p = i * 4
            a0[p]     = gBuf[0 * plane + i]
            a0[p + 1] = gBuf[1 * plane + i]
            a0[p + 2] = gBuf[2 * plane + i]
            a0[p + 3] = gBuf[9 * plane + i]
            a1[p]     = gBuf[3 * plane + i]
            a1[p + 1] = gBuf[4 * plane + i]
            a1[p + 2] = gBuf[5 * plane + i]
            a1[p + 3] = gBuf[10 * plane + i]
            a2[p]     = gBuf[6 * plane + i]
            a2[p + 1] = gBuf[7 * plane + i]
            a2[p + 2] = gBuf[8 * plane + i]
            a2[p + 3] = gBuf[11 * plane + i]

            resRGBA[p]     = max(-16.0, min(16.0, rBuf[0 * plane + i]))
            resRGBA[p + 1] = max(-16.0, min(16.0, rBuf[1 * plane + i]))
            resRGBA[p + 2] = max(-16.0, min(16.0, rBuf[2 * plane + i]))
            resRGBA[p + 3] = 0.0
        }

        guard let tA0 = makeFloat4Texture(width: midW, height: midH, floats: a0),
              let tA1 = makeFloat4Texture(width: midW, height: midH, floats: a1),
              let tA2 = makeFloat4Texture(width: midW, height: midH, floats: a2),
              let tRes = makeFloat4Texture(width: midW, height: midH, floats: resRGBA) else {
            return nil
        }
        return M9GridTextures(a0: tA0, a1: tA1, a2: tA2, res: tRes)
    }

    private func applyM9Grids(_ grids: M9GridTextures, to input: CIImage) -> CIImage? {
        guard let queue = commandQueue, let pso = m9ApplyPSO else { return nil }
        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return nil }

        guard let inTex = renderCIImageToTexture(input, width: w, height: h),
              let outTex = makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            return nil
        }

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(grids.a0, index: 1)
        enc.setTexture(grids.a1, index: 2)
        enc.setTexture(grids.a2, index: 3)
        enc.setTexture(grids.res, index: 4)
        enc.setTexture(outTex, index: 5)
        dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return textureToCIImage(outTex, origin: ext.origin)
    }

    private func runFilmInputMetal(_ input: CIImage, metrics: LeicaSceneMetrics, iso: Float, mono: Bool) -> CIImage? {
        guard let queue = commandQueue, let pso = filmInputPSO else { return nil }
        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return nil }

        guard let inTex = renderCIImageToTexture(input, width: w, height: h),
              let outTex = makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            return nil
        }

        var u = FilmInputUniforms(
            wbR: metrics.wbGainR, wbG: metrics.wbGainG, wbB: metrics.wbGainB,
            warmInput: metrics.estimatedCCT < 3600.0 ? 1.0 : 0.0,
            gamma: LeicaSceneMetrics.filmGamma(p50: metrics.p50, iso: iso),
            whitePoint: LeicaSceneMetrics.filmWhitePoint(p10: metrics.p10, p998: metrics.p998),
            detailStrength: LeicaSceneMetrics.filmDetailStrength(p50: metrics.p50, iso: iso),
            denoise: LeicaSceneMetrics.filmDenoise(iso: iso),
            mono: mono ? 1.0 : 0.0,
            _p0: 0, _p1: 0, _p2: 0
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<FilmInputUniforms>.stride, index: 0)
        dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return textureToCIImage(outTex, origin: ext.origin)
    }

    private func runLeicaDaylightMetal(_ input: CIImage, metrics: LeicaSceneMetrics, isVibrant: Bool) -> CIImage? {
        guard let queue = commandQueue, let pso = leicaDaylightPSO else { return nil }
        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return nil }

        guard let inTex = renderCIImageToTexture(input, width: w, height: h),
              let outTex = makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            return nil
        }

        // Exact LeicaDaylight.apply scalar setup from classes13.dex (offsets 23..143)
        let isDay = metrics.isDaylight
        let isInd = metrics.isIndoor
        let sceneK = metrics.estimatedCCT
        let delta: Float
        if isDay {
            delta = 0.008
        } else if isInd && sceneK >= 2000.0 && sceneK <= 12000.0 {
            delta = max(-0.12, min(0.12, (200.0 - 1_000_000.0 / sceneK) * 0.0007))
        } else {
            delta = 0.0
        }
        let redGain = exp(delta)
        let blueGain = exp(-delta)

        let neutralWarmAmp: Float
        if isDay {
            let fadeVal: Float
            if sceneK >= 2000.0 && sceneK <= 12000.0 {
                fadeVal = 1.0 - LeicaSceneMetrics.smoothstep(3200.0, 5200.0, sceneK)
            } else {
                fadeVal = 0.55
            }
            neutralWarmAmp = fadeVal * 8.0
        } else {
            neutralWarmAmp = 0.0
        }

        var u = DaylightUniforms(
            redGain: redGain,
            blueGain: blueGain,
            neutralWarmAmp: neutralWarmAmp,
            isDaylight: isDay ? 1.0 : 0.0,
            vibranceBoost: isVibrant ? 0.16 : 0.0,
            _p0: 0, _p1: 0, _p2: 0
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<DaylightUniforms>.stride, index: 0)
        dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return textureToCIImage(outTex, origin: ext.origin)
    }

    private func runM3MonoMetal(_ input: CIImage, grainScale: Float) -> CIImage? {
        guard let queue = commandQueue, let pso = m3MonoPSO else { return nil }
        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return nil }

        guard let inTex = renderCIImageToTexture(input, width: w, height: h),
              let outTex = makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            return nil
        }

        var u = M3MonoUniforms(
            cellScale: max(1.0, Float(w) / 1400.0),
            grainStrength: max(0.0, min(1.5, grainScale)),
            seed: 0x9e3779b9,
            _pad: 0
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<M3MonoUniforms>.stride, index: 0)
        dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return textureToCIImage(outTex, origin: ext.origin)
    }

    // MARK: - Shared Metal Texture & Orientation-Safe CoreImage Bridge

    func makeTexture(width: Int, height: Int, format: MTLPixelFormat, usage: MTLTextureUsage) -> MTLTexture? {
        guard let dev = device else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = usage
        desc.storageMode = .shared
        return dev.makeTexture(descriptor: desc)
    }

    func makeFloat4Texture(width: Int, height: Int, floats: [Float]) -> MTLTexture? {
        guard let tex = makeTexture(width: width, height: height, format: .rgba32Float, usage: [.shaderRead]) else { return nil }
        floats.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width * 16
                )
            }
        }
        return tex
    }

    /// Renders an upright CoreImage (`y=0` bottom) into an upright top-left Metal texture (`y=0` TOP of image) using `CIRenderDestination.isFlipped = true`.
    /// Guaranteed 100% coordinate match with `toBitmap:`, `m9_distill`, `LeicaDaylight`, `MadridShader`, `M3Mono`, and Vision masks!
    func renderCIImageToTexture(_ ciImage: CIImage, width: Int, height: Int, format: MTLPixelFormat = .bgra8Unorm) -> MTLTexture? {
        guard let queue = commandQueue,
              let tex = makeTexture(width: width, height: height, format: format, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer() else {
            return nil
        }
        let e = ciImage.extent
        let shifted = (abs(e.origin.x) > 0.01 || abs(e.origin.y) > 0.01)
            ? ciImage.transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            : ciImage
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        // Separate preview (<= 1280px) vs full-res capture CIContexts + locks so concurrent burst processing
        // never collides with 60fps viewfinder Metal CoreImage render state!
        let isPreviewSized = max(width, height) <= 1280
        let activeCtx = isPreviewSized ? previewCIContext : ciContext
        let activeLock = isPreviewSized ? previewRenderLock : captureRenderLock

        activeLock.lock()
        let dest = CIRenderDestination(
            width: width,
            height: height,
            pixelFormat: format,
            commandBuffer: cmdBuf,
            mtlTextureProvider: { tex }
        )
        dest.colorSpace = colorSpace
        dest.isFlipped = true // Places TOP of CoreImage at Metal row 0!
        _ = try? activeCtx.startTask(toRender: shifted, from: bounds, to: dest, at: .zero)
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        activeLock.unlock()
        return tex
    }

    /// Wraps a top-left Metal texture (`y=0` TOP of image) back into an upright CoreImage (`y=H` TOP of image).
    /// Paired with `renderCIImageToTexture` (`isFlipped = true`), round-trip orientation is exact upright identity!
    func textureToCIImage(_ tex: MTLTexture, origin: CGPoint) -> CIImage? {
        guard var ci = CIImage(mtlTexture: tex, options: [.colorSpace: colorSpace])?.oriented(.downMirrored) else { return nil }
        let e = ci.extent
        if abs(e.origin.x - origin.x) > 0.01 || abs(e.origin.y - origin.y) > 0.01 {
            ci = ci.transformed(by: CGAffineTransform(translationX: origin.x - e.origin.x, y: origin.y - e.origin.y))
        }
        return ci
    }

    /// Thread-safe helper for small-image RGBA8 bitmap readouts (never contends with full-res capture CIContext).
    func renderSmallToBitmap(_ ciImage: CIImage, buffer: inout [UInt8], width: Int, height: Int) {
        previewRenderLock.withLock {
            previewCIContext.render(
                ciImage,
                toBitmap: &buffer,
                rowBytes: width * 4,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                format: .RGBA8,
                colorSpace: colorSpace
            )
        }
    }

    /// Thread-safe helper for small-image CGImage generation (e.g., Vision person segmentation preview).
    func makeSmallCGImage(_ ciImage: CIImage) -> CGImage? {
        previewRenderLock.withLock {
            previewCIContext.createCGImage(ciImage, from: ciImage.extent)
        }
    }

    func dispatch2D(enc: MTLComputeCommandEncoder, pso: MTLComputePipelineState, width: Int, height: Int) {
        let tw = min(16, pso.threadExecutionWidth)
        let th = min(16, max(1, pso.maxTotalThreadsPerThreadgroup / tw))
        let tg = MTLSize(width: tw, height: th, depth: 1)
        let grid = MTLSize(width: width, height: height, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
    }

    func blendCI(original: CIImage, filtered: CIImage, amount: Double) -> CIImage {
        if amount >= 0.998 { return filtered }
        if amount <= 0.002 { return original }
        let d = CIFilter.dissolveTransition()
        d.inputImage = original
        d.targetImage = filtered
        d.time = Float(amount)
        return d.outputImage ?? filtered
    }

    private func restoreOrigin(_ ci: CIImage, origin: CGPoint) -> CIImage {
        if abs(origin.x) > 0.01 || abs(origin.y) > 0.01 {
            return ci.transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
        }
        return ci
    }

    // MARK: - Uniform Structs (16-byte aligned for Metal)

    private struct FilmInputUniforms {
        var wbR: Float
        var wbG: Float
        var wbB: Float
        var warmInput: Float
        var gamma: Float
        var whitePoint: Float
        var detailStrength: Float
        var denoise: Float
        var mono: Float
        var _p0: Float
        var _p1: Float
        var _p2: Float
    }

    private struct DaylightUniforms {
        var redGain: Float
        var blueGain: Float
        var neutralWarmAmp: Float
        var isDaylight: Float
        var vibranceBoost: Float
        var _p0: Float
        var _p1: Float
        var _p2: Float
    }

    private struct M3MonoUniforms {
        var cellScale: Float
        var grainStrength: Float
        var seed: UInt32
        var _pad: UInt32
    }

    private struct MadridUniforms {
        var vignetteStrength: Float
        var noiseDensity: Float
        var frameNumberCount: Float
        var _pad: Float
    }

    private struct PreviewLmUniforms {
        var mode: Int32
        var strength: Float
        var _p0: Float
        var _p1: Float
    }

    // MARK: - Verbatim Metal Shader Source (Ported directly from leica.apk DEX & GLSL)

    private static let leicaMetalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct FilmInputUniforms {
        float wbR;
        float wbG;
        float wbB;
        float warmInput;
        float gamma;
        float whitePoint;
        float detailStrength;
        float denoise;
        float mono;
        float _p0;
        float _p1;
        float _p2;
    };

    struct DaylightUniforms {
        float redGain;
        float blueGain;
        float neutralWarmAmp;
        float isDaylight;
        float vibranceBoost;
        float _p0;
        float _p1;
        float _p2;
    };

    struct M3MonoUniforms {
        float cellScale;
        float grainStrength;
        uint seed;
        uint _pad;
    };

    struct MadridUniforms {
        float vignetteStrength;
        float noiseDensity;
        float frameNumberCount;
        float _pad;
    };

    struct PreviewLmUniforms {
        int mode;
        float strength;
        float _p0;
        float _p1;
    };

    inline float3 srgb_to_linear(float3 c) {
        return mix(c / 12.92f, pow(max((c + 0.055f) / 1.055f, float3(0.0f)), float3(2.4f)), step(float3(0.04045f), c));
    }

    inline float3 linear_to_srgb(float3 c) {
        return mix(c * 12.92f, 1.055f * pow(max(c, float3(0.0f)), float3(1.0f / 2.4f)) - 0.055f, step(float3(0.0031308f), c));
    }

    inline float dl_fade(float a, float b, float x) {
        float t = clamp((x - a) / max(1e-6f, b - a), 0.0f, 1.0f);
        return t * t * (3.0f - 2.0f * t);
    }

    // 1. Verbatim FilmInput Shader (classes11.dex)
    kernel void leica_film_input(
        texture2d<float, access::sample> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant FilmInputUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 fullSize = float2(float(W), float(H));
        float2 texel = 1.0f / fullSize;
        float2 uv = (float2(gid) + 0.5f) * texel;

        float4 pixel = inTex.sample(s, uv);
        float3 c = pixel.rgb;

        float bilateralRange = (u.warmInput > 0.5f) ? 0.0256f : 0.0144f;
        float bilateralMix = (u.warmInput > 0.5f) ? 0.75f : 0.55f;
        float3 sum = float3(0.0f);
        float total = 0.0f;
        for (int y = -2; y <= 2; y++) {
            for (int x = -2; x <= 2; x++) {
                float3 n = inTex.sample(s, uv + float2(float(x), float(y)) * texel).rgb;
                float3 d = n - c;
                float w = exp(-float(x * x + y * y) / 2.88f - dot(d, d) / bilateralRange);
                sum += n * w;
                total += w;
            }
        }
        c = mix(c, sum / max(total, 1e-6f), bilateralMix);

        if (u.denoise > 0.001f) {
            float3 accum = float3(0.0f);
            float count = 0.0f;
            float3 guide = float3(0.25f, 0.65f, 0.10f);
            for (int j = -4; j <= 4; j++) {
                for (int i = -4; i <= 4; i++) {
                    float3 n = inTex.sample(s, uv + float2(float(i), float(j)) * texel).rgb;
                    float3 diff = n - c;
                    float dy = dot(diff, guide);
                    float3 chroma = diff - float3(dy);
                    float w = exp(-float(i * i + j * j) / 10.0f - (dy * dy) / 0.0036f - dot(chroma, chroma) / 0.08f);
                    accum += n * w;
                    count += w;
                }
            }
            float3 filtered = accum / max(count, 1e-6f);
            float cy = dot(c, guide);
            float fy = dot(filtered, guide);
            c = float3(mix(cy, fy, 0.85f * u.denoise)) + mix(c - float3(cy), filtered - float3(fy), 0.98f * u.denoise);
        }

        float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
        float3 rgb = srgb_to_linear(c);
        float y = dot(rgb, weights);
        float l = linear_to_srgb(float3(y)).r;
        float detail = linear_to_srgb(float3(dot(srgb_to_linear(pixel.rgb), weights))).r - l;

        float stretched = 0.65f + (l - 0.65f) * 0.35f / max(0.20f, u.whitePoint - 0.65f);
        l = mix(l, min(1.0f, stretched), smoothstep(0.65f, 0.85f, l));

        float mask = smoothstep(0.06f, 0.25f, l) * (1.0f - smoothstep(0.65f, 0.94f, l));
        float2 p = (uv - 0.5f) * 2.0f;
        float center = pow(max(0.0f, 1.0f - dot(p, p)), 2.0f);
        l *= (1.0f + 0.12f * center * mask);

        mask = smoothstep(0.06f, 0.25f, l) * (1.0f - smoothstep(0.65f, 0.94f, l));
        float base = mix(pow(max(l, 0.0f), 1.12f), l, smoothstep(0.035f, 0.16f, l));
        float t = base + (pow(max(l, 0.0f), 1.0f / max(0.5f, u.gamma)) - l) * mask;
        t += clamp(detail, -0.02f, 0.02f) * u.detailStrength * mask;
        if (u.warmInput > 0.5f) {
            t = linear_to_srgb(float3(y)).r;
        }

        float gain = min(srgb_to_linear(float3(clamp(t, 0.0f, 1.0f))).r / max(y, 1e-6f),
                         1.0f / max(max(rgb.r, max(rgb.g, rgb.b)), 1e-6f));
        rgb *= gain;

        float before = dot(rgb, weights);
        float neutral = 1.0f - smoothstep(0.015f, 0.12f, max(rgb.r, max(rgb.g, rgb.b)) - min(rgb.r, min(rgb.g, rgb.b)));
        float rg = rgb.g / max(rgb.r, 1e-6f);
        float skin = smoothstep(0.30f, 0.55f, rg) * (1.0f - smoothstep(0.90f, 1.0f, rg))
                   * step(rgb.b, rgb.g) * step(rgb.g, rgb.r);
        float3 wb = float3(u.wbR, u.wbG, u.wbB);
        float3 balanced = rgb * mix(float3(1.0f),
                                    mix(wb, float3(1.0f), max(0.65f * neutral, 0.45f * skin)),
                                    smoothstep(0.01f, 0.08f, before) * (1.0f - smoothstep(0.75f, 0.98f, before)));
        balanced *= before / max(dot(balanced, weights), 1e-6f);
        balanced /= max(1.0f, max(balanced.r, max(balanced.g, balanced.b)));

        c = linear_to_srgb(balanced);
        if (u.mono > 0.5f) {
            c = float3(dot(c, float3(0.46f, 0.48f, 0.06f)));
        }
        outTex.write(float4(clamp(c, 0.0f, 1.0f), pixel.a), gid);
    }

    // 2. Full-Resolution m9_distill.onnx Two-Stage Resized 3x4 Affine + Residual Apply
    kernel void leica_m9_apply_affine(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::sample> gridA0 [[texture(1)]],
        texture2d<float, access::sample> gridA1 [[texture(2)]],
        texture2d<float, access::sample> gridA2 [[texture(3)]],
        texture2d<float, access::sample> resTex [[texture(4)]],
        texture2d<float, access::write> outTex [[texture(5)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(gid) + 0.5f) / float2(float(W), float(H));

        float4 px = inTex.read(gid);
        float3 rgb = px.rgb;

        float4 row0 = gridA0.sample(lin, uv);
        float4 row1 = gridA1.sample(lin, uv);
        float4 row2 = gridA2.sample(lin, uv);
        float3 res = resTex.sample(lin, uv).rgb;

        float outR = dot(row0.xyz, rgb) + row0.w + res.r;
        float outG = dot(row1.xyz, rgb) + row1.w + res.g;
        float outB = dot(row2.xyz, rgb) + row2.w + res.b;

        outTex.write(float4(clamp(float3(outR, outG, outB), 0.0f, 1.0f), px.a), gid);
    }

    // 3. Exact Verbatim LeicaDaylight.apply Per-Pixel Ramps (Decompiled from classes13.dex!)
    kernel void leica_daylight_exact(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant DaylightUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float r0 = px.r * 255.0f;
        float g0 = px.g * 255.0f;
        float b0 = px.b * 255.0f;

        // Luminance-preserving red/blue warmth shift (offsets 173..192)
        float r = r0 * u.redGain;
        float b = b0 * u.blueGain;
        float lumaComp = (r0 - r) * 0.2126f + (b0 - b) * 0.0722f;
        r += lumaComp;
        float g = g0 + lumaComp;
        b += lumaComp;

        float y = 0.2126f * r + 0.7152f * g + 0.0722f * b;

        // Exact 5 luminance bell weights (offsets 205..281)
        float wSh  = max(0.0f, 1.0f - y / 80.0f);
        float wHi  = max(0.0f, (y - 175.0f) / 80.0f);
        float d115 = (y - 115.0f) / 115.0f;
        float d78  = (y - 78.0f) / 78.0f;
        float d172 = (y - 172.0f) / 100.0f;
        float wMid = max(0.0f, 1.0f - d115 * d115);
        float wLow = max(0.0f, 1.0f - d78 * d78);
        float wUp  = max(0.0f, 1.0f - d172 * d172);

        // Base target luminance curve (offsets 282..350)
        float yOut = y + 10.0f * wSh * wSh - 6.0f * wLow * wLow + 3.0f * wUp * wUp - 22.0f * wHi * wHi;
        bool isDay = (u.isDaylight > 0.5f);
        if (isDay) {
            yOut += 4.0f * wLow * wLow + 5.0f * wUp * wUp + 20.0f * wHi * wHi;
            yOut = yOut * (0.58f + 0.40f * yOut / 255.0f) + 5.0f;
        }

        // Exact chroma/saturation modulation (offsets 353..530)
        float cMax = max(r, max(g, b));
        float cMin = min(r, min(g, b));
        float sat = dl_fade(18.0f, 88.0f, cMax - cMin);
        float hiKeep = 1.0f - dl_fade(120.0f, 220.0f, y);
        float hiWarm = dl_fade(80.0f, 180.0f, y);
        float rgWarm = dl_fade(20.0f, 100.0f, r - g);
        float blueMask = clamp((b - r - 14.0f) / 80.0f, 0.0f, 1.0f) * clamp((b - g - 4.0f) / 75.0f, 0.0f, 1.0f);
        float clipMask = dl_fade(220.0f, 255.0f, cMax);

        float satScale = 1.01f
            + 0.06f * wMid * sat * hiKeep
            - 0.16f * hiWarm * sat * (1.0f - 0.75f * rgWarm)
            - 0.18f * blueMask
            - 0.07f * clipMask * sat;

        if (isDay) {
            satScale *= max(0.88f, yOut / max(1.0f, y));
        }

        // Daylight selective color, skin-protection, foliage & sky micro-ramps + edge rolloff (offsets 532..1164)
        if (!isDay) {
            // Non-daylight / indoor branch (offsets 534..1164)
            yOut += dl_fade(48.0f, 98.0f, y) * 1.6f;
            yOut -= dl_fade(74.0f, 198.0f, y) * 5.4f;
            yOut -= dl_fade(178.0f, 246.0f, y) * 2.4f;

            float midWin = dl_fade(46.0f, 108.0f, y) * (1.0f - dl_fade(170.0f, 242.0f, y));
            float estMin = (cMin - y) * satScale + yOut;
            float estMax = (cMax - y) * satScale + yOut;
            midWin *= dl_fade(6.0f, 40.0f, estMin) * (1.0f - dl_fade(223.0f, 251.0f, estMax));

            // Skin tone protection
            float skin = dl_fade(5.0f, 62.0f, r - g) * dl_fade(4.0f, 54.0f, g - b) * dl_fade(38.0f, 220.0f, y);
            midWin *= (1.0f - 0.55f * skin);
            satScale *= (1.0f - 0.12f * skin);

            // Neutral highlight guard
            float neuHi = dl_fade(82.0f, 238.0f, y) * (1.0f - dl_fade(10.0f, 42.0f, cMax - cMin));
            midWin *= (1.0f - 0.45f * neuHi);

            satScale *= (1.0f + (1.0f - 0.62f * sat) * 0.22f * midWin);
            yOut -= midWin * sat * 7.5f;

            // Green foliage richness (offsets 815..869)
            float greenF = dl_fade(-8.0f, 44.0f, g - r) * dl_fade(8.0f, 62.0f, g - b) * midWin;
            r -= greenF * 3.4f;
            g += greenF * 0.929922f;
            b += greenF * 0.8f;
            yOut -= greenF * 1.7f;

            // Blue / cyan depth (offsets 871..925)
            float blueF = dl_fade(8.0f, 76.0f, b - r) * dl_fade(-8.0f, 32.0f, b - g) * midWin;
            yOut -= blueF * 2.0f;
            r += blueF * 1.4f;
            g -= blueF * 0.45f;
            b += blueF * 0.33518f;

            // Clean neutral highlights (offsets 927..989)
            float cMax2 = max(r, max(g, b));
            float cMin2 = min(r, min(g, b));
            float hiNeu = (1.0f - dl_fade(10.0f, 34.0f, cMax2 - cMin2)) * dl_fade(198.0f, 242.0f, y);
            yOut += hiNeu * 1.5f;
            satScale *= (1.0f - 0.07f * hiNeu);

            // Deep blue shadows (offsets 991..1063)
            float shBlue = dl_fade(12.0f, 52.0f, b - r) * dl_fade(-2.0f, 18.0f, b - g)
                         * dl_fade(42.0f, 68.0f, y) * (1.0f - dl_fade(96.0f, 128.0f, y));
            yOut += shBlue * 0.85f;
            satScale *= (1.0f - 0.10f * shBlue);

            // Subtle radial edge micro-density (offsets 1065..1163)
            float nx = ((float(gid.x) + 0.5f) / float(W)) * 2.0f - 1.0f;
            float ny = ((float(gid.y) + 0.5f) / float(H)) * 2.0f - 1.0f;
            float r2 = 0.5f * (nx * nx + ny * ny);
            float edgeVig = 1.0f - 0.04f * dl_fade(0.16f, 1.0f, r2) * (1.0f - 0.38f * dl_fade(170.0f, 255.0f, y));
            yOut *= edgeVig;
            satScale *= edgeVig;
        }

        // Reconstruct RGB from (yOut, satScale) (offsets 1310..1333)
        float oR = clamp((r - y) * satScale + yOut, 0.0f, 255.0f);
        float oG = clamp((g - y) * satScale + yOut, 0.0f, 255.0f);
        float oB = clamp((b - y) * satScale + yOut, 0.0f, 255.0f);

        // Daylight warm neutral midtone lift + CCT neutral tint (offsets 1334..1584)
        if (isDay) {
            float cSpan = max(oR, max(oG, oB)) - min(oR, min(oG, oB));
            float neuM = (1.0f - dl_fade(20.0f, 55.0f, cSpan))
                       * (1.0f - dl_fade(7.0f, 25.0f, abs(oR - oG)))
                       * dl_fade(50.0f, 170.0f, yOut) * (1.0f - dl_fade(215.0f, 250.0f, yOut))
                       * 5.0f;
            oR = clamp(oR + 0.55f * neuM, 0.0f, 255.0f);
            oG = clamp(oG + 0.10f * neuM, 0.0f, 255.0f);
            oB = clamp(oB - 0.65f * neuM, 0.0f, 255.0f);

            float y2 = 0.2126f * oR + 0.7152f * oG + 0.0722f * oB;
            float cSpan2 = max(oR, max(oG, oB)) - min(oR, min(oG, oB));
            float wTint = (1.0f - dl_fade(16.0f, 56.0f, cSpan2))
                        * dl_fade(38.0f, 95.0f, y2) * (1.0f - dl_fade(185.0f, 243.0f, y2))
                        * u.neutralWarmAmp;
            wTint = max(0.0f, min(wTint, min(254.0f - oR, min(oB - 1.0f, (oG - 1.0f) / 0.196309f))));
            oR = clamp(oR + wTint, 0.0f, 255.0f);
            oG = clamp(oG - wTint * 0.196309f, 0.0f, 255.0f);
            oB = clamp(oB - wTint, 0.0f, 255.0f);
        }

        // Final Leica midtone density sculpt (offsets 1585..1671: 0.18 daylight / 0.06 indoor)
        float y3 = 0.2126f * oR + 0.7152f * oG + 0.0722f * oB;
        float densMask = dl_fade(24.0f, 104.0f, y3) * (1.0f - 0.78f * dl_fade(184.0f, 255.0f, y3));
        float densGain = 1.0f - densMask * (isDay ? 0.18f : 0.06f);
        float3 outRgb = clamp(float3(oR, oG, oB) * densGain / 255.0f, 0.0f, 1.0f);

        if (u.vibranceBoost > 0.001f) {
            float oy = dot(outRgb, float3(0.2126f, 0.7152f, 0.0722f));
            float satW = 1.0f - (max(outRgb.r, max(outRgb.g, outRgb.b)) - min(outRgb.r, min(outRgb.g, outRgb.b)));
            outRgb = clamp(mix(float3(oy), outRgb, 1.0f + u.vibranceBoost * satW), 0.0f, 1.0f);
        }

        outTex.write(float4(outRgb, px.a), gid);
    }

    // 4. Exact Verbatim M3Mono.convert Silver-Halide Pipeline (Decompiled from classes24.dex!)
    inline float m3_cell_noise(int gx, int gy, uint seed) {
        uint h = (uint(gx) * 374761393u) ^ (uint(gy) * 668265263u) ^ seed;
        h ^= (h << 13);
        h ^= (h >> 17);
        h ^= (h << 5);
        // Map uint32 to [-1, 1] matching xorshift32 signed noise
        return (float(h & 0x00FFFFFFu) / 8388607.5f) - 1.0f;
    }

    kernel void leica_m3_mono_convert(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant M3MonoUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 c255 = px.rgb * 255.0f;

        // Exact panchromatic orange-filter monochrome mix: 0.54 R + 0.40 G + 0.06 B
        float y = clamp(0.54f * c255.r + 0.40f * c255.g + 0.06f * c255.b, 0.0f, 255.0f);

        // Exact M3Mono 256-entry S-curve: t = clamp((y-10)/236, 0, 1); base = 10 + 236 * (t + 0.42 * (s - t))
        float t = clamp((y - 10.0f) / 236.0f, 0.0f, 1.0f);
        float s = t * t * (3.0f - 2.0f * t);
        float base = 10.0f + 236.0f * (t + 0.42f * (s - t));

        // Exact bilinearly-sampled 1400px-scaled silver-halide grain lattice
        float fx = float(gid.x) / u.cellScale;
        float fy = float(gid.y) / u.cellScale;
        int x0 = int(floor(fx));
        int y0 = int(floor(fy));
        float tx = fx - float(x0);
        float ty = fy - float(y0);

        float n00 = m3_cell_noise(x0,     y0,     u.seed);
        float n10 = m3_cell_noise(x0 + 1, y0,     u.seed);
        float n01 = m3_cell_noise(x0,     y0 + 1, u.seed);
        float n11 = m3_cell_noise(x0 + 1, y0 + 1, u.seed);
        float nTop = mix(n00, n10, tx);
        float nBot = mix(n01, n11, tx);
        float grain = mix(nTop, nBot, ty);

        // Exact midtone-peaked grain amplitude: 13.0 * (0.30 + 0.70 * clamp(4*v*(1-v), 0, 1))
        float v = base / 255.0f;
        float midPeak = clamp(4.0f * v * (1.0f - v), 0.0f, 1.0f);
        float amp = 13.0f * (0.30f + 0.70f * midPeak) * u.grainStrength;

        float outY = clamp(base + grain * amp, 0.0f, 255.0f) / 255.0f;
        outTex.write(float4(outY, outY, outY, px.a), gid);
    }

    // 5. Verbatim MadridShader Density Vignette + 6-Tap Hash Grain (assets/shading_script/frag_madrid.c)
    inline float madrid_nrand(float2 n) {
        return fract(sin(dot(n, float2(12.9898f, 78.233f))) * 43758.5453f);
    }

    inline float madrid_n6rand(float2 n, float frameNumberCount) {
        float t = frameNumberCount * (30.0f / 60.0f) / 100.0f;
        float nrnd0 = madrid_nrand(n + 0.07f * t);
        float nrnd1 = madrid_nrand(n + 0.11f * t);
        float nrnd2 = madrid_nrand(n + 0.13f * t);
        float nrnd3 = madrid_nrand(n + 0.17f * t);
        float nrnd4 = madrid_nrand(n + 0.19f * t);
        float nrnd5 = madrid_nrand(n + 0.23f * t);
        return (nrnd0 + nrnd1 + nrnd2 + nrnd3 + nrnd4 + nrnd5) / 6.0f;
    }

    kernel void leica_madrid_finish(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant MadridUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 color = px.rgb;
        float2 uv = (float2(gid) + 0.5f) / float2(float(W), float(H));

        if (u.noiseDensity > 0.001f) {
            float its = madrid_n6rand(uv, u.frameNumberCount) * 2.0f;
            float brightness = color.x * 0.299f + color.y * 0.114f + color.z * 0.587f;
            float3 noise = color * its;
            float noiseStrength = max(0.0f, u.noiseDensity * (1.0f - brightness));
            color = mix(color, noise, noiseStrength);
        }

        if (u.vignetteStrength > 0.001f) {
            float Y = dot(color, float3(0.2125f, 0.7154f, 0.0721f));
            float2 vuv = float2((uv.x - 0.5f) * 0.75f + 0.5f, uv.y);
            float dist = distance(vuv, float2(0.5f, 0.5f));
            float p = 1.0f / pow(100.0f, 1.0f - Y);
            float3 darkColor = color * (1.0f - p) * smoothstep(1.4f, 0.2f, dist) + color * p;
            color = mix(color, darkColor, min(1.0f, u.vignetteStrength));
        }

        outTex.write(float4(clamp(color, 0.0f, 1.0f), px.a), gid);
    }

    // 6. Verbatim PreviewTone lmLook(c, uv, m) Shader (classes15.dex)
    inline float3 lmSat(float3 c, float s) {
        float y = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
        return mix(float3(y), c, s);
    }

    kernel void leica_preview_lm_look(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant PreviewLmUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 orig = px.rgb;
        float3 c = orig;
        float2 uv = (float2(gid) + 0.5f) / float2(float(W), float(H));
        float y = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
        int m = u.mode;

        if (m == 1) {
            float v = clamp((y - 0.5f) * 1.08f + 0.5f, 0.0f, 1.0f);
            c = float3(v);
        } else if (m == 2 || m == 3) {
            float warmth = 1.0f - smoothstep(0.65f, 1.0f, y);
            c += float3(0.010f, 0.003f, -0.007f) * warmth;
            c = lmSat(c, 1.06f);
            if (m == 3) {
                c = lmSat(c, 1.25f);
                c = (c - 0.5f) * 1.10f + 0.5f;
                c += float3(0.016f, 0.005f, -0.012f) * warmth;
            }
        } else if (m == 4) {
            c = lmSat(c, 0.96f);
            c = (c - 0.5f) * 1.03f + 0.5f;
            float v = smoothstep(0.25f, 0.78f, length(uv - float2(0.5f)));
            c *= (1.0f - 0.12f * v);
        } else if (m == 5) {
            float sh = 1.0f - smoothstep(0.15f, 0.65f, y);
            float hi = smoothstep(0.35f, 0.85f, y);
            c += float3(-0.018f, 0.012f, 0.024f) * sh + float3(0.022f, 0.008f, -0.018f) * hi;
            c = lmSat(c, 0.96f);
            c = (c - 0.5f) * 1.04f + 0.5f;
        } else if (m == 6) {
            c += float3(-0.008f, 0.002f, 0.014f) * (1.0f - smoothstep(0.85f, 1.0f, y));
            c = lmSat(c, 1.035f);
            c = (c - 0.5f) * 0.98f + 0.5f;
        } else if (m == 7) {
            c += float3(0.012f) * (1.0f - smoothstep(0.05f, 0.4f, y));
            c = lmSat(c, 1.025f);
        }

        float3 outRgb = clamp(mix(orig, clamp(c, 0.0f, 1.0f), u.strength), 0.0f, 1.0f);
        outTex.write(float4(outRgb, px.a), gid);
    }
    """
}
