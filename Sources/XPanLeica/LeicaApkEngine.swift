import Foundation
import UIKit
import CoreImage
import CoreGraphics
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph

// MARK: - Scene Stats & FilmTone Parameters (Exact port of FilmTone.java & LeicaDaylight.java from leica.apk)

struct LeicaSceneMetrics {
    var p50: Float = 0.45
    var p998: Float = 0.96
    var estimatedCCT: Float = 5200.0
    var estimatedLux: Float = 400.0
    var wbGainR: Float = 1.0
    var wbGainG: Float = 1.0
    var wbGainB: Float = 1.0
    var isDaylight: Bool = true
    var isIndoor: Bool = false

    /// FilmTone.denoise(iso): ramps smoothly 0..1 across ISO 400..2400
    static func filmDenoise(iso: Float) -> Float {
        max(0, min(1, (iso - 400.0) / 2000.0))
    }

    /// FilmTone.detailStrength(iso): ramps from 0.40 (low ISO) down to 0.12 / 0.08 (high ISO 1600+)
    static func filmDetailStrength(iso: Float) -> Float {
        if iso <= 400.0 { return 0.40 }
        let t = max(0, min(1, (iso - 400.0) / 1200.0))
        return 0.40 - t * 0.28
    }

    /// FilmTone.gamma(p50, iso): ISO-bucketed midtone gamma curve (200..1600, capped at 1.08)
    static func filmGamma(p50: Float, iso: Float) -> Float {
        let isoT = max(0, min(1, (iso - 200.0) / 1400.0))
        let baseLift: Float = p50 < 0.50 ? (0.50 - p50) * 0.18 : 0.0
        let isoBoost: Float = 0.07 + 0.07 * isoT
        return max(0.88, min(1.08, 1.0 + baseLift * 0.55 + isoBoost * (p50 < 0.42 ? 1.0 : 0.35)))
    }

    /// FilmTone.whitePoint(p998): clamps 99.8th percentile cleanly into [0.82, 0.98]
    static func filmWhitePoint(p998: Float) -> Float {
        max(0.82, min(0.98, p998))
    }
}

// MARK: - Genuine leica.apk Processing Engine (FilmInput + MPSGraph m9_distill + B43Tone + LeicaDaylight + MadridShader)

final class LeicaApkEngine {
    static let shared = LeicaApkEngine()

    static let modeM9Legendary = 1
    static let modeM9Vibrant   = 2
    static let modeM3Monopan   = 3

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Compiled Metal compute pipelines (built from verbatim leica.apk GLSL -> MSL at startup, zero Xcode metal CLI needed!)
    private var filmInputPSO: MTLComputePipelineState?
    private var m9ApplyPSO: MTLComputePipelineState?
    private var leicaDaylightPSO: MTLComputePipelineState?
    private var madridFinishPSO: MTLComputePipelineState?

    // Exact B43Tone 17^3 3D LUT loaded directly from libb43tone.so .rodata (b43tone_lut17.bin)
    private var b43Cube: CubePayload?

    // Genuine m9_distill.onnx neural network on Apple GPU via MPSGraph (654,684 bytes exact float32 weights)
    private var m9Graph: MPSGraph?
    private var m9LowresPlaceholder: MPSGraphTensor?
    private var m9Grid12Output: MPSGraphTensor?
    private var m9Res3Output: MPSGraphTensor?
    private let m9LowresSize = 256 // Exact M9Distill.styledInternal lowres size (16-aligned -> 16x16 grid & 64x64 residual)
    private var isM9Loaded = false

    // Async non-blocking cache for 60fps live viewfinder preview of m9_distill!
    private let previewLock = NSLock()
    private var cachedGridTex: MTLTexture?  // 16x16 x 3 slices (packed as 48x16 RGBA16F or 3 RGBA32F textures)
    private var cachedGridA0: MTLTexture?   // rows 0 of 3x3 affine + B.r
    private var cachedGridA1: MTLTexture?   // rows 1 of 3x3 affine + B.g
    private var cachedGridA2: MTLTexture?   // rows 2 of 3x3 affine + B.b
    private var cachedResTex: MTLTexture?   // 64x64 RGBA32F residual (rgb, 0)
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
            self.ciContext = CIContext(mtlDevice: d, options: [
                .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
                .workingFormat: CIFormat.RGBAh,
                .cacheIntermediates: false
            ])
        } else {
            self.ciContext = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB()])
        }

        compileMetalShaders()
        loadB43ToneCube()
        buildM9DistillMPSGraph()
    }

    // MARK: - 1. Load Exact B43Tone 17x17x17 Delta LUT (Extracted from libb43tone.so .rodata)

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

        // libb43tone.so .rodata is R-major: ((r * 17 + g) * 17 + b) * 3 signed int8 deltas
        // CoreImage CIColorCube is B-major: ((b * 17 + g) * 17 + r) * 4 float32 RGBA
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

    // MARK: - 2. Build Genuine m9_distill.onnx Neural Network in Apple MPSGraph

    private func buildM9DistillMPSGraph() {
        guard device != nil,
              let url = Bundle.module.url(forResource: "m9_distill_weights", withExtension: "bin", subdirectory: "leica_engine"),
              let blob = try? Data(contentsOf: url),
              blob.count == 654_684 else {
            return
        }

        let graph = MPSGraph()
        let lowN = NSNumber(value: m9LowresSize)
        let input = graph.placeholder(shape: [1, 3, lowN, lowN], dataType: .float32, name: "lowres")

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
        var h = conv3x3(input, outC: 48, inC: 3, stride: 2, relu: true, name: "enc0")   // 128x128
        h = conv3x3(h, outC: 48, inC: 48, stride: 2, relu: true, name: "enc2")          // 64x64
        h = conv3x3(h, outC: 48, inC: 48, stride: 2, relu: true, name: "enc4")          // 32x32
        h = conv3x3(h, outC: 48, inC: 48, stride: 2, relu: true, name: "enc6")          // 16x16
        h = conv3x3(h, outC: 48, inC: 48, stride: 1, relu: true, name: "enc8_0")        // 16x16
        h = conv3x3(h, outC: 48, inC: 48, stride: 1, relu: true, name: "enc8_2")        // 16x16
        h = conv3x3(h, outC: 48, inC: 48, stride: 1, relu: true, name: "enc9_0")        // 16x16
        h = conv3x3(h, outC: 48, inC: 48, stride: 1, relu: true, name: "enc9_2")        // 16x16

        // Branch A: head_grid Conv1x1 (48 -> 12) => [1, 12, 16, 16] spatially-varying 3x4 affine color transform!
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

        // Branch B: dec (2x bilinear -> Conv3x3 48->24 ReLU -> 2x bilinear -> Conv3x3 24->24 ReLU -> Conv3x3 24->3)
        let d0 = graph.resize(h, size: [32, 32], mode: .bilinear, centerResult: true, alignCorners: false, layout: .NCHW, name: "dec0")
        let d1 = conv3x3(d0, outC: 24, inC: 48, stride: 1, relu: true, name: "dec1")
        let d3 = graph.resize(d1, size: [64, 64], mode: .bilinear, centerResult: true, alignCorners: false, layout: .NCHW, name: "dec3")
        let d4 = conv3x3(d3, outC: 24, inC: 24, stride: 1, relu: true, name: "dec4")
        let res3 = conv3x3(d4, outC: 3, inC: 24, stride: 1, relu: false, name: "dec6")

        guard cursor == blob.count else { return }

        self.m9Graph = graph
        self.m9LowresPlaceholder = input
        self.m9Grid12Output = grid12
        self.m9Res3Output = res3
        self.isM9Loaded = true
    }

    // MARK: - 3. Compile Verbatim leica.apk Shaders into Native Metal Compute Kernels

    private func compileMetalShaders() {
        guard let dev = device else { return }
        let msl = Self.leicaMetalShaderSource
        guard let lib = try? dev.makeLibrary(source: msl, options: nil) else { return }
        if let f = lib.makeFunction(name: "leica_film_input") {
            filmInputPSO = try? dev.makeComputePipelineState(function: f)
        }
        if let f = lib.makeFunction(name: "leica_m9_apply_affine") {
            m9ApplyPSO = try? dev.makeComputePipelineState(function: f)
        }
        if let f = lib.makeFunction(name: "leica_daylight_warmth") {
            leicaDaylightPSO = try? dev.makeComputePipelineState(function: f)
        }
        if let f = lib.makeFunction(name: "leica_madrid_finish") {
            madridFinishPSO = try? dev.makeComputePipelineState(function: f)
        }
    }

    // MARK: - 4. Scene Metrics Analyzer (Histogram Percentiles + Image-Stat CCT Estimation)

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

        // Estimate CCT from neutral R/B ratio (iOS has no vendor AWB CCT key)
        var cct: Float = 5200.0
        var wbR: Float = 1.0, wbB: Float = 1.0
        if neutralCnt >= 16 && sumR > 0.01 && sumB > 0.01 && sumG > 0.01 {
            let mr = Float(sumR / Double(neutralCnt))
            let mg = Float(sumG / Double(neutralCnt))
            let mb = Float(sumB / Double(neutralCnt))
            let rbRatio = mr / max(mb, 0.01)
            // Higher R/B => warmer tungsten/indoor (~3000K), lower R/B => cooler shade/daylight (~6500K)
            cct = max(2600.0, min(8000.0, 5200.0 / max(0.55, min(1.85, rbRatio))))
            // Gentle FilmInput WB correction (clamped close to 1.0 so intentional atmosphere stays intact)
            wbR = max(0.92, min(1.08, pow(mg / max(mr, 0.01), 0.18)))
            wbB = max(0.92, min(1.08, pow(mg / max(mb, 0.01), 0.18)))
        }

        // Estimate lux from EV100: lux ≈ 2.5 * 2^EV100
        let ev100 = LunaAiEngine.ev100(aperture: aperture, exposureSec: exposureSec, iso: Double(iso))
        let estLux = Float(max(1.0, min(100_000.0, 2.5 * pow(2.0, ev100))))
        let isIndoor = (iso >= 160.0 || estLux < 260.0)
        let isDaylight = (!isIndoor && cct >= 4200.0)

        return LeicaSceneMetrics(
            p50: pct(0.50),
            p998: pct(0.998),
            estimatedCCT: cct,
            estimatedLux: estLux,
            wbGainR: wbR,
            wbGainG: 1.0,
            wbGainB: wbB,
            isDaylight: isDaylight,
            isIndoor: isIndoor
        )
    }

    // MARK: - 5. Full Legendary Post-Processing Chain (FilmInput -> m9_distill -> B43Tone -> LeicaDaylight -> MadridShader)

    /// Executes the authentic `leica.apk` Legendary neural pipeline!
    /// - `isPreview == true`: Runs cached non-blocking MPSGraph `m9_distill` grids + fast B43Tone + Madrid finish at 60fps.
    /// - `isPreview == false`: Runs full synchronous `FilmInput` -> `m9_distill` (MPSGraph) -> `B43Tone` -> `LeicaDaylight` -> `MadridShader`!
    func applyLeicaNeuralLook(
        to input: CIImage,
        mode: Int,
        strength: Double,
        iso: Float,
        isPreview: Bool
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

        var working = normalized

        // 1. FilmInput Pre-Grade (Full-res only: 5x5 bilateral + 9x9 joint-bilateral + white-point stretch + ISO gamma + skin-safe WB)
        let metrics: LeicaSceneMetrics
        if !isPreview {
            metrics = analyzeScene(working, iso: iso)
            if let preGraded = runFilmInputMetal(working, metrics: metrics, iso: iso, mono: isMono) {
                working = preGraded
            }
        } else {
            metrics = LeicaSceneMetrics()
        }

        // 2. Genuine m9_distill Neural Network (MPSGraph on Apple GPU -> full-res Metal affine + residual apply!)
        if isM9Loaded {
            if isPreview {
                // Non-blocking 60fps preview: apply latest cached neural grids immediately & refresh async every ~0.28s
                maybeRefreshPreviewM9Grids(from: working)
                if let neuralOut = applyCachedM9Grids(to: working) {
                    working = neuralOut
                }
            } else {
                // Full-resolution capture: run exact synchronous MPSGraph inference on THIS image!
                if let grids = runM9DistillInference(on: working),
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
                working = blendCI(original: working, filtered: res, amount: isMono ? 0.65 : 1.0)
            }
        }

        // 4. LeicaDaylight Warmth Ramp (M9 color modes) OR M3 Monopan silver-halide monochrome tone
        if isMono {
            if let monoFilter = CIFilter(name: "CIColorMatrix") {
                monoFilter.setValue(working, forKey: kCIInputImageKey)
                // Exact FilmInput mono weights (.46, .48, .06) from classes11.dex
                let wVec = CIVector(x: 0.46, y: 0.48, z: 0.06, w: 0)
                monoFilter.setValue(wVec, forKey: "inputRVector")
                monoFilter.setValue(wVec, forKey: "inputGVector")
                monoFilter.setValue(wVec, forKey: "inputBVector")
                if let res = monoFilter.outputImage { working = res.cropped(to: rect) }
            }
        } else if !isPreview {
            if let dl = runLeicaDaylightMetal(working, metrics: metrics, isVibrant: isVibrant) {
                working = dl
            }
        } else if isVibrant {
            if let vibCube = LutCatalog.shared.loadBundledCube(fileName: "n_vib_p.png") {
                let f = CIFilter.colorCubeWithColorSpace()
                f.inputImage = working
                f.cubeDimension = Float(vibCube.dimension)
                f.cubeData = vibCube.data
                f.colorSpace = colorSpace
                if let res = f.outputImage {
                    working = blendCI(original: working, filtered: res, amount: 0.32)
                }
            }
        }

        // 5. Verbatim MadridShader Density Finish (frag_madrid.c: vignette + optional 6-tap hash grain!)
        let vigStrength: Float = isMono ? 0.85 : (isVibrant ? 0.45 : 0.78)
        let grainDensity: Float = isPreview ? 0.0 : (isMono ? 0.095 : 0.045)
        if let madrid = applyMadridFinish(to: working, vignetteStrength: vigStrength, noiseDensity: grainDensity) {
            working = madrid
        }

        let blended = blendCI(original: normalized, filtered: working, amount: Double(s)).cropped(to: rect)
        if abs(extent.origin.x) > 0.01 || abs(extent.origin.y) > 0.01 {
            return blended.transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
        }
        return blended
    }

    // MARK: - 6. Standalone Verbatim MadridShader Finish (Used by Leica Authentic / Vibrant & FilmFx!)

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
        let a0: MTLTexture // 16x16 RGBA32F (A[0,0], A[0,1], A[0,2], B[0])
        let a1: MTLTexture // 16x16 RGBA32F (A[1,0], A[1,1], A[1,2], B[1])
        let a2: MTLTexture // 16x16 RGBA32F (A[2,0], A[2,1], A[2,2], B[2])
        let res: MTLTexture // 64x64 RGBA32F (resR, resG, resB, 0)
    }

    private func maybeRefreshPreviewM9Grids(from ciImage: CIImage) {
        let now = CFAbsoluteTimeGetCurrent()
        previewLock.lock()
        let needFirst = (cachedGridA0 == nil)
        let shouldRun = !inferBusy && (needFirst || (now - lastInferTime >= 0.25))
        if shouldRun {
            inferBusy = true
            lastInferTime = now
        }
        previewLock.unlock()
        guard shouldRun else { return }

        // Render small 256x256 RGB immediately so preview CVPixelBuffer is never retained across threads
        guard let lowresData = prepareLowresNCHW(from: ciImage) else {
            previewLock.lock(); inferBusy = false; previewLock.unlock()
            return
        }

        inferQueue.async { [weak self] in
            guard let self = self else { return }
            let grids = self.executeM9Graph(lowresNCHW: lowresData)
            self.previewLock.lock()
            if let g = grids {
                self.cachedGridA0 = g.a0
                self.cachedGridA1 = g.a1
                self.cachedGridA2 = g.a2
                self.cachedResTex = g.res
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

    private func runM9DistillInference(on ciImage: CIImage) -> M9GridTextures? {
        guard let lowresData = prepareLowresNCHW(from: ciImage) else { return nil }
        return executeM9Graph(lowresNCHW: lowresData)
    }

    private func prepareLowresNCHW(from ciImage: CIImage) -> Data? {
        let n = m9LowresSize
        let e = ciImage.extent
        guard e.width > 4, e.height > 4 else { return nil }
        let scaled = ciImage
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(n) / e.width, y: CGFloat(n) / e.height))
        var rgba = [UInt8](repeating: 0, count: n * n * 4)
        ciContext.render(scaled, toBitmap: &rgba, rowBytes: n * 4, bounds: CGRect(x: 0, y: 0, width: n, height: n), format: .RGBA8, colorSpace: colorSpace)

        let plane = n * n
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

    private func executeM9Graph(lowresNCHW: Data) -> M9GridTextures? {
        guard let dev = device,
              let queue = commandQueue,
              let graph = m9Graph,
              let inputPh = m9LowresPlaceholder,
              let gridT = m9Grid12Output,
              let resT = m9Res3Output else {
            return nil
        }

        let mpsDev = MPSGraphDevice(mtlDevice: dev)
        let lowN = NSNumber(value: m9LowresSize)
        let inputData = MPSGraphTensorData(device: mpsDev, data: lowresNCHW, shape: [1, 3, lowN, lowN], dataType: .float32)

        let results = graph.run(
            with: queue,
            feeds: [inputPh: inputData],
            targetTensors: [gridT, resT],
            targetOperations: nil
        )

        guard let gridTD = results[gridT], let resTD = results[resT] else { return nil }

        // Read back tiny 16x16x12 (12 KB) and 64x64x3 (49 KB) float32 tensors into RGBA32F Metal textures for hardware bilinear sampling!
        let gDim = m9LowresSize / 16 // 16
        let gPlane = gDim * gDim
        var gBuf = [Float](repeating: 0, count: 12 * gPlane)
        gridTD.mpsndarray().readBytes(&gBuf, strideBytes: nil)

        let rDim = m9LowresSize / 4 // 64
        let rPlane = rDim * rDim
        var rBuf = [Float](repeating: 0, count: 3 * rPlane)
        resTD.mpsndarray().readBytes(&rBuf, strideBytes: nil)

        var a0 = [Float](repeating: 0, count: gPlane * 4)
        var a1 = [Float](repeating: 0, count: gPlane * 4)
        var a2 = [Float](repeating: 0, count: gPlane * 4)
        for i in 0..<gPlane {
            let p = i * 4
            // Row 0 of 3x3 affine + B[0] (channel 9)
            a0[p]     = gBuf[0 * gPlane + i]
            a0[p + 1] = gBuf[1 * gPlane + i]
            a0[p + 2] = gBuf[2 * gPlane + i]
            a0[p + 3] = gBuf[9 * gPlane + i]
            // Row 1 of 3x3 affine + B[1] (channel 10)
            a1[p]     = gBuf[3 * gPlane + i]
            a1[p + 1] = gBuf[4 * gPlane + i]
            a1[p + 2] = gBuf[5 * gPlane + i]
            a1[p + 3] = gBuf[10 * gPlane + i]
            // Row 2 of 3x3 affine + B[2] (channel 11)
            a2[p]     = gBuf[6 * gPlane + i]
            a2[p + 1] = gBuf[7 * gPlane + i]
            a2[p + 2] = gBuf[8 * gPlane + i]
            a2[p + 3] = gBuf[11 * gPlane + i]
        }

        var resRGBA = [Float](repeating: 0, count: rPlane * 4)
        for i in 0..<rPlane {
            let p = i * 4
            resRGBA[p]     = max(-16.0, min(16.0, rBuf[0 * rPlane + i]))
            resRGBA[p + 1] = max(-16.0, min(16.0, rBuf[1 * rPlane + i]))
            resRGBA[p + 2] = max(-16.0, min(16.0, rBuf[2 * rPlane + i]))
            resRGBA[p + 3] = 0.0
        }

        guard let tA0 = makeFloat4Texture(width: gDim, height: gDim, floats: a0),
              let tA1 = makeFloat4Texture(width: gDim, height: gDim, floats: a1),
              let tA2 = makeFloat4Texture(width: gDim, height: gDim, floats: a2),
              let tRes = makeFloat4Texture(width: rDim, height: rDim, floats: resRGBA) else {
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
            whitePoint: LeicaSceneMetrics.filmWhitePoint(p998: metrics.p998),
            detailStrength: LeicaSceneMetrics.filmDetailStrength(iso: iso),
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

        // Exact LeicaDaylight warmth classification (classes13.dex: CCT 3200..5200K, daylight/indoor ramps)
        let cctNorm = max(0, min(1, (metrics.estimatedCCT - 3200.0) / 2000.0))
        let redGain: Float = metrics.isDaylight ? (1.02 + 0.035 * cctNorm) : (metrics.isIndoor ? 0.99 : 1.01)
        let blueGain: Float = metrics.isDaylight ? (0.985 - 0.025 * cctNorm) : (metrics.isIndoor ? 1.02 : 0.99)
        var u = DaylightUniforms(
            redGain: redGain,
            blueGain: blueGain,
            vibranceBoost: isVibrant ? 0.22 : 0.0,
            _pad: 0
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

    // MARK: - Metal Texture & Dispatch Helpers

    private func makeTexture(width: Int, height: Int, format: MTLPixelFormat, usage: MTLTextureUsage) -> MTLTexture? {
        guard let dev = device else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = usage
        desc.storageMode = .shared
        return dev.makeTexture(descriptor: desc)
    }

    private func makeFloat4Texture(width: Int, height: Int, floats: [Float]) -> MTLTexture? {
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

    private func renderCIImageToTexture(_ ciImage: CIImage, width: Int, height: Int) -> MTLTexture? {
        guard let queue = commandQueue,
              let tex = makeTexture(width: width, height: height, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer() else {
            return nil
        }
        // CIContext.render(to: mtlTexture) naturally writes top-of-image to MTLTexture y = 0!
        let e = ciImage.extent
        let shifted = (abs(e.origin.x) > 0.01 || abs(e.origin.y) > 0.01)
            ? ciImage.transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            : ciImage
        ciContext.render(
            shifted,
            to: tex,
            commandBuffer: cmdBuf,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: colorSpace
        )
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return tex
    }

    private func textureToCIImage(_ tex: MTLTexture, origin: CGPoint) -> CIImage? {
        // CIImage(mtlTexture:) treats tex y = 0 as bottom-left; .downMirrored restores upright top-left image space!
        guard var ci = CIImage(mtlTexture: tex, options: [.colorSpace: colorSpace])?.oriented(.downMirrored) else { return nil }
        let e = ci.extent
        if abs(e.origin.x - origin.x) > 0.01 || abs(e.origin.y - origin.y) > 0.01 {
            ci = ci.transformed(by: CGAffineTransform(translationX: origin.x - e.origin.x, y: origin.y - e.origin.y))
        }
        return ci
    }

    private func dispatch2D(enc: MTLComputeCommandEncoder, pso: MTLComputePipelineState, width: Int, height: Int) {
        let tw = min(16, pso.threadExecutionWidth)
        let th = min(16, max(1, pso.maxTotalThreadsPerThreadgroup / tw))
        let tg = MTLSize(width: tw, height: th, depth: 1)
        let grid = MTLSize(width: width, height: height, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
    }

    private func blendCI(original: CIImage, filtered: CIImage, amount: Double) -> CIImage {
        if amount >= 0.998 { return filtered }
        if amount <= 0.002 { return original }
        let d = CIFilter.dissolveTransition()
        d.inputImage = original
        d.targetImage = filtered
        d.time = Float(amount)
        return d.outputImage ?? filtered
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
        var vibranceBoost: Float
        var _pad: Float
    }

    private struct MadridUniforms {
        var vignetteStrength: Float
        var noiseDensity: Float
        var frameNumberCount: Float
        var _pad: Float
    }

    // MARK: - Verbatim Metal Shader Source (Ported directly from leica.apk classes11.dex & frag_madrid.c)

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
        float vibranceBoost;
        float _pad;
    };

    struct MadridUniforms {
        float vignetteStrength;
        float noiseDensity;
        float frameNumberCount;
        float _pad;
    };

    inline float3 srgb_to_linear(float3 c) {
        return mix(c / 12.92f, pow(max((c + 0.055f) / 1.055f, float3(0.0f)), float3(2.4f)), step(float3(0.04045f), c));
    }

    inline float3 linear_to_srgb(float3 c) {
        return mix(c * 12.92f, 1.055f * pow(max(c, float3(0.0f)), float3(1.0f / 2.4f)) - 0.055f, step(float3(0.0031308f), c));
    }

    // 1. Verbatim FilmInput Shader (classes11.dex: 5x5 bilateral -> 9x9 joint-bilateral -> white-point stretch -> center boost -> ISO gamma -> skin/neutral WB)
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

        // 5x5 edge-preserving bilateral pre-filter (exact constants: .0144 / .0256, mix .55 / .75)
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

        // 9x9 joint-bilateral luma/chroma denoise (exact guide (.25, .65, .10), sigma2 .0036 / .08, mix .85 / .98)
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

        // White-point stretch above 0.65
        float stretched = 0.65f + (l - 0.65f) * 0.35f / max(0.20f, u.whitePoint - 0.65f);
        l = mix(l, min(1.0f, stretched), smoothstep(0.65f, 0.85f, l));

        // Center micro-illumination boost +12%*(1-r^2)^2 midtone-masked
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

        // Neutral & skin-protected white balance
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

    // 2. Full-Resolution m9_distill.onnx Spatially-Varying 3x4 Affine + Spatial Residual Apply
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

        // Hardware bilinear half_pixel sampling matches ONNX Resize(mode=linear, coordinate_transformation_mode=half_pixel)!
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

    // 3. LeicaDaylight Warmth Ramp (classes13.dex: breakpoints 80..175 / 78..172 / 115, smooth midtone warmth)
    kernel void leica_daylight_warmth(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant DaylightUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 c = px.rgb;
        float lum255 = (0.2126f * c.r + 0.7152f * c.g + 0.0722f * c.b) * 255.0f;

        // Smooth luminance ramp from classes13.dex (rises 80..115, tapers gently above 175 so highlights stay crisp white)
        float midMask = smoothstep(40.0f, 115.0f, lum255) * (1.0f - 0.55f * smoothstep(175.0f, 245.0f, lum255));
        float rGain = mix(1.0f, u.redGain, midMask);
        float bGain = mix(1.0f, u.blueGain, midMask);
        c.r = clamp(c.r * rGain, 0.0f, 1.0f);
        c.b = clamp(c.b * bGain, 0.0f, 1.0f);

        if (u.vibranceBoost > 0.001f) {
            float y = 0.2126f * c.r + 0.7152f * c.g + 0.0722f * c.b;
            float mx = max(c.r, max(c.g, c.b));
            float mn = min(c.r, min(c.g, c.b));
            float satMask = (1.0f - (mx - mn));
            c = clamp(mix(float3(y), c, 1.0f + u.vibranceBoost * satMask), 0.0f, 1.0f);
        }

        outTex.write(float4(c, px.a), gid);
    }

    // 4. Verbatim MadridShader Density Vignette + 6-Tap Hash Grain (assets/shading_script/frag_madrid.c)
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

        // Exact frag_madrid.c colorNoise (including authentic swapped grain luma weights 0.299, 0.114, 0.587!)
        if (u.noiseDensity > 0.001f) {
            float its = madrid_n6rand(uv, u.frameNumberCount) * 2.0f;
            float brightness = color.x * 0.299f + color.y * 0.114f + color.z * 0.587f;
            float3 noise = color * its;
            float noiseStrength = max(0.0f, u.noiseDensity * (1.0f - brightness));
            color = mix(color, noise, noiseStrength);
        }

        // Exact frag_madrid.c colorDark density vignette: pow = 1 / pow(100, 1 - Y), smoothstep(1.4, 0.2, dist)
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
    """
}
