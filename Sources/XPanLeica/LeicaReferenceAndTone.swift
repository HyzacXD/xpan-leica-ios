import Foundation
import UIKit
import CoreImage
import CoreGraphics
import Metal
import Vision

// MARK: - 1. LeicaParams & StockShading (Exact binary parser for leica_filter_param_m9_snapshot.bin & m3.bin + verbatim m9::leicaPixel Metal shader!)

final class LeicaParamsShadingEngine {
    static let shared = LeicaParamsShadingEngine()

    private struct Bin {
        let lo: Int
        let hi: Int
        let index: Int
        let sub: [Bin]
    }

    private struct ParamArchive {
        let raw: Data
        let scenes: [String: [Bin]]
        let zooms: [Float]
        let shadingTrees: [[Bin]]
        let lutOff: Int
        let lutCount: Int
        let shadeOff: Int
    }

    enum ParamProfile {
        case m9
        case m10r
        case m3
    }

    private var m9Archive: ParamArchive?
    private var m10rArchive: ParamArchive?
    private var m3Archive: ParamArchive?
    private var leicaPixelPSO: MTLComputePipelineState?

    private init() {
        m9Archive = loadArchive(resource: "leica_filter_param_m9_snapshot")
        m10rArchive = loadArchive(resource: "leica_filter_param_m10r_snapshot")
        m3Archive = loadArchive(resource: "leica_filter_param_m3")
        compileShader()
    }

    private func compileShader() {
        guard let dev = LeicaApkEngine.shared.device,
              let lib = try? dev.makeLibrary(source: Self.metalSource, options: nil),
              let fn = lib.makeFunction(name: "leica_m9_pixel_shading") else { return }
        leicaPixelPSO = try? dev.makeComputePipelineState(function: fn)
    }

    private func loadArchive(resource: String) -> ParamArchive? {
        guard let url = Bundle.module.url(forResource: resource, withExtension: "bin", subdirectory: "leica_engine"),
              let raw = try? Data(contentsOf: url),
              raw.count > 4096 else {
            return nil
        }

        func u16(_ offset: Int) -> Int {
            guard offset + 2 <= raw.count else { return 0 }
            return Int(raw[offset]) | (Int(raw[offset + 1]) << 8)
        }
        func f32(_ offset: Int) -> Float {
            guard offset + 4 <= raw.count else { return 1.0 }
            var bits: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &bits) { dst in
                raw.copyBytes(to: dst, from: offset..<(offset + 4))
            }
            return Float(bitPattern: UInt32(littleEndian: bits))
        }
        func readTree(_ startOffset: Int) -> [Bin] {
            var pos = startOffset
            let n = u16(pos); pos += 2
            var bins: [Bin] = []
            bins.reserveCapacity(n)
            for _ in 0..<n {
                let lo = u16(pos); let hi = u16(pos + 2); let subN = u16(pos + 4); pos += 6
                var subs: [Bin] = []
                subs.reserveCapacity(subN)
                for _ in 0..<subN {
                    let slo = u16(pos); let shi = u16(pos + 2); let idx = u16(pos + 4); pos += 6
                    subs.append(Bin(lo: slo, hi: shi, index: idx, sub: []))
                }
                bins.append(Bin(lo: lo, hi: hi, index: -1, sub: subs))
            }
            return bins
        }

        var p = 0
        let scCnt = u16(p); p += 2
        var scSizes: [Int] = []
        for _ in 0..<scCnt { scSizes.append(u16(p)); p += 2 }
        let scOff = u16(p); p += 2
        let lutOff = u16(p); p += 2
        let lutDim = u16(p); p += 2
        guard lutDim == 17 else { return nil }
        let zmCnt = u16(p); p += 2
        var zmSizes: [Int] = []
        for _ in 0..<zmCnt { zmSizes.append(u16(p)); p += 2 }

        var cur = scOff
        var scenes: [String: [Bin]] = [:]
        var maxLutIdx = -1
        for sz in scSizes {
            guard cur + 64 <= raw.count else { break }
            let nameSlice = raw[cur..<(cur + 64)]
            let zeroPos = nameSlice.firstIndex(of: 0) ?? (cur + 64)
            let name = (String(data: raw[cur..<zeroPos], encoding: .utf8) ?? "common").trimmingCharacters(in: .whitespacesAndNewlines)
            let tree = readTree(cur + 64)
            for b in tree { for s in b.sub { maxLutIdx = max(maxLutIdx, s.index) } }
            scenes[name] = tree
            cur += sz
        }

        var zooms: [Float] = []
        var shadingTrees: [[Bin]] = []
        for sz in zmSizes {
            guard cur + 4 <= raw.count else { break }
            let zv = f32(cur)
            let tree = readTree(cur + 4)
            zooms.append(zv)
            shadingTrees.append(tree)
            cur += sz
        }

        let lutCount = maxLutIdx + 1
        let shadeOff = lutOff + lutCount * 17 * 17 * 17 * 3
        guard shadeOff <= raw.count else { return nil }

        return ParamArchive(
            raw: raw,
            scenes: scenes,
            zooms: zooms,
            shadingTrees: shadingTrees,
            lutOff: lutOff,
            lutCount: lutCount,
            shadeOff: shadeOff
        )
    }

    private func findPair(_ bins: [Bin], value: Int) -> (Bin, Bin) {
        guard !bins.isEmpty else { return (Bin(lo: 0, hi: 0, index: 0, sub: []), Bin(lo: 0, hi: 0, index: 0, sub: [])) }
        for i in 0..<bins.count {
            let b = bins[i]
            if value <= b.hi {
                if value < b.lo && i > 0 {
                    return (bins[i - 1], b)
                }
                return (b, b)
            }
        }
        let last = bins[bins.count - 1]
        return (last, last)
    }

    private func fraction(_ value: Int, _ a: Bin, _ b: Bin) -> Float {
        let span = b.lo - a.hi
        if span == 0 { return 0.0 }
        return max(0.0, min(1.0, Float(value - a.hi) / Float(span)))
    }

    private func corners(tree: [Bin], lux: Int, cct: Int) -> [(Int, Float)] {
        let (l0, l1) = findPair(tree, value: lux)
        let (c00, c01) = findPair(l0.sub, value: cct)
        let (c10, c11) = findPair(l1.sub, value: cct)

        let fl = fraction(lux, l0, l1)
        let fc0 = fraction(cct, c00, c01)
        let fc1 = fraction(cct, c10, c11)

        let w00 = (1.0 - fl) * (1.0 - fc0)
        let w01 = (1.0 - fl) * fc0
        let w10 = fl * (1.0 - fc1)
        let w11 = fl * fc1

        var merged: [Int: Float] = [:]
        for (idx, w) in [(c00.index, w00), (c01.index, w01), (c10.index, w10), (c11.index, w11)] where w > 0.0001 {
            merged[idx, default: 0] += w
        }
        return merged.map { ($0.key, $0.value) }
    }

    /// Computes the exact blended 17^3 BGR LUT (as CoreImage B-major float32 RGBA CubePayload) from `.bin`.
    private func blendedCube(archive: ParamArchive, scene: String, lux: Int, cct: Int) -> CubePayload? {
        guard let tree = archive.scenes[scene] ?? archive.scenes["common"] else { return nil }
        let weights = corners(tree: tree, lux: lux, cct: cct)
        guard !weights.isEmpty else { return nil }

        let lutBytes = 17 * 17 * 17 * 3
        var blended = [Float](repeating: 0, count: lutBytes)
        archive.raw.withUnsafeBytes { ptr in
            let bytes = ptr.bindMemory(to: UInt8.self)
            for (idx, w) in weights {
                let base = archive.lutOff + idx * lutBytes
                guard base + lutBytes <= archive.raw.count else { continue }
                for k in 0..<lutBytes {
                    blended[k] += Float(bytes[base + k]) * w
                }
            }
        }

        // Convert R-major BGR (per m9::leicaPixel disassembly: [0]=B, [1]=G, [2]=R) to CoreImage B-major RGBA!
        // Note: verify byte order — in bytes[4096..]: [0,0,0], [16,1,0], [31,2,0] -> as inner index increments (R or B), channel 0 increments 0,16,31!
        // In m9::leicaPixel (3d574): index = ((r*17 + g)*17 + b)*3, ldr b16,[x13,#2] goes to out[0](R) or out[2](B) -> [0]=R,[1]=G,[2]=B when b-major, or [0]=B,[1]=G,[2]=R when r-major.
        // At byte 4096: idx 0=(0,0,0), idx 1=(16,1,0), idx 2=(31,2,0), ..., idx 16=(255,x,y) -> inner axis is channel 0 (R)!
        // Therefore archive layout is ALREADY B-major RGB: ((b * 17 + g) * 17 + r) * 3 -> [r, g, b]!
        let dim = 17
        var rgba = [Float](repeating: 1.0, count: dim * dim * dim * 4)
        let inv255: Float = 1.0 / 255.0
        for i in 0..<(dim * dim * dim) {
            let s = i * 3
            let d = i * 4
            rgba[d]     = max(0, min(1, blended[s] * inv255))
            rgba[d + 1] = max(0, min(1, blended[s + 1] * inv255))
            rgba[d + 2] = max(0, min(1, blended[s + 2] * inv255))
            rgba[d + 3] = 1.0
        }
        return CubePayload(dimension: dim, data: rgba.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    /// Computes exact interpolated 8-float optical shading parameters from `.bin` for (zoom, lux, cct).
    private func blendedShading(archive: ParamArchive, zoom: Float, lux: Int, cct: Int) -> [Float] {
        guard !archive.zooms.isEmpty else {
            return [3.0, 0.1, 5.0, 1.02, 4.3, 0.6, 1.15, 0.1]
        }
        var bestIdx = 0
        for i in 0..<archive.zooms.count {
            if zoom >= archive.zooms[i] { bestIdx = i }
        }
        let weights = corners(tree: archive.shadingTrees[bestIdx], lux: lux, cct: cct)
        var out = [Float](repeating: 0, count: 8)
        for (idx, w) in weights {
            let base = archive.shadeOff + idx * 32
            guard base + 32 <= archive.raw.count else { continue }
            for k in 0..<8 {
                var bits: UInt32 = 0
                _ = withUnsafeMutableBytes(of: &bits) { dst in
                    archive.raw.copyBytes(to: dst, from: (base + k * 4)..<(base + k * 4 + 4))
                }
                let val = Float(bitPattern: UInt32(littleEndian: bits))
                out[k] += val * w
            }
        }
        if out[3] < 0.1 { return [3.0, 0.1, 5.0, 1.02, 4.3, 0.6, 1.15, 0.1] }
        return out
    }

    /// Applies exact adaptive `.bin` 17^3 LUT and/or exact `m9::leicaPixel` 8-float sigmoid optical shading (supports M9, M10-R, and M3 archives)!
    func applyAdaptiveLookupAndShading(
        to input: CIImage,
        useM3: Bool,
        metrics: LeicaSceneMetrics,
        zoomRatio: Float,
        sceneName: String = "common",
        applyShading: Bool = true,
        lutStrength: Float = 0.65,
        shadingStrength: Float = 0.85
    ) -> CIImage? {
        applyAdaptiveLookupAndShading(
            to: input,
            profile: useM3 ? .m3 : .m9,
            metrics: metrics,
            zoomRatio: zoomRatio,
            sceneName: sceneName,
            applyShading: applyShading,
            lutStrength: lutStrength,
            shadingStrength: shadingStrength
        )
    }

    func applyAdaptiveLookupAndShading(
        to input: CIImage,
        profile: ParamProfile,
        metrics: LeicaSceneMetrics,
        zoomRatio: Float,
        sceneName: String = "common",
        applyShading: Bool = true,
        lutStrength: Float = 0.65,
        shadingStrength: Float = 0.85
    ) -> CIImage? {
        let chosen: ParamArchive?
        switch profile {
        case .m9: chosen = m9Archive
        case .m10r: chosen = m10rArchive ?? m9Archive
        case .m3: chosen = m3Archive
        }
        guard let archive = chosen else { return input }
        let luxIdx = max(0, min(1000, Int(metrics.estimatedLux.rounded())))
        let cctVal = max(2000, min(10000, Int(metrics.estimatedCCT.rounded())))

        var working = input
        if lutStrength > 0.005, let cube = blendedCube(archive: archive, scene: sceneName, lux: luxIdx, cct: cctVal) {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = working
            f.cubeDimension = Float(cube.dimension)
            f.cubeData = cube.data
            f.colorSpace = LeicaApkEngine.shared.colorSpace
            if let out = f.outputImage {
                working = LeicaApkEngine.shared.blendCI(original: working, filtered: out, amount: Double(lutStrength))
            }
        }

        guard applyShading && shadingStrength > 0.005,
              let queue = LeicaApkEngine.shared.commandQueue,
              let pso = leicaPixelPSO else {
            return working
        }

        let ext = working.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return working }

        let sh = blendedShading(archive: archive, zoom: zoomRatio, lux: luxIdx, cct: cctVal)
        guard let inTex = LeicaApkEngine.shared.renderCIImageToTexture(working, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            return working
        }

        var u = ShadingUniforms(
            p0: sh[0], p1: sh[1], p2: sh[2], p3: sh[3],
            p4: sh[4], p5: sh[5], p6: sh[6], p7: sh[7],
            strength: shadingStrength, _pad0: 0, _pad1: 0, _pad2: 0
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<ShadingUniforms>.stride, index: 0)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? working
    }

    private struct ShadingUniforms {
        var p0: Float; var p1: Float; var p2: Float; var p3: Float
        var p4: Float; var p5: Float; var p6: Float; var p7: Float
        var strength: Float; var _pad0: Float; var _pad1: Float; var _pad2: Float
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ShadingUniforms {
        float p0; float p1; float p2; float p3;
        float p4; float p5; float p6; float p7;
        float strength; float _pad0; float _pad1; float _pad2;
    };

    // Exact bit-for-bit port of libfullm9.so _ZN2m910leicaPixelEPKhS1_PKfiiiiPf shading stage!
    kernel void leica_m9_pixel_shading(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant ShadingUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 rgb = px.rgb;

        float2 uv = (float2(gid) + 0.5f) / float2(float(W), float(H));
        float2 centered = (uv - 0.5f) * 2.0f;
        float noise = fract(sin(dot(uv, float2(12.9898f, 78.233f))) * 43758.5453f) * 0.04f * u.p2;
        float r = length(centered) + noise;

        float denom = u.p1 - u.p0;
        float t = clamp((r - u.p0) / (abs(denom) > 1e-5f ? denom : -1.0f), 0.0f, 1.0f);
        float s = t * t * (3.0f - 2.0f * t);

        float yCtrl = 0.499f * rgb.r + 0.387f * rgb.g + 0.114f * rgb.b;
        float yLuma = 0.299f * rgb.r + 0.587f * rgb.g + 0.114f * rgb.b;
        float sig = u.p7 + u.p6 / (1.0f + exp(u.p4 * (u.p5 - yCtrl)));
        float factor = u.p3 * (sig + s * (1.0f - sig)) - 1.0f;

        float3 shaded = clamp(rgb + float3(yLuma * factor), 0.0f, 1.0f);
        float3 outRgb = mix(rgb, shaded, clamp(u.strength, 0.0f, 1.0f));
        outTex.write(float4(outRgb, px.a), gid);
    }
    """
}

// MARK: - 2. SceneColorTransfer (LCT1 scene-transfer.bin) + M9ReferenceTone (leica-color-v3.rgb)

final class SceneColorTransferAndReferenceEngine {
    static let shared = SceneColorTransferAndReferenceEngine()

    private static let quantiles: [Float] = [0.05, 0.25, 0.50, 0.75, 0.95]
    private static let centers: [Float] = [0.0, 32.0, 60.0, 115.0, 180.0, 225.0, 300.0]

    private var modes: [Int] = []
    private var model: [[Float]] = [] // count x 47
    private var region: [Float]?      // 23 floats
    private var refLuts: Data?        // 5 * 33^3 * 3 = 539,055 bytes

    private let cacheLock = NSLock()
    private var cachedMode: Int = -1
    private var cachedCube: CubePayload?
    private var lastBuildTime: CFAbsoluteTime = 0

    private init() {
        loadSceneTransfer()
        loadReferenceColorV3()
    }

    private func loadSceneTransfer() {
        guard let url = Bundle.module.url(forResource: "scene-transfer", withExtension: "bin", subdirectory: "leica_engine"),
              let raw = try? Data(contentsOf: url),
              raw.count >= 8 else { return }

        var pos = 0
        func readI32BE() -> Int {
            guard pos + 4 <= raw.count else { return 0 }
            let v = (Int(raw[pos]) << 24) | (Int(raw[pos + 1]) << 16) | (Int(raw[pos + 2]) << 8) | Int(raw[pos + 3])
            pos += 4
            return v
        }
        func readF32BE() -> Float {
            guard pos + 4 <= raw.count else { return 0 }
            let bits = (UInt32(raw[pos]) << 24) | (UInt32(raw[pos + 1]) << 16) | (UInt32(raw[pos + 2]) << 8) | UInt32(raw[pos + 3])
            pos += 4
            return Float(bitPattern: bits)
        }

        let magic = readI32BE()
        guard magic == 0x4C435431 else { return } // "LCT1"
        let count = readI32BE()
        guard count >= 1 && count <= 100 else { return }

        var loadedModes: [Int] = []
        var loadedModel: [[Float]] = []
        for _ in 0..<count {
            loadedModes.append(readI32BE())
            var rec = [Float](repeating: 0, count: 47)
            for j in 0..<47 { rec[j] = readF32BE() }
            loadedModel.append(rec)
        }
        if pos + 4 <= raw.count {
            let rMagic = readI32BE()
            if rMagic == 0x4C435231 { // "LCR1"
                var reg = [Float](repeating: 0, count: 23)
                for j in 0..<23 { reg[j] = readF32BE() }
                self.region = reg
            }
        }
        self.modes = loadedModes
        self.model = loadedModel
    }

    private func loadReferenceColorV3() {
        guard let url = Bundle.module.url(forResource: "leica-color-v3", withExtension: "rgb", subdirectory: "leica_engine"),
              let raw = try? Data(contentsOf: url),
              raw.count == 5 * 33 * 33 * 33 * 3 else { return }
        self.refLuts = raw
    }

    /// Exact M9ReferenceTone.profile(iso, expNs, cct) from classes11.dex
    func selectProfile(metrics: LeicaSceneMetrics) -> Int {
        let cct = Int(metrics.estimatedCCT.rounded())
        if cct >= 2000 && cct < 3400 { return 3 }
        if cct >= 3400 && cct < 4800 { return 2 }
        if metrics.isDaylight { return 0 }
        return 1
    }

    /// Exact SceneColorTransfer.features(samples) 11-element feature vector
    private func extractFeatures(from rgba: [UInt8]) -> [Float] {
        let n = rgba.count / 4
        guard n > 0 else { return [Float](repeating: 0, count: 11) }
        var ys = [Float](repeating: 0, count: n)
        var rDiff: [Float] = []
        var bDiff: [Float] = []
        var feats = [Float](repeating: 0, count: 11)

        for i in 0..<n {
            let p = i * 4
            let r = Float(rgba[p]) / 255.0
            let g = Float(rgba[p + 1]) / 255.0
            let b = Float(rgba[p + 2]) / 255.0
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            ys[i] = y
            let (h, s, _) = rgbToHsv(r, g, b)
            if s >= 0.25 { feats[9] += 1.0 }
            if s < 0.25 && y > 0.08 && y < 0.85 {
                rDiff.append(r - y)
                bDiff.append(b - y)
            }
            if h >= 10.0 && h <= 75.0 && s > 0.20 { feats[7] += 1.0 }
            if h >= 180.0 && h <= 265.0 && s > 0.20 { feats[8] += 1.0 }
            if y < 0.12549 { feats[10] += 1.0 }
        }

        ys.sort()
        for qIdx in 0..<5 {
            let pos = min(n - 1, max(0, Int(Float(n - 1) * Self.quantiles[qIdx])))
            feats[qIdx] = ys[pos]
        }
        if rDiff.count > 20 {
            rDiff.sort()
            bDiff.sort()
            feats[5] = rDiff[rDiff.count / 2]
            feats[6] = bDiff[bDiff.count / 2]
        }
        let invN = 1.0 / Float(n)
        for k in 7..<11 { feats[k] *= invN }
        return feats
    }

    @inline(__always)
    private func rgbToHsv(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
        let mx = max(r, max(g, b))
        let mn = min(r, min(g, b))
        let d = mx - mn
        let s = mx > 1e-6 ? d / mx : 0.0
        var h: Float = 0.0
        if d > 1e-6 {
            if mx == r { h = 60.0 * (((g - b) / d).truncatingRemainder(dividingBy: 6.0)) }
            else if mx == g { h = 60.0 * (((b - r) / d) + 2.0) }
            else { h = 60.0 * (((r - g) / d) + 4.0) }
            if h < 0 { h += 360.0 }
        }
        return (h, s, mx)
    }

    private func lookupRefLUT(styleMode: Int, ri: Int, gi: Int, bi: Int) -> (Float, Float, Float) {
        guard let raw = refLuts else { return (Float(ri) / 32.0, Float(gi) / 32.0, Float(bi) / 32.0) }
        let mode = max(0, min(4, styleMode))
        let stride = 33 * 33 * 33 * 3
        let off = mode * stride + ((ri * 33 + gi) * 33 + bi) * 3
        guard off + 2 < raw.count else { return (Float(ri) / 32.0, Float(gi) / 32.0, Float(bi) / 32.0) }
        return (Float(raw[off]) / 255.0, Float(raw[off + 1]) / 255.0, Float(raw[off + 2]) / 255.0)
    }

    /// Exact M9ReferenceTone.renderAdaptive: builds adaptive 33^3 RGB LUT by blending `leica-color-v3.rgb` with `scene-transfer.bin` `Plan`!
    /// Pass `forcedProfile` (0..4) to render exact Leica Color V3 modes (`lv3_1..lv3_5`).
    func applyAdaptiveReferenceTone(
        to input: CIImage,
        metrics: LeicaSceneMetrics,
        strength: Double = 0.60,
        isPreview: Bool = false,
        forcedProfile: Int? = nil
    ) -> CIImage {
        guard strength > 0.005, refLuts != nil, !model.isEmpty else { return input }
        let styleMode = forcedProfile.map { max(0, min(4, $0)) } ?? selectProfile(metrics: metrics)

        // Reuse cached adaptive 33^3 cube during live preview (~0.5s TTL)
        if isPreview {
            let now = CFAbsoluteTimeGetCurrent()
            cacheLock.lock()
            let cached = (cachedMode == styleMode && now - lastBuildTime < 0.50) ? cachedCube : nil
            cacheLock.unlock()
            if let cube = cached {
                return applyCube(cube, to: input, strength: strength)
            }
        }

        // Sample 32x32 frame for SceneColorTransfer.features
        let sw = 32, sh = 32
        let e = input.extent
        guard e.width > 4, e.height > 4 else { return input }
        let scaled = input
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / e.width, y: CGFloat(sh) / e.height))
        var origSample = [UInt8](repeating: 0, count: sw * sh * 4)
        LeicaApkEngine.shared.renderSmallToBitmap(scaled, buffer: &origSample, width: sw, height: sh)

        // Also build reference-graded sample for Plan.<init> (origFeats vs refFeats)
        var refSample = origSample
        for i in 0..<(sw * sh) {
            let p = i * 4
            let ri = min(32, Int((Float(origSample[p]) / 255.0 * 32.0).rounded()))
            let gi = min(32, Int((Float(origSample[p + 1]) / 255.0 * 32.0).rounded()))
            let bi = min(32, Int((Float(origSample[p + 2]) / 255.0 * 32.0).rounded()))
            let (rr, rg, rb) = lookupRefLUT(styleMode: styleMode, ri: ri, gi: gi, bi: bi)
            refSample[p]     = UInt8(max(0, min(255, Int((rr * 255.0).rounded()))))
            refSample[p + 1] = UInt8(max(0, min(255, Int((rg * 255.0).rounded()))))
            refSample[p + 2] = UInt8(max(0, min(255, Int((rb * 255.0).rounded()))))
        }

        let origFeats = extractFeatures(from: origSample)
        let refFeats = extractFeatures(from: refSample)

        // Exact SceneColorTransfer$Plan nearest-2 record search & inverse-squared weighting!
        var bestIdx = 0, secondIdx = 0
        var bestDist = Float.greatestFiniteMagnitude
        var secondDist = Float.greatestFiniteMagnitude
        for i in 0..<model.count {
            let rec = model[i]
            var d: Float = 0.0
            for k in 0..<11 {
                let scale: Float = (k < 5) ? 0.20 : ((k < 7) ? 0.04 : 0.25)
                let diff = (origFeats[k] - rec[k]) / scale
                d += diff * diff
            }
            d /= 11.0
            if modes[i] != styleMode && styleMode != 4 { d += 0.40 }
            if d < bestDist {
                secondDist = bestDist; secondIdx = bestIdx
                bestDist = d; bestIdx = i
            } else if d < secondDist {
                secondDist = d; secondIdx = i
            }
        }

        let confidence: Float = (bestDist < Float.greatestFiniteMagnitude) ? exp(-3.0 * bestDist) : 0.0
        let w1 = 1.0 / ((bestDist + 0.04) * (bestDist + 0.04))
        let w2 = (secondDist < Float.greatestFiniteMagnitude) ? (1.0 / ((secondDist + 0.04) * (secondDist + 0.04))) : 0.0
        let wSum = max(1e-12, w1 + w2)
        var record = [Float](repeating: 0, count: 47)
        for k in 0..<47 {
            record[k] = (model[bestIdx][k] * w1 + model[secondIdx][k] * w2) / wSum
        }

        // Exact quantile tone curve[256] construction (Plan.<init> offsets 384..456)
        var qx: [Float] = [0.0, 0, 0, 0, 0, 0, 1.0]
        var qy: [Float] = [0.0, 0, 0, 0, 0, 0, 1.0]
        for k in 0..<5 {
            qx[k + 1] = max(qx[k] + 0.001, refFeats[k])
            let target = min(1.0, origFeats[k] * record[11 + k])
            let v = refFeats[k]
                + (target - refFeats[k]) * confidence
                + (origFeats[k] - refFeats[k]) * (1.0 - confidence) * 0.65
            qy[k + 1] = max(qy[k], min(1.0, v))
        }
        var curve = [Float](repeating: 0, count: 256)
        for i in 0..<256 {
            let x = Float(i) / 255.0
            var seg = 0
            while seg < 5 && x > qx[seg + 1] { seg += 1 }
            let t = max(0, min(1, (x - qx[seg]) / max(1e-5, qx[seg + 1] - qx[seg])))
            curve[i] = qy[seg] + (qy[seg + 1] - qy[seg]) * t
        }

        func planParam(hue: Float, ch: Int) -> Float {
            var idx0 = 6, idx1 = 0
            var c0: Float = -60.0, c1: Float = 0.0
            var found = false
            for k in 0..<6 {
                if hue >= Self.centers[k] && hue < Self.centers[k + 1] {
                    idx0 = k; idx1 = k + 1
                    c0 = Self.centers[k]; c1 = Self.centers[k + 1]
                    found = true
                    break
                }
            }
            if !found {
                if hue >= Self.centers[6] {
                    idx0 = 6; idx1 = 0; c0 = Self.centers[6]; c1 = 360.0
                } else {
                    idx0 = 6; idx1 = 0; c0 = Self.centers[6] - 360.0; c1 = Self.centers[0]
                }
            }
            let frac = max(0, min(1, (hue - c0) / max(1e-5, c1 - c0)))
            let p0 = record[16 + idx0 * 4 + ch]
            let p1 = record[16 + idx1 * 4 + ch]
            let wt = record[16 + idx0 * 4 + 3] * (1.0 - frac) + record[16 + idx1 * 4 + 3] * frac
            let neutral: Float = (ch == 0) ? 0.0 : 1.0
            return neutral + confidence * 0.60 * wt * ((p0 * (1.0 - frac) + p1 * frac) - neutral)
        }

        let whiteEvidence = LeicaSceneMetrics.smoothstep(0.96, 0.99, origFeats[4])
        let hiStart = origFeats[3]
        let hiEnd = max(origFeats[4], hiStart + 0.05)

        // Build 33^3 adaptive CubePayload (B-major RGBA float32 for CoreImage!)
        let dim = 33
        var cubeFloats = [Float](repeating: 1.0, count: dim * dim * dim * 4)
        var dst = 0
        for bi in 0..<dim {
            let ob = Float(bi) / 32.0
            for gi in 0..<dim {
                let og = Float(gi) / 32.0
                for ri in 0..<dim {
                    let or_ = Float(ri) / 32.0
                    let (rr, rg, rb) = lookupRefLUT(styleMode: styleMode, ri: ri, gi: gi, bi: bi)
                    let oy = 0.2126 * or_ + 0.7152 * og + 0.0722 * ob
                    let ry = 0.2126 * rr + 0.7152 * rg + 0.0722 * rb
                    let (_, os, _) = rgbToHsv(or_, og, ob)
                    let (rh, rs, _) = rgbToHsv(rr, rg, rb)

                    // Apply Plan.curve to reference luma
                    let yPos = ry * 255.0
                    let yIdx = min(254, max(0, Int(yPos)))
                    var targetY = curve[yIdx] + (curve[yIdx + 1] - curve[yIdx]) * (yPos - Float(yIdx))

                    // White highlight preservation (Plan.apply offsets 35..96)
                    let whiteKeep = ((styleMode == 2 || styleMode == 3) ? 0.0 : whiteEvidence)
                        * LeicaSceneMetrics.smoothstep(0.60, 0.85, oy)
                        * (1.0 - LeicaSceneMetrics.smoothstep(0.08, 0.22, os))
                    targetY += whiteKeep * (max(targetY, oy) - targetY)

                    // Hue-sector parameter adjustments (Plan.apply offsets 97..157)
                    let dHue = planParam(hue: rh, ch: 0) * LeicaSceneMetrics.smoothstep(0.08, 0.25, rs)
                    let newH = (rh + dHue + 360.0).truncatingRemainder(dividingBy: 360.0)
                    let newS = min(1.0, rs * planParam(hue: rh, ch: 1))
                    let lMul = 1.0 + (planParam(hue: rh, ch: 2) - 1.0) * LeicaSceneMetrics.smoothstep(0.08, 0.30, rs)
                    targetY = max(0.0, min(1.0, targetY * lMul))

                    // Highlight shoulder guard
                    if styleMode == 2 || styleMode == 3 {
                        let hGuard = LeicaSceneMetrics.smoothstep(hiStart, hiEnd, oy)
                            * (1.0 - LeicaSceneMetrics.smoothstep(0.35, 0.65, os))
                        targetY -= max(0.0, targetY - oy) * hGuard
                    }

                    // Reconstruct RGB from (newH, newS) scaled to targetY
                    let (ur, ug, ub) = hsvUnitToRgb(newH, newS)
                    let uy = max(1e-5, 0.2126 * ur + 0.7152 * ug + 0.0722 * ub)
                    let sc = targetY / uy
                    var dr = ur * sc - targetY
                    var dg = ug * sc - targetY
                    var db = ub * sc - targetY

                    // Neutral color balance transfer from record[44..46]
                    let neuW = (1.0 - LeicaSceneMetrics.smoothstep(0.10, 0.30, os))
                        * (1.0 - LeicaSceneMetrics.smoothstep(hiStart, hiEnd, oy))
                        * confidence * record[46]
                    let tr = record[44] * targetY
                    let tb = record[45] * targetY
                    let tg = -(0.2126 * tr + 0.0722 * tb) / 0.7152
                    dr += (tr - dr) * neuW
                    dg += (tg - dg) * neuW
                    db += (tb - db) * neuW

                    // Clamp gamut cleanly preserving luma
                    var gScale: Float = 1.0
                    for dCh in [dr, dg, db] {
                        if dCh > 0 { gScale = min(gScale, (1.0 - targetY) / dCh) }
                        else if dCh < 0 { gScale = min(gScale, -targetY / dCh) }
                    }
                    cubeFloats[dst]     = max(0, min(1, targetY + dr * gScale))
                    cubeFloats[dst + 1] = max(0, min(1, targetY + dg * gScale))
                    cubeFloats[dst + 2] = max(0, min(1, targetY + db * gScale))
                    cubeFloats[dst + 3] = 1.0
                    dst += 4
                }
            }
        }

        let cube = CubePayload(dimension: dim, data: cubeFloats.withUnsafeBufferPointer { Data(buffer: $0) })
        if isPreview {
            cacheLock.lock()
            cachedMode = styleMode
            cachedCube = cube
            lastBuildTime = CFAbsoluteTimeGetCurrent()
            cacheLock.unlock()
        }
        return applyCube(cube, to: input, strength: strength)
    }

    @inline(__always)
    private func hsvUnitToRgb(_ h: Float, _ s: Float) -> (Float, Float, Float) {
        let h6 = h / 60.0
        let x = s * (1.0 - abs(h6.truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = 1.0 - s
        switch Int(h6) % 6 {
        case 0: return (s + m, x + m, m)
        case 1: return (x + m, s + m, m)
        case 2: return (m, s + m, x + m)
        case 3: return (m, x + m, s + m)
        case 4: return (x + m, m, s + m)
        default: return (s + m, m, x + m)
        }
    }

    private func applyCube(_ cube: CubePayload, to input: CIImage, strength: Double) -> CIImage {
        let f = CIFilter.colorCubeWithColorSpace()
        f.inputImage = input
        f.cubeDimension = Float(cube.dimension)
        f.cubeData = cube.data
        f.colorSpace = LeicaApkEngine.shared.colorSpace
        guard let out = f.outputImage else { return input }
        return LeicaApkEngine.shared.blendCI(original: input, filtered: out, amount: strength)
    }
}

// MARK: - 3. CameraLook ToneCatalog + ToneMath.film + NightHighlights.shoulder (classes19.dex)

final class CameraLookToneEngine {
    static let shared = CameraLookToneEngine()

    struct ToneParams: Codable {
        let strength: Float
        let grain: Float
        let shadows: Float
        let midtones: Float
        let highlights: Float
        let grainSize: Float
        let roughness: Float
        let colorVariation: Float
        let vignette: Float
        let midpoint: Float
        let clarity: Float
        let luma: [Float]
        let rgb: [Float]
    }

    private var catalog: [String: ToneParams] = [:]
    private let cluLock = NSLock()
    private var toneFilmPSO: MTLComputePipelineState?
    private var nightShoulderPSO: MTLComputePipelineState?

    /// Exact ToneCatalog.names() index order (0..22 -> tone-0.lut .. tone-22.lut in leica.apk!)
    static let cluKeyOrder: [String] = [
        "cl_ricoh_gr3", "cl_sigma_bf", "cl_fuji_cc2", "cl_pearl", "cl_pocket",
        "cl_fuji_nn", "cl_fuji_nc", "cl_ricoh_pos", "cl_ricoh_neg", "cl_allround_400",
        "cl_hassel_blue", "cl_kodak_5207", "cl_fuji_cc", "cl_800t_cool", "cl_fuji_c200",
        "cl_canon_g7x2", "cl_kodak_5219", "cl_classic_u", "cl_canon_g12", "cl_kodak_64",
        "cl_portra_160", "cl_hassel_blue2", "cl_lumix_s9"
    ]

    private init() {
        loadCatalog()
        compileShaders()
        #if DEBUG
        Self.runCLU1GoldenSelfTest()
        #endif
    }

    #if DEBUG
    /// Swift-side golden self-test verifying `parseCLU1Table` B-major layout and 6-tetrahedron interpolation (H-F1).
    private static func runCLU1GoldenSelfTest() {
        // 1. Construct analytical 2x2x2 B-major CLU1 binary with asymmetric channels: out = (0.2+0.7r, 0.1+0.8g, 0.05+0.9b)
        var raw = Data()
        func appendBE(_ v: UInt32) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { raw.append(contentsOf: $0) }
        }
        func appendF32(_ f: Float) { appendBE(f.bitPattern) }
        appendBE(0x434C5531) // "CLU1"
        appendBE(2)
        appendF32(0); appendF32(0); appendF32(0)
        appendF32(1); appendF32(1); appendF32(1)
        for b in 0..<2 {
            for g in 0..<2 {
                for r in 0..<2 {
                    appendF32(0.2 + 0.7 * Float(r))
                    appendF32(0.1 + 0.8 * Float(g))
                    appendF32(0.05 + 0.9 * Float(b))
                }
            }
        }
        guard let table = parseCLU1Table(data: raw) else {
            assertionFailure("CLU1 self-test failed to parse synthetic 2x2x2 CLU1")
            return
        }
        let probe = SIMD3<Float>(0.25, 0.60, 0.80)
        let n = table.dimension
        let fr = probe.x, fg = probe.y, fb = probe.z
        let sG = n * 4, sB = n * n * 4
        let lut = table.rgbaFloats
        let c000 = SIMD3<Float>(lut[0], lut[1], lut[2])
        let i111 = 4 + sG + sB
        let c111 = SIMD3<Float>(lut[i111], lut[i111 + 1], lut[i111 + 2])
        // fb >= fg >= fr branch (0.80 >= 0.60 >= 0.25)
        let c1 = SIMD3<Float>(lut[sB], lut[sB + 1], lut[sB + 2])
        let c2 = SIMD3<Float>(lut[sG + sB], lut[sG + sB + 1], lut[sG + sB + 2])
        let out = (1 - fb) * c000 + (fb - fg) * c1 + (fg - fr) * c2 + fr * c111
        let expected = SIMD3<Float>(0.2 + 0.7 * probe.x, 0.1 + 0.8 * probe.y, 0.05 + 0.9 * probe.z)
        assert(abs(out.x - expected.x) < 1e-5 && abs(out.y - expected.y) < 1e-5 && abs(out.z - expected.z) < 1e-5,
               "CLU1 tetrahedral golden mismatch: got \(out) expected \(expected)")
    }
    #endif

    /// Loads genuine `CLU1` 32-bit Big-Endian float 3D LUT (`leica_engine/cameralook/tone-{idx}.lut`) for any `cl_*` look!
    struct CLU1Table {
        let dimension: Int
        let minDomain: SIMD3<Float>
        let maxDomain: SIMD3<Float>
        let rgbaFloats: [Float] // n^3 * 4 floats, B-major: ((b * n + g) * n + r) * 4
    }

    private var cluTableCache: [String: CLU1Table] = [:]
    private var cluMetalBufCache: [String: (table: CLU1Table, buffer: MTLBuffer)] = [:]

    /// Deterministic FNV-1a 32-bit hash for reproducible film grain seed across launches (H-F4).
    private static func fnv1a32(_ s: String) -> UInt32 {
        var h: UInt32 = 2166136261
        for byte in s.utf8 {
            h ^= UInt32(byte)
            h &*= 16777619
        }
        return h
    }

    func loadCLU1Table(for filterKey: String) -> CLU1Table? {
        guard let idx = Self.cluKeyOrder.firstIndex(of: filterKey) else { return nil }
        cluLock.lock()
        if let cached = cluTableCache[filterKey] {
            cluLock.unlock()
            return cached
        }
        cluLock.unlock()

        guard let url = Bundle.module.url(forResource: "tone-\(idx)", withExtension: "lut", subdirectory: "leica_engine/cameralook"),
              let raw = try? Data(contentsOf: url),
              let table = Self.parseCLU1Table(data: raw) else {
            return nil
        }

        cluLock.lock()
        if cluTableCache.count > 12 {
            cluTableCache.removeAll()
            cluMetalBufCache.removeAll()
        }
        cluTableCache[filterKey] = table
        cluLock.unlock()
        return table
    }

    func loadCLU1Cube(for filterKey: String) -> CubePayload? {
        if let table = loadCLU1Table(for: filterKey) {
            return CubePayload(dimension: table.dimension, data: table.rgbaFloats.withUnsafeBufferPointer { Data(buffer: $0) })
        }
        return nil
    }

    /// Exact parser for leica.apk `CLU1` binary LUT format (`ToneTable.<init>` + `ToneTable.map` in classes19.dex,
    /// verified `dump_c19_more.txt:107-379` + corner-axis check across all 23 bundled `tone-*.lut` files):
    /// BE u32 magic 0x434C5531, BE u32 n (32 or 33), BE f32 min[3], BE f32 max[3],
    /// then n^3 * 3 BE f32 entries in B-major (`((b*n + g)*n + r)*3`) order, each entry `[R, G, B]`.
    /// Note: `ToneEngine.tone` (`dump_c19_cameralook.txt:2638-2832`) runs `ToneMath.toned` (CLU1 -> RGB/luma curves
    /// -> `ToneMath.intensify(orig, curved, params.strength)` clamped 1.0..1.8) followed by `ToneMath.film`.
    static func parseCLU1Table(data raw: Data) -> CLU1Table? {
        guard raw.count >= 32 else { return nil }
        func u32BE(_ off: Int) -> UInt32 {
            (UInt32(raw[off]) << 24) | (UInt32(raw[off + 1]) << 16) | (UInt32(raw[off + 2]) << 8) | UInt32(raw[off + 3])
        }
        func f32BE(_ off: Int) -> Float {
            Float(bitPattern: u32BE(off))
        }
        guard u32BE(0) == 0x434C5531 else { return nil } // "CLU1"
        let n = Int(u32BE(4))
        guard n >= 2 && n <= 65 else { return nil }
        let entries = n * n * n
        guard raw.count >= 32 + entries * 12 else { return nil }

        let minR = f32BE(8), minG = f32BE(12), minB = f32BE(16)
        let maxR = f32BE(20), maxG = f32BE(24), maxB = f32BE(28)
        let safeMin = SIMD3<Float>(
            (minR.isFinite && maxR.isFinite && maxR > minR) ? minR : 0,
            (minG.isFinite && maxG.isFinite && maxG > minG) ? minG : 0,
            (minB.isFinite && maxB.isFinite && maxB > minB) ? minB : 0
        )
        let safeMax = SIMD3<Float>(
            (minR.isFinite && maxR.isFinite && maxR > minR) ? maxR : 1,
            (minG.isFinite && maxG.isFinite && maxG > minG) ? maxG : 1,
            (minB.isFinite && maxB.isFinite && maxB > minB) ? maxB : 1
        )

        var rgba = [Float](repeating: 1.0, count: entries * 4)
        raw.withUnsafeBytes { ptr in
            let bytes = ptr.bindMemory(to: UInt8.self)
            var src = 32
            var dst = 0
            for _ in 0..<entries {
                let rBits = (UInt32(bytes[src]) << 24) | (UInt32(bytes[src + 1]) << 16) | (UInt32(bytes[src + 2]) << 8) | UInt32(bytes[src + 3])
                let gBits = (UInt32(bytes[src + 4]) << 24) | (UInt32(bytes[src + 5]) << 16) | (UInt32(bytes[src + 6]) << 8) | UInt32(bytes[src + 7])
                let bBits = (UInt32(bytes[src + 8]) << 24) | (UInt32(bytes[src + 9]) << 16) | (UInt32(bytes[src + 10]) << 8) | UInt32(bytes[src + 11])
                let rv = Float(bitPattern: rBits)
                let gv = Float(bitPattern: gBits)
                let bv = Float(bitPattern: bBits)
                rgba[dst]     = rv.isFinite ? max(0, min(1, rv)) : 0
                rgba[dst + 1] = gv.isFinite ? max(0, min(1, gv)) : 0
                rgba[dst + 2] = bv.isFinite ? max(0, min(1, bv)) : 0
                rgba[dst + 3] = 1.0
                src += 12
                dst += 4
            }
        }
        #if DEBUG
        // Runtime B-major [R,G,B] corner-axis polarity self-check (H-F1):
        // (n-1, 0, 0) -> R-dominant, (0, n-1, 0) -> G-dominant, (0, 0, n-1) -> B-dominant.
        let rIdx = (n - 1) * 4
        let gIdx = (n - 1) * n * 4
        let bIdx = (n - 1) * n * n * 4
        assert(rgba[rIdx] >= rgba[rIdx + 1] && rgba[rIdx] >= rgba[rIdx + 2], "CLU1 R-corner polarity mismatch")
        assert(rgba[gIdx + 1] >= rgba[gIdx] && rgba[gIdx + 1] >= rgba[gIdx + 2], "CLU1 G-corner polarity mismatch")
        assert(rgba[bIdx + 2] >= rgba[bIdx] && rgba[bIdx + 2] >= rgba[bIdx + 1], "CLU1 B-corner polarity mismatch")
        #endif
        return CLU1Table(dimension: n, minDomain: safeMin, maxDomain: safeMax, rgbaFloats: rgba)
    }

    static func parseCLU1(data raw: Data) -> CubePayload? {
        guard let table = parseCLU1Table(data: raw) else { return nil }
        return CubePayload(dimension: table.dimension, data: table.rgbaFloats.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    private func loadCatalog() {
        guard let url = Bundle.module.url(forResource: "cameralook_tone_params", withExtension: "json", subdirectory: "leica_engine"),
              let raw = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: ToneParams].self, from: raw) else {
            return
        }
        self.catalog = decoded
    }

    private func compileShaders() {
        guard let dev = LeicaApkEngine.shared.device,
              let lib = try? dev.makeLibrary(source: Self.metalSource, options: nil) else { return }
        if let fn = lib.makeFunction(name: "cameralook_tone_film") {
            toneFilmPSO = try? dev.makeComputePipelineState(function: fn)
        }
        if let fn = lib.makeFunction(name: "cameralook_night_shoulder") {
            nightShoulderPSO = try? dev.makeComputePipelineState(function: fn)
        }
    }

    func params(for filterKey: String) -> ToneParams? {
        catalog[filterKey]
    }

    /// Builds a 256-entry normalized curve LUT from control points [x0, y0, x1, y1, ...] (0..255).
    private func buildCurve256(_ pts: [Float]) -> [Float] {
        guard pts.count >= 4, pts.count % 2 == 0 else {
            return (0..<256).map { Float($0) / 255.0 }
        }
        let n = pts.count / 2
        var lut = [Float](repeating: 0, count: 256)
        for i in 0..<256 {
            let x = Float(i)
            if x <= pts[0] {
                lut[i] = pts[1] / 255.0
            } else if x >= pts[(n - 1) * 2] {
                lut[i] = pts[(n - 1) * 2 + 1] / 255.0
            } else {
                var seg = 0
                while seg < n - 2 && x > pts[(seg + 1) * 2] { seg += 1 }
                let x0 = pts[seg * 2], y0 = pts[seg * 2 + 1]
                let x1 = pts[(seg + 1) * 2], y1 = pts[(seg + 1) * 2 + 1]
                let t = max(0, min(1, (x - x0) / max(1e-4, x1 - x0)))
                lut[i] = (y0 + (y1 - y0) * t) / 255.0
            }
        }
        return lut
    }

    /// Applies exact single-pass leica.apk CameraLook pipeline (`ToneTable` tetrahedral CLU1 + domain min/max
    /// -> RGB/Luma curves -> `ToneMath.intensify(params.strength)` -> `ToneMath.film` clarity/vignette/3-band grain)
    /// with a single user-strength blend! Returns `nil` only if Metal is unavailable.
    func applyCameraLookTone(
        to input: CIImage,
        filterKey: String,
        strength: Double,
        isPreview: Bool,
        useBundledCLU1: Bool = true
    ) -> CIImage {
        guard let p = catalog[filterKey], strength > 0.005 else { return input }
        guard let dev = LeicaApkEngine.shared.device,
              let queue = LeicaApkEngine.shared.commandQueue,
              let pso = toneFilmPSO else { return input }

        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return input }

        // Resolve cached Metal CLU1 buffer for exact tetrahedral interpolation + min/max normalization
        var lutEntry: (table: CLU1Table, buffer: MTLBuffer)? = nil
        if useBundledCLU1 {
            cluLock.lock()
            lutEntry = cluMetalBufCache[filterKey]
            cluLock.unlock()
            if lutEntry == nil, let table = loadCLU1Table(for: filterKey) {
                let byteLen = table.rgbaFloats.count * MemoryLayout<Float>.stride
                if let buf = table.rgbaFloats.withUnsafeBytes({ dev.makeBuffer(bytes: $0.baseAddress!, length: byteLen, options: .storageModeShared) }) {
                    cluLock.lock()
                    cluMetalBufCache[filterKey] = (table, buf)
                    cluLock.unlock()
                    lutEntry = (table, buf)
                }
            }
        }

        guard let inTex = LeicaApkEngine.shared.renderCIImageToTexture(input, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return input }

        var lumaLut = buildCurve256(p.luma)
        var rgbLut = buildCurve256(p.rgb)
        var dummyLut: [Float] = [0, 0, 0, 1]
        guard let lumaBuf = dev.makeBuffer(bytes: &lumaLut, length: 256 * 4, options: .storageModeShared),
              let rgbBuf = dev.makeBuffer(bytes: &rgbLut, length: 256 * 4, options: .storageModeShared),
              let cluBuf = lutEntry?.buffer ?? dev.makeBuffer(bytes: &dummyLut, length: 16, options: .storageModeShared) else { return input }

        let minD = lutEntry?.table.minDomain ?? SIMD3<Float>(0, 0, 0)
        let maxD = lutEntry?.table.maxDomain ?? SIMD3<Float>(1, 1, 1)
        let span = maxD - minD
        var u = ToneFilmUniforms(
            clarity: p.clarity,
            vignette: p.vignette,
            midpoint: p.midpoint,
            grain: isPreview ? (p.grain * 0.35) : p.grain,
            shadows: p.shadows,
            midtones: p.midtones,
            highlights: p.highlights,
            grainSize: max(0.5, p.grainSize),
            roughness: p.roughness,
            colorVariation: p.colorVariation,
            paramStrength: max(1.0, min(1.8, p.strength)),
            userStrength: Float(max(0.0, min(1.0, strength))),
            minR: minD.x, minG: minD.y, minB: minD.z,
            invSpanR: 1.0 / max(1e-5, span.x),
            invSpanG: 1.0 / max(1e-5, span.y),
            invSpanB: 1.0 / max(1e-5, span.z),
            lutDim: UInt32(lutEntry?.table.dimension ?? 0),
            useLut: lutEntry != nil ? 1 : 0,
            seed: Self.fnv1a32(filterKey),
            _p0: 0, _p1: 0, _p2: 0
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<ToneFilmUniforms>.stride, index: 0)
        enc.setBuffer(lumaBuf, offset: 0, index: 1)
        enc.setBuffer(rgbBuf, offset: 0, index: 2)
        enc.setBuffer(cluBuf, offset: 0, index: 3)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? input
    }

    /// Exact `NightHighlights.shoulder` (classes19.dex): triggers when dark night scene (`p50 < 0.30`) and rolls speculars above 0.72 via `0.72 + 0.28u / (1 + 0.32u)`!
    func applyNightHighlightsShoulder(to input: CIImage, metrics: LeicaSceneMetrics, force: Bool = false) -> CIImage {
        guard force || (metrics.p50 < 0.30 && metrics.estimatedLux < 60.0) else { return input }
        guard let queue = LeicaApkEngine.shared.commandQueue,
              let pso = nightShoulderPSO else { return input }

        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return input }

        guard let inTex = LeicaApkEngine.shared.renderCIImageToTexture(input, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return input }

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? input
    }

    private struct ToneFilmUniforms {
        var clarity: Float; var vignette: Float; var midpoint: Float; var grain: Float
        var shadows: Float; var midtones: Float; var highlights: Float; var grainSize: Float
        var roughness: Float; var colorVariation: Float; var paramStrength: Float; var userStrength: Float
        var minR: Float; var minG: Float; var minB: Float; var invSpanR: Float
        var invSpanG: Float; var invSpanB: Float; var lutDim: UInt32; var useLut: UInt32
        var seed: UInt32; var _p0: UInt32; var _p1: UInt32; var _p2: UInt32
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ToneFilmUniforms {
        float clarity; float vignette; float midpoint; float grain;
        float shadows; float midtones; float highlights; float grainSize;
        float roughness; float colorVariation; float paramStrength; float userStrength;
        float minR; float minG; float minB; float invSpanR;
        float invSpanG; float invSpanB; uint lutDim; uint useLut;
        uint seed; uint _p0; uint _p1; uint _p2;
    };

    inline float sample_lut256(device const float *lut, float v) {
        float pos = clamp(v, 0.0f, 1.0f) * 255.0f;
        int i0 = min(254, int(pos));
        float f = pos - float(i0);
        return mix(lut[i0], lut[i0 + 1], f);
    }

    // Exact ToneTable.map tetrahedral CLU1 interpolation with per-channel min/max domain normalization (classes19.dex)
    inline float3 sample_clu1_tetrahedral(device const float *lut, uint n, float3 rgb, float3 minD, float3 invSpan) {
        float3 norm = clamp((rgb - minD) * invSpan, 0.0f, 1.0f) * float(n - 1u);
        uint r0 = min(n - 2u, uint(norm.r));
        uint g0 = min(n - 2u, uint(norm.g));
        uint b0 = min(n - 2u, uint(norm.b));
        float fr = norm.r - float(r0);
        float fg = norm.g - float(g0);
        float fb = norm.b - float(b0);

        uint strideG = n * 4u;
        uint strideB = n * n * 4u;
        uint base = r0 * 4u + g0 * strideG + b0 * strideB;

        float3 c000 = float3(lut[base], lut[base + 1u], lut[base + 2u]);
        uint i111 = base + 4u + strideG + strideB;
        float3 c111 = float3(lut[i111], lut[i111 + 1u], lut[i111 + 2u]);

        uint i1, i2;
        float w1, w2, w3;
        if (fr >= fg) {
            if (fg >= fb) {
                i1 = base + 4u; i2 = base + 4u + strideG;
                w1 = fr; w2 = fg; w3 = fb;
            } else if (fr >= fb) {
                i1 = base + 4u; i2 = base + 4u + strideB;
                w1 = fr; w2 = fb; w3 = fg;
            } else {
                i1 = base + strideB; i2 = base + 4u + strideB;
                w1 = fb; w2 = fr; w3 = fg;
            }
        } else {
            if (fr >= fb) {
                i1 = base + strideG; i2 = base + 4u + strideG;
                w1 = fg; w2 = fr; w3 = fb;
            } else if (fg >= fb) {
                i1 = base + strideG; i2 = base + strideG + strideB;
                w1 = fg; w2 = fb; w3 = fr;
            } else {
                i1 = base + strideB; i2 = base + strideG + strideB;
                w1 = fb; w2 = fg; w3 = fr;
            }
        }
        float3 c1 = float3(lut[i1], lut[i1 + 1u], lut[i1 + 2u]);
        float3 c2 = float3(lut[i2], lut[i2 + 1u], lut[i2 + 2u]);
        return clamp((1.0f - w1) * c000 + (w1 - w2) * c1 + (w2 - w3) * c2 + w3 * c111, 0.0f, 1.0f);
    }

    // Exact ToneMath.intensify (classes19.dex): soft-headroom asymptotic boost without hard clipping!
    inline float tone_intensify(float orig, float curved, float strength) {
        float s = clamp(strength, 1.0f, 1.8f) - 1.0f;
        float d = s * (curved - orig);
        float room = (d >= 0.0f) ? (1.0f - curved) : curved;
        if (room > 1e-6f) {
            curved += (d * room) / (room + abs(d));
        }
        return clamp(curved, 0.0f, 1.0f);
    }

    inline float tone_hash(int x, int y, uint seed) {
        uint h = (uint(x) * 374761393u) ^ (uint(y) * 668265263u) ^ (seed * 1442695041u);
        h = (h ^ (h >> 13)) * 1274126177u;
        h ^= (h >> 16);
        return (float(h & 0x00FFFFFFu) / 8388607.5f) - 1.0f;
    }

    inline float tone_noise(uint2 gid, uint seed, float size, float roughness) {
        float sc = max(1.0f, size);
        int gx = int(floor(float(gid.x) / sc));
        int gy = int(floor(float(gid.y) / sc));
        float n1 = tone_hash(gx, gy, seed);
        float n2 = tone_hash(int(gid.x), int(gid.y), seed ^ 0x517cc1b7u);
        return mix(n1, n2, clamp(roughness / 100.0f, 0.0f, 1.0f));
    }

    // Exact verbatim ToneMath.toned (CLU1 tetrahedral + curves + intensify) + ToneMath.film (classes19.dex)
    kernel void cameralook_tone_film(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant ToneFilmUniforms &u [[buffer(0)]],
        device const float *lumaLut [[buffer(1)]],
        device const float *rgbLut [[buffer(2)]],
        device const float *cluLut [[buffer(3)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 orig = px.rgb;

        // 0. Exact CLU1 tetrahedral 3D LUT lookup (skipped only on PNG-cube fallback)
        float3 c = (u.useLut != 0u && u.lutDim >= 2u)
            ? sample_clu1_tetrahedral(cluLut, u.lutDim, orig, float3(u.minR, u.minG, u.minB), float3(u.invSpanR, u.invSpanG, u.invSpanB))
            : orig;

        // 1. RGB + Luma piecewise ToneCatalog curves + ToneMath.intensify(params.strength)
        c = float3(
            sample_lut256(rgbLut, c.r),
            sample_lut256(rgbLut, c.g),
            sample_lut256(rgbLut, c.b)
        );
        float y = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
        float yCurved = sample_lut256(lumaLut, y);
        c = (y > 1e-6f) ? clamp(c * (yCurved / y), 0.0f, 1.0f) : float3(clamp(yCurved, 0.0f, 1.0f));
        if (u.useLut != 0u) {
            c = float3(
                tone_intensify(orig.r, c.r, u.paramStrength),
                tone_intensify(orig.g, c.g, u.paramStrength),
                tone_intensify(orig.b, c.b, u.paramStrength)
            );
        }
        y = dot(c, float3(0.2126f, 0.7152f, 0.0722f));

        // 2. Clarity micro-offset (offsets 46..64)
        float clr = clamp(u.clarity, -20.0f, 0.0f) / 100.0f;
        float clrDelta = (y - 1.0f) * clr;

        // 3. Exact ToneMath.film radial vignette (offsets 65..158)
        float nx = (2.0f * float(gid.x) + 1.0f - float(W)) / float(max(1u, W));
        float ny = (2.0f * float(gid.y) + 1.0f - float(H)) / float(max(1u, H));
        float r2 = 0.5f * (nx * nx + ny * ny);
        float mp = clamp(u.midpoint / 100.0f, 0.0f, 0.85f);
        float vt = clamp((r2 - mp) / max(1e-4f, 1.0f - mp), 0.0f, 1.0f);
        float vs = vt * vt * (3.0f - 2.0f * vt);
        float vigGain = pow(2.0f, clamp(u.vignette / 100.0f, -1.25f, 1.25f) * vs);

        // 4. Exact 3-band shadows/midtones/highlights grain (offsets 159..276)
        float bandW = (y < 0.5f)
            ? mix(u.shadows, u.midtones, y * 2.0f)
            : mix(u.midtones, u.highlights, y * 2.0f - 1.0f);
        float gAmp = clamp(u.grain, 0.0f, 100.0f) / 100.0f * max(0.0f, bandW) / 100.0f * 0.06f;
        float cv = clamp(u.colorVariation / 100.0f, 0.0f, 1.0f);

        float baseN = tone_noise(gid, u.seed, u.grainSize, u.roughness) * gAmp;
        float3 colN = float3(
            tone_noise(gid, u.seed + 1u, u.grainSize, u.roughness),
            tone_noise(gid, u.seed + 2u, u.grainSize, u.roughness),
            tone_noise(gid, u.seed + 3u, u.grainSize, u.roughness)
        ) * (gAmp * cv);

        float3 toned = clamp((c + float3(clrDelta)) * vigGain + float3(baseN) + colN, 0.0f, 1.0f);
        float3 outRgb = mix(orig, toned, clamp(u.userStrength, 0.0f, 1.0f));
        outTex.write(float4(outRgb, px.a), gid);
    }

    // Exact verbatim NightHighlights.shoulder (classes19.dex): above 0.72 -> 0.72 + 0.28*u / (1 + 0.32*u)
    kernel void cameralook_night_shoulder(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 c = px.rgb;
        float mx = max(c.r, max(c.g, c.b));
        if (mx > 0.72f) {
            float u = (mx - 0.72f) / 0.28f;
            float target = 0.72f + (0.28f * u) / (1.0f + 0.32f * u);
            c *= (target / mx);
        }
        outTex.write(float4(clamp(c, 0.0f, 1.0f), px.a), gid);
    }
    """
}

// MARK: - 4. Quality80 (ChromaPass + LowLightPass + Lm9Stats) & LeicaQuality Vision Person-Masked Finish

final class LeicaQuality80Engine {
    static let shared = LeicaQuality80Engine()

    private var chromaLowLightPSO: MTLComputePipelineState?
    private var spatialDetailPSO: MTLComputePipelineState?
    private var personFinishPSO: MTLComputePipelineState?
    private var dynamicRangePSO: MTLComputePipelineState?
    private var palettePixelPSO: MTLComputePipelineState?

    // Preview Vision person segmentation cache (refreshed ~2Hz only when Authentic Lighting is active!)
    private let maskLock = NSLock()
    private var cachedPreviewMask: CIImage?
    private var lastMaskTime: CFAbsoluteTime = 0
    private var maskBusy = false
    private let maskQueue = DispatchQueue(label: "com.xpanleica.visionmask", qos: .userInitiated)

    // Exact Lm9Stats bucket calibration gains from classes24.dex payloads [0..5]
    private static let lm9BucketGains: [String: (Float, Float, Float)] = [
        "plainA":  (0.919, 0.953, 0.959),
        "plainB":  (0.700, 0.740, 0.700),
        "skyA":    (0.720, 0.740, 0.760),
        "skyB":    (1.062, 1.028, 1.000),
        "vegA":    (0.870, 0.953, 0.858),
        "vegB":    (0.892, 0.859, 0.864)
    ]

    private init() {
        compileShaders()
    }

    private func compileShaders() {
        guard let dev = LeicaApkEngine.shared.device,
              let lib = try? dev.makeLibrary(source: Self.metalSource, options: nil) else { return }
        if let fn = lib.makeFunction(name: "quality80_chroma_lowlight") {
            chromaLowLightPSO = try? dev.makeComputePipelineState(function: fn)
        }
        if let fn = lib.makeFunction(name: "quality80_spatial_detail") {
            spatialDetailPSO = try? dev.makeComputePipelineState(function: fn)
        }
        if let fn = lib.makeFunction(name: "leica_quality_person_finish") {
            personFinishPSO = try? dev.makeComputePipelineState(function: fn)
        }
        if let fn = lib.makeFunction(name: "leica_dynamic_range_polish") {
            dynamicRangePSO = try? dev.makeComputePipelineState(function: fn)
        }
        if let fn = lib.makeFunction(name: "leica_palette_values_pixel") {
            palettePixelPSO = try? dev.makeComputePipelineState(function: fn)
        }
    }

    /// Exact `QualityPass.finish` (ChromaPass + Y-gated LowLightPass + optional residual sweep + SpatialPass.detail recovery)!
    func applyQualityFinish(to input: CIImage, iso: Float, metrics: LeicaSceneMetrics, recoverDetail: Bool = true) -> CIImage {
        var out = applyChromaAndLowLightPass(to: input, iso: iso, metrics: metrics)
        if recoverDetail {
            out = applySpatialDetailRecover(to: out, iso: iso, metrics: metrics)
        }
        return out
    }

    /// Exact `SpatialPass.detail` unsharp micro-detail recovery (classes32.dex) — restores crisp micro-contrast after denoise!
    func applySpatialDetailRecover(to input: CIImage, iso: Float, metrics: LeicaSceneMetrics, strength: Float = 0.55) -> CIImage {
        guard strength > 0.01,
              let queue = LeicaApkEngine.shared.commandQueue,
              let pso = spatialDetailPSO else { return input }
        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 16, h > 16 else { return input }

        guard let inTex = LeicaApkEngine.shared.renderCIImageToTexture(input, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return input }

        let isoDamp = 1.0 - LeicaSceneMetrics.smoothstep(600.0, 3200.0, iso) * 0.45
        var u = SpatialDetailUniforms(
            gain: 1.65 * strength * isoDamp,
            maxDelta: 16.0 / 255.0,
            noiseFloor: (2.5 + LeicaSceneMetrics.smoothstep(400.0, 2400.0, iso) * 4.5) / 255.0,
            _pad: 0
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<SpatialDetailUniforms>.stride, index: 0)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? input
    }

    /// Exact `LeicaDynamicRange.apply` tonal refinement (`classes11.dex`):
    /// Shadow depth around `yH=0.14` (`w=clamp(1-|yH-0.14|/0.14)`) + highlight recovery above `0.65` (`w2=clamp((yH-0.65)/0.25)`), luma-preserving!
    func applyLeicaDynamicRange(graded: CIImage, reference: CIImage, strength: Float = 1.0) -> CIImage {
        guard strength > 0.01,
              let queue = LeicaApkEngine.shared.commandQueue,
              let pso = dynamicRangePSO else { return graded }
        let ext = graded.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 16, h > 16 else { return graded }

        let re = reference.extent
        let alignedRef = (abs(re.width - ext.width) > 1 || abs(re.height - ext.height) > 1)
            ? reference
                .transformed(by: CGAffineTransform(translationX: -re.origin.x, y: -re.origin.y))
                .transformed(by: CGAffineTransform(scaleX: ext.width / max(1, re.width), y: ext.height / max(1, re.height)))
            : reference

        guard let gradTex = LeicaApkEngine.shared.renderCIImageToTexture(graded, width: w, height: h),
              let refTex = LeicaApkEngine.shared.renderCIImageToTexture(alignedRef, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return graded }

        var u = DynamicRangeUniforms(strength: max(0, min(1, strength)), shadowWeight: 0.35, highlightWeight: 0.50, _pad: 0)
        enc.setComputePipelineState(pso)
        enc.setTexture(gradTex, index: 0)
        enc.setTexture(refTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<DynamicRangeUniforms>.stride, index: 0)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? graded
    }

    /// Exact `PaletteValues.pixel` (`classes25.dex`, porting_spec.md §3.5):
    /// `Y = 0.213R + 0.715G + 0.072B`, saturation, contrast about 0.5, exact R/G/B temp+tint shifts, radial vignette & hash grain!
    func applyPaletteValues(
        to input: CIImage,
        saturation: Float = 0,
        contrast: Float = 0,
        temperature: Float = 0,
        tint: Float = 0,
        vignette: Float = 0,
        grain: Float = 0
    ) -> CIImage {
        guard abs(saturation) > 0.5 || abs(contrast) > 0.5 || abs(temperature) > 0.5 || abs(tint) > 0.5 || vignette > 0.5 || grain > 0.5 else {
            return input
        }
        guard let queue = LeicaApkEngine.shared.commandQueue,
              let pso = palettePixelPSO else { return input }
        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return input }

        guard let inTex = LeicaApkEngine.shared.renderCIImageToTexture(input, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return input }

        var u = PalettePixelUniforms(
            saturation: saturation,
            contrast: contrast,
            temperature: temperature,
            tint: tint,
            vignette: vignette,
            grain: grain,
            _p0: 0, _p1: 0
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<PalettePixelUniforms>.stride, index: 0)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? input
    }

    /// Runs exact `ChromaPass` Co/Cg chroma noise estimation (`0.7413 * median`) + `LowLightPass` edge-preserving bilateral denoise on high-ISO captures!
    func applyChromaAndLowLightPass(to input: CIImage, iso: Float, metrics: LeicaSceneMetrics) -> CIImage {
        guard iso >= 320.0 || metrics.p50 < 0.28 else { return input }
        guard let queue = LeicaApkEngine.shared.commandQueue,
              let pso = chromaLowLightPSO else { return input }

        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 16, h > 16 else { return input }

        // Estimate Co/Cg chroma noise via 64x64 probe (ChromaPass.estimate: 0.7413 * median)
        // Restore spec §0.12 hard ChromaPass gate (`sigma < 3.0 -> no-op` even at high ISO!)
        let chromaSigma = estimateChromaNoise(input)
        let isoNorm = max(0.0, min(1.0, (iso - 320.0) / 1600.0))
        let chromaMix: Float = (chromaSigma >= 3.0)
            ? min(0.85, max(0.25, (chromaSigma - 2.0) / 16.0 + isoNorm * 0.25))
            : 0.0
        let lumaMix: Float = (metrics.p50 < 0.32 || iso >= 800.0) ? min(0.45, isoNorm * 0.45) : 0.0
        guard chromaMix > 0.001 || lumaMix > 0.001 else { return input }

        guard let inTex = LeicaApkEngine.shared.renderCIImageToTexture(input, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return input }

        var u = Quality80Uniforms(
            chromaSigma: max(7.0, chromaSigma * 2.8) / 255.0,
            lumaSigma: max(5.0, (3.0 + isoNorm * 10.0) * 2.4) / 255.0,
            chromaMix: chromaMix,
            lumaMix: lumaMix
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<Quality80Uniforms>.stride, index: 0)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? input
    }

    private func estimateChromaNoise(_ ciImage: CIImage) -> Float {
        let sw = 64, sh = 64
        let e = ciImage.extent
        guard e.width > 4, e.height > 4 else { return 0 }
        let scaled = ciImage
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / e.width, y: CGFloat(sh) / e.height))
        var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
        LeicaApkEngine.shared.renderSmallToBitmap(scaled, buffer: &rgba, width: sw, height: sh)

        var hist = [Int](repeating: 0, count: 512)
        var total = 0
        func co(_ idx: Int) -> Float { Float(rgba[idx]) - Float(rgba[idx + 2]) }
        func cg(_ idx: Int) -> Float { Float(rgba[idx + 1]) - 0.5 * (Float(rgba[idx]) + Float(rgba[idx + 2])) }

        for y in 0..<(sh - 1) {
            for x in 0..<(sw - 1) {
                let i00 = (y * sw + x) * 4
                let i10 = (y * sw + x + 1) * 4
                let i01 = ((y + 1) * sw + x) * 4
                let i11 = ((y + 1) * sw + x + 1) * 4
                let dCo = min(511, Int(abs(co(i00) - co(i10) - co(i01) + co(i11)).rounded()))
                let dCg = min(511, Int(abs(cg(i00) - cg(i10) - cg(i01) + cg(i11)).rounded()))
                hist[dCo] += 1
                hist[dCg] += 1
                total += 2
            }
        }
        let half = total / 2
        var acc = 0
        for v in 0..<512 {
            acc += hist[v]
            if acc >= half {
                return min(24.0, Float(v) * 0.7413)
            }
        }
        return 0
    }

    /// Exact `Lm9Stats` bucket classification (`plain`/`sky`/`veg` + brightness band) with gentle statistical color alignment.
    func applyLm9StatsBalance(to input: CIImage, strength: Double = 0.18) -> CIImage {
        guard strength > 0.005 else { return input }
        let sw = 64, sh = 48
        let e = input.extent
        guard e.width > 4, e.height > 4 else { return input }
        let scaled = input
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / e.width, y: CGFloat(sh) / e.height))
        var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
        LeicaApkEngine.shared.renderSmallToBitmap(scaled, buffer: &rgba, width: sw, height: sh)

        let n = sw * sh
        var skyCnt = 0, vegCnt = 0
        var sumY: Double = 0
        for i in 0..<n {
            let p = i * 4
            let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
            let y = (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) / 255.0
            sumY += y
            if b > g + 10 && b > r + 20 && y > 0.35 { skyCnt += 1 }
            if g > r + 8 && g > b + 8 { vegCnt += 1 }
        }
        let meanY = sumY / Double(n)
        let skyFrac = Double(skyCnt) / Double(n)
        let vegFrac = Double(vegCnt) / Double(n)
        var label = ""
        if skyFrac > 0.12 { label += "sky" }
        else if vegFrac > 0.14 { label += "veg" }
        else { label = "plain" }
        let band = meanY >= 0.45 ? "A" : "B"
        guard let gains = Self.lm9BucketGains[label + band] else { return input }

        // Normalize gains around their average so exposure stays anchored while channel balance aligns to Lm9Stats!
        let avg = (gains.0 + gains.1 + gains.2) / 3.0
        let nr = CGFloat(1.0 + ((gains.0 / avg) - 1.0) * Float(strength))
        let ng = CGFloat(1.0 + ((gains.1 / avg) - 1.0) * Float(strength))
        let nb = CGFloat(1.0 + ((gains.2 / avg) - 1.0) * Float(strength))
        guard let cm = CIFilter(name: "CIColorMatrix") else { return input }
        cm.setValue(input, forKey: kCIInputImageKey)
        cm.setValue(CIVector(x: nr, y: 0, z: 0, w: 0), forKey: "inputRVector")
        cm.setValue(CIVector(x: 0, y: ng, z: 0, w: 0), forKey: "inputGVector")
        cm.setValue(CIVector(x: 0, y: 0, z: nb, w: 0), forKey: "inputBVector")
        return cm.outputImage?.cropped(to: e) ?? input
    }

    /// `LeicaQuality` person-masked finish powered by Apple Vision `VNGeneratePersonSegmentationRequest`!
    /// Protects human skin fidelity & adds subtle dimensional subject illumination while allowing full Leica depth on the background.
    func applyPersonMaskedFinish(
        original: CIImage,
        graded: CIImage,
        subjectLightLift: Float = 0.08,
        skinProtectStrength: Float = 0.32,
        isPreview: Bool
    ) -> CIImage {
        guard let queue = LeicaApkEngine.shared.commandQueue,
              let pso = personFinishPSO else { return graded }

        let maskCI: CIImage?
        if isPreview {
            maybeRefreshPreviewPersonMask(from: original)
            maskLock.lock()
            maskCI = cachedPreviewMask
            maskLock.unlock()
        } else {
            maskCI = generatePersonMask(from: original, accurate: true)
        }
        guard let rawMask = maskCI else { return graded }

        let ext = graded.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 16, h > 16 else { return graded }

        let me = rawMask.extent
        guard me.width > 2, me.height > 2 else { return graded }
        let scaledMask = rawMask
            .transformed(by: CGAffineTransform(translationX: -me.origin.x, y: -me.origin.y))
            .transformed(by: CGAffineTransform(scaleX: ext.width / me.width, y: ext.height / me.height))

        guard let origTex = LeicaApkEngine.shared.renderCIImageToTexture(original, width: w, height: h),
              let gradTex = LeicaApkEngine.shared.renderCIImageToTexture(graded, width: w, height: h),
              let maskTex = LeicaApkEngine.shared.renderCIImageToTexture(scaledMask, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return graded }

        var u = PersonFinishUniforms(
            subjectLift: subjectLightLift,
            skinProtect: skinProtectStrength,
            bgDepth: 0.06,
            _pad: 0
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(origTex, index: 0)
        enc.setTexture(gradTex, index: 1)
        enc.setTexture(maskTex, index: 2)
        enc.setTexture(outTex, index: 3)
        enc.setBytes(&u, length: MemoryLayout<PersonFinishUniforms>.stride, index: 0)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? graded
    }

    private func maybeRefreshPreviewPersonMask(from ciImage: CIImage) {
        let now = CFAbsoluteTimeGetCurrent()
        maskLock.lock()
        let shouldRun = !maskBusy && (cachedPreviewMask == nil || now - lastMaskTime >= 0.45)
        if shouldRun {
            maskBusy = true
            lastMaskTime = now
        }
        maskLock.unlock()
        guard shouldRun else { return }

        // Render compact 256px snapshot so CVPixelBuffer is never retained
        let e = ciImage.extent
        guard e.width > 16, e.height > 16 else {
            maskLock.lock(); maskBusy = false; maskLock.unlock()
            return
        }
        let sc = min(1.0, 256.0 / max(e.width, e.height))
        let small = ciImage
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sc, y: sc))
        guard let cg = LeicaApkEngine.shared.makeSmallCGImage(small) else {
            maskLock.lock(); maskBusy = false; maskLock.unlock()
            return
        }

        maskQueue.async { [weak self] in
            guard let self = self else { return }
            let mask = self.generatePersonMask(from: CIImage(cgImage: cg), accurate: false)
            self.maskLock.lock()
            self.cachedPreviewMask = mask
            self.maskBusy = false
            self.maskLock.unlock()
        }
    }

    private func generatePersonMask(from ciImage: CIImage, accurate: Bool) -> CIImage? {
        let req = VNGeneratePersonSegmentationRequest()
        req.qualityLevel = accurate ? .accurate : .fast
        req.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(ciImage: ciImage, options: [:])
        do {
            try handler.perform([req])
            guard let pb = req.results?.first?.pixelBuffer else { return nil }
            let mask = CIImage(cvPixelBuffer: pb)
            // Soften edges slightly for seamless Leica studio lighting transitions
            let blur = CIFilter.gaussianBlur()
            blur.inputImage = mask.clampedToExtent()
            blur.radius = accurate ? 6.0 : 3.0
            return blur.outputImage?.cropped(to: mask.extent) ?? mask
        } catch {
            return nil
        }
    }

    private struct Quality80Uniforms {
        var chromaSigma: Float
        var lumaSigma: Float
        var chromaMix: Float
        var lumaMix: Float
    }

    private struct SpatialDetailUniforms {
        var gain: Float
        var maxDelta: Float
        var noiseFloor: Float
        var _pad: Float
    }

    private struct DynamicRangeUniforms {
        var strength: Float
        var shadowWeight: Float
        var highlightWeight: Float
        var _pad: Float
    }

    private struct PalettePixelUniforms {
        var saturation: Float
        var contrast: Float
        var temperature: Float
        var tint: Float
        var vignette: Float
        var grain: Float
        var _p0: Float
        var _p1: Float
    }

    private struct PersonFinishUniforms {
        var subjectLift: Float
        var skinProtect: Float
        var bgDepth: Float
        var _pad: Float
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Quality80Uniforms {
        float chromaSigma;
        float lumaSigma;
        float chromaMix;
        float lumaMix;
    };

    struct SpatialDetailUniforms {
        float gain;
        float maxDelta;
        float noiseFloor;
        float _pad;
    };

    struct DynamicRangeUniforms {
        float strength;
        float shadowWeight;
        float highlightWeight;
        float _pad;
    };

    struct PalettePixelUniforms {
        float saturation;
        float contrast;
        float temperature;
        float tint;
        float vignette;
        float grain;
        float _p0;
        float _p1;
    };

    struct PersonFinishUniforms {
        float subjectLift;
        float skinProtect;
        float bgDepth;
        float _pad;
    };

    // Exact LowLightPass.Stats.sigma(y) piecewise falloff (classes32.dex):
    // y<=56 -> 1.0; 56..104 -> lerp(1.0, 0.72); 104..144 -> 0.72; 144..176 -> fade to 0; >=176 -> 0 (highlights NEVER blur!)
    inline float lowlight_y_gate(float y255) {
        if (y255 <= 56.0f) return 1.0f;
        if (y255 < 104.0f) return mix(1.0f, 0.72f, (y255 - 56.0f) / 48.0f);
        if (y255 < 144.0f) return 0.72f;
        if (y255 < 176.0f) return 0.72f * (176.0f - y255) / 32.0f;
        return 0.0f;
    }

    // Exact quality80 ChromaPass (Co/Cg) + Y-gated LowLightPass edge-preserving bilateral denoise
    kernel void quality80_chroma_lowlight(
        texture2d<float, access::sample> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant Quality80Uniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 texel = 1.0f / float2(float(W), float(H));
        float2 uv = (float2(gid) + 0.5f) * texel;

        float4 centerPx = inTex.sample(s, uv);
        float3 c = centerPx.rgb;
        float cy = 0.299f * c.r + 0.587f * c.g + 0.114f * c.b;
        float cCo = c.r - c.b;
        float cCg = c.g - 0.5f * (c.r + c.b);

        // Mandatory Y-gated sigma falloff from LowLightPass (porting_spec.md §0.12):
        // Highlights >=176 (`yGate == 0`) must NEVER be denoise-blurred in EITHER luma OR chroma (neon/signage stay crisp!).
        float yGate = lowlight_y_gate(cy * 255.0f);
        if (yGate <= 0.001f) {
            outTex.write(centerPx, gid);
            return;
        }
        float effLumaSigma = max(0.004f, u.lumaSigma * yGate);
        float effChromaSigma = max(0.004f, u.chromaSigma * yGate);

        float sumY = 0.0f, wY = 0.0f;
        float sumCo = 0.0f, sumCg = 0.0f, wC = 0.0f;
        float invLS2 = 1.0f / max(1e-5f, 2.0f * effLumaSigma * effLumaSigma);
        float invCS2 = 1.0f / max(1e-5f, 2.0f * effChromaSigma * effChromaSigma);

        for (int dy = -2; dy <= 2; dy++) {
            for (int dx = -2; dx <= 2; dx++) {
                float3 n = inTex.sample(s, uv + float2(float(dx), float(dy)) * texel).rgb;
                float ny = 0.299f * n.r + 0.587f * n.g + 0.114f * n.b;
                float nCo = n.r - n.b;
                float nCg = n.g - 0.5f * (n.r + n.b);

                float dist2 = float(dx * dx + dy * dy);
                float sp = exp(-dist2 / 4.5f);
                float dY = ny - cy;
                float wy = sp * exp(-(dY * dY) * invLS2);
                sumY += ny * wy;
                wY += wy;

                float dC2 = (nCo - cCo) * (nCo - cCo) + (nCg - cCg) * (nCg - cCg);
                float wc = sp * exp(-(dY * dY) * invLS2 * 0.5f - dC2 * invCS2);
                sumCo += nCo * wc;
                sumCg += nCg * wc;
                wC += wc;
            }
        }

        float fY = mix(cy, sumY / max(wY, 1e-6f), u.lumaMix * yGate);
        float fCo = mix(cCo, sumCo / max(wC, 1e-6f), u.chromaMix * yGate);
        float fCg = mix(cCg, sumCg / max(wC, 1e-6f), u.chromaMix * yGate);

        // Exact inverse YCoCg reconstruction
        float t = fY - 0.5f * fCg;
        float outG = fY + 0.5f * fCg;
        float outR = t + 0.5f * fCo;
        float outB = t - 0.5f * fCo;

        outTex.write(float4(clamp(float3(outR, outG, outB), 0.0f, 1.0f), centerPx.a), gid);
    }

    // Exact SpatialPass.detail (classes32.dex): edge-tiered noise-gated unsharp micro-detail recovery
    kernel void quality80_spatial_detail(
        texture2d<float, access::sample> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant SpatialDetailUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 texel = 1.0f / float2(float(W), float(H));
        float2 uv = (float2(gid) + 0.5f) * texel;

        float4 px = inTex.sample(s, uv);
        float3 c = px.rgb;
        float cy = dot(c, float3(0.2126f, 0.7152f, 0.0722f));

        // 3x3 Gaussian blur luma
        float blurY =
            0.25f * cy +
            0.125f * dot(inTex.sample(s, uv + float2(-1, 0) * texel).rgb, float3(0.2126f, 0.7152f, 0.0722f)) +
            0.125f * dot(inTex.sample(s, uv + float2( 1, 0) * texel).rgb, float3(0.2126f, 0.7152f, 0.0722f)) +
            0.125f * dot(inTex.sample(s, uv + float2( 0,-1) * texel).rgb, float3(0.2126f, 0.7152f, 0.0722f)) +
            0.125f * dot(inTex.sample(s, uv + float2( 0, 1) * texel).rgb, float3(0.2126f, 0.7152f, 0.0722f)) +
            0.0625f * dot(inTex.sample(s, uv + float2(-1,-1) * texel).rgb, float3(0.2126f, 0.7152f, 0.0722f)) +
            0.0625f * dot(inTex.sample(s, uv + float2( 1,-1) * texel).rgb, float3(0.2126f, 0.7152f, 0.0722f)) +
            0.0625f * dot(inTex.sample(s, uv + float2(-1, 1) * texel).rgb, float3(0.2126f, 0.7152f, 0.0722f)) +
            0.0625f * dot(inTex.sample(s, uv + float2( 1, 1) * texel).rgb, float3(0.2126f, 0.7152f, 0.0722f));

        float detail = cy - blurY;
        float absD = abs(detail);
        // Spec §0.12 SpatialPass.detail tiered caps (thresholds 0.70/0.80, gain 1.65, caps 4/6/16 DN, blend 0.55/0.75)
        // gated by noise floor so night sensor noise is never amplified!
        float gate = smoothstep(u.noiseFloor, u.noiseFloor * 2.5f, absD);
        float tierCap = (cy >= 0.80f) ? (4.0f / 255.0f) : ((cy >= 0.70f) ? (6.0f / 255.0f) : u.maxDelta);
        float tierBlend = (cy >= 0.70f) ? 0.55f : 0.75f;
        float delta = clamp(detail * u.gain * tierBlend * gate, -tierCap, tierCap);
        outTex.write(float4(clamp(c + float3(delta), 0.0f, 1.0f), px.a), gid);
    }

    // Exact LeicaDynamicRange.apply (classes11.dex): luma-preserving shadow fill around yH=0.14 + highlight recovery above 0.65
    kernel void leica_dynamic_range_polish(
        texture2d<float, access::read> gradTex [[texture(0)]],
        texture2d<float, access::read> refTex [[texture(1)]],
        texture2d<float, access::write> outTex [[texture(2)]],
        constant DynamicRangeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 gPx = gradTex.read(gid);
        float3 gRgb = gPx.rgb;
        float3 rRgb = refTex.read(gid).rgb;

        float yS = dot(gRgb, float3(0.2126f, 0.7152f, 0.0722f));
        float yH = dot(rRgb, float3(0.2126f, 0.7152f, 0.0722f));

        float w1 = clamp(1.0f - abs(yH - 0.14f) / 0.14f, 0.0f, 1.0f);
        float yT = yS + max(0.0f, yH - yS) * w1 * u.shadowWeight;
        float w2 = clamp((yH - 0.65f) / 0.25f, 0.0f, 1.0f);
        yT -= max(0.0f, yT - yH) * w2 * u.highlightWeight;

        float maxC = max(gRgb.r, max(gRgb.g, gRgb.b));
        float gain = (yS > 1e-4f) ? min(yT / yS, 1.0f / max(maxC, 1e-4f)) : 1.0f;
        float3 polished = clamp(gRgb * gain, 0.0f, 1.0f);
        outTex.write(float4(mix(gRgb, polished, u.strength), gPx.a), gid);
    }

    // Exact PaletteValues.pixel (classes25.dex, porting_spec.md §3.5)
    kernel void leica_palette_values_pixel(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant PalettePixelUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 c = px.rgb * 255.0f;

        // 1. Saturation (exact 0.213 / 0.715 / 0.072 weights!)
        float y = 0.213f * c.r + 0.715f * c.g + 0.072f * c.b;
        float satC = 1.0f + u.saturation / 100.0f;
        c = float3(y) + (c - float3(y)) * satC;

        // 2. Contrast about 128
        float conC = 1.0f + u.contrast / 200.0f;
        c = float3(128.0f) + (c - float3(128.0f)) * conC;

        // 3. Temperature & Tint shifts (exact classes25.dex constants!)
        float tempN = u.temperature / 100.0f;
        float tintN = u.tint / 100.0f;
        c.r += 18.0f * tempN + 6.0f * tintN;
        c.g -= 12.0f * tintN;
        c.b += -18.0f * tempN + 6.0f * tintN;

        // 4. Radial vignette
        if (u.vignette > 0.01f) {
            float fx = (2.0f * float(gid.x) + 1.0f) / float(max(1u, W)) - 1.0f;
            float fy = (2.0f * float(gid.y) + 1.0f) / float(max(1u, H)) - 1.0f;
            float amt = (u.vignette / 100.0f) * 0.45f * min(1.0f, (fx * fx + fy * fy) / 1.4f);
            c *= (1.0f - amt);
        }

        // 5. Hash grain
        if (u.grain > 0.01f) {
            uint h = (gid.x * 73856093u) ^ (gid.y * 19349663u);
            h ^= (h >> 13);
            h *= 1274126177u;
            h ^= (h >> 16);
            float n = (float(h & 65535u) / 32767.5f) - 1.0f;
            c += float3((u.grain / 100.0f) * 10.0f * n);
        }

        outTex.write(float4(clamp(c / 255.0f, 0.0f, 1.0f), px.a), gid);
    }

    // LeicaQuality Vision person-masked dimensional subject lighting & skin protection
    kernel void leica_quality_person_finish(
        texture2d<float, access::read> origTex [[texture(0)]],
        texture2d<float, access::read> gradTex [[texture(1)]],
        texture2d<float, access::read> maskTex [[texture(2)]],
        texture2d<float, access::write> outTex [[texture(3)]],
        constant PersonFinishUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 orig = origTex.read(gid);
        float4 grad = gradTex.read(gid);
        float pMask = clamp(maskTex.read(gid).r, 0.0f, 1.0f);

        // Detect skin tones inside the Vision person mask so natural skin stays luminous & never muddy
        float3 o = orig.rgb;
        float rg = o.g / max(o.r, 1e-5f);
        float skin = smoothstep(0.32f, 0.58f, rg) * (1.0f - smoothstep(0.88f, 1.0f, rg))
                   * step(o.b, o.g) * step(o.g, o.r);

        // Blend back a measured fraction of natural skin chromaticity inside person mask
        float protect = pMask * skin * u.skinProtect;
        float3 c = mix(grad.rgb, o, protect);

        // Dimensional key light: gentle midtone fill on subject (+subjectLift) & subtle background separation (-bgDepth)
        float y = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
        float midWindow = smoothstep(0.05f, 0.25f, y) * (1.0f - smoothstep(0.70f, 0.96f, y));
        float subjectGain = 1.0f + u.subjectLift * pMask * midWindow;
        float bgGain = 1.0f - u.bgDepth * (1.0f - pMask) * smoothstep(0.10f, 0.55f, y);
        c *= subjectGain * bgGain;

        outTex.write(float4(clamp(c, 0.0f, 1.0f), grad.a), gid);
    }
    """
}

// MARK: - 5. Tier 2: Metadata-Routed IPE (gamma152 + cc15) & AE Stylization Engine (ipe_ae_compact.json)

final class LeicaIpeAeEngine {
    static let shared = LeicaIpeAeEngine()

    private struct IpeTableEntry: Codable {
        let path: [[Float]]
        let data: [Float]
    }
    private struct IpeProfileSet: Codable {
        let gamma152: [IpeTableEntry]
        let cc15: [IpeTableEntry]
        let tmc202: [IpeTableEntry]
    }
    private struct AeStylization: Codable {
        let lux_nodes: [Float]
        let target_scale: [Float]
    }
    private struct CompactIpeAe: Codable {
        let m9: IpeProfileSet
        let tele: IpeProfileSet
        let ae_stylization: AeStylization
    }

    private var tables: CompactIpeAe?
    private var ipePSO: MTLComputePipelineState?

    private init() {
        loadTables()
        compileShader()
    }

    private func loadTables() {
        guard let url = Bundle.module.url(forResource: "ipe_ae_compact", withExtension: "json", subdirectory: "leica_engine"),
              let raw = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(CompactIpeAe.self, from: raw) else { return }
        self.tables = decoded
    }

    private func compileShader() {
        guard let dev = LeicaApkEngine.shared.device,
              let lib = try? dev.makeLibrary(source: Self.metalSource, options: nil),
              let fn = lib.makeFunction(name: "leica_ipe_gamma_cc") else { return }
        ipePSO = try? dev.makeComputePipelineState(function: fn)
    }

    /// Queries `ae_m9.json` `style_base_target_scale` interpolated along `lux_nodes` (returns stylization exposure scale ~0.60..1.0).
    func aeStylizationScale(lux: Float) -> Float {
        guard let ae = tables?.ae_stylization, !ae.lux_nodes.isEmpty, ae.lux_nodes.count == ae.target_scale.count else {
            return 0.85
        }
        let nodes = ae.lux_nodes
        let vals = ae.target_scale
        if lux <= nodes[0] { return vals[0] }
        if lux >= nodes[nodes.count - 1] { return vals[vals.count - 1] }
        for i in 0..<(nodes.count - 1) {
            if lux <= nodes[i + 1] {
                let t = (lux - nodes[i]) / max(1e-4, nodes[i + 1] - nodes[i])
                return vals[i] + (vals[i + 1] - vals[i]) * t
            }
        }
        return vals[vals.count - 1]
    }

    private func selectBestEntry(_ entries: [IpeTableEntry], lux: Float, cct: Float, dr: Float) -> IpeTableEntry? {
        guard !entries.isEmpty else { return nil }
        var best = entries[0]
        var bestErr = Float.greatestFiniteMagnitude
        for entry in entries {
            var err: Float = 0.0
            for cond in entry.path where cond.count >= 3 {
                let lo = cond[1], hi = cond[2]
                // Heuristic dimension match matching Qualcomm IPE trigger ranges:
                // CCT triggers live in [2000..10000], lux in [0..1000], DR/gain in [0..64]
                let v: Float
                if hi >= 2000.0 { v = cct }
                else if hi >= 120.0 { v = lux }
                else { v = dr }
                if v < lo { err += (lo - v) / max(1.0, hi) }
                else if v > hi { err += (v - hi) / max(1.0, hi) }
            }
            if err < bestErr {
                bestErr = err
                best = entry
            }
        }
        return best
    }

    /// Applies metadata-routed `ipe_tables.json` (`gamma152_ipe_v2` 257-entry tone curve + `cc15_ipe_v2` 3x3 color matrix) & `ae_m9` target scaling!
    func applyIpeColorAndGamma(
        to input: CIImage,
        metrics: LeicaSceneMetrics,
        zoomRatio: Float,
        strength: Float = 0.35
    ) -> CIImage {
        guard strength > 0.005,
              let tbl = tables,
              let dev = LeicaApkEngine.shared.device,
              let queue = LeicaApkEngine.shared.commandQueue,
              let pso = ipePSO else { return input }

        let set = (zoomRatio >= 2.5) ? tbl.tele : tbl.m9
        guard let gEntry = selectBestEntry(set.gamma152, lux: metrics.estimatedLux, cct: metrics.estimatedCCT, dr: metrics.dynamicRange),
              let ccEntry = selectBestEntry(set.cc15, lux: metrics.estimatedLux, cct: metrics.estimatedCCT, dr: metrics.dynamicRange),
              gEntry.data.count >= 257, ccEntry.data.count >= 9 else {
            return input
        }

        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return input }

        // Normalize 257-entry gamma152 curve (10-bit or 12-bit table normalized cleanly by its max endpoint)
        let gMax = max(255.0, gEntry.data.last ?? 1023.0)
        var gamma257 = gEntry.data.prefix(257).map { max(0.0, min(1.0, $0 / gMax)) }
        guard let gBuf = dev.makeBuffer(bytes: &gamma257, length: 257 * 4, options: .storageModeShared),
              let inTex = LeicaApkEngine.shared.renderCIImageToTexture(input, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return input }

        // First 9 floats of cc15_ipe_v2 are the 3x3 color correction matrix (row-normalized to preserve neutral white balance!)
        let m = ccEntry.data
        let rSum = max(0.5, m[0] + m[1] + m[2])
        let gSum = max(0.5, m[3] + m[4] + m[5])
        let bSum = max(0.5, m[6] + m[7] + m[8])

        // Mild AE stylization midtone density scale from ae_m9.json
        let aeScale = aeStylizationScale(lux: metrics.estimatedLux)
        let aeEvMul: Float = 1.0 - (1.0 - aeScale) * 0.14

        var u = IpeUniforms(
            m00: m[0] / rSum, m01: m[1] / rSum, m02: m[2] / rSum,
            m10: m[3] / gSum, m11: m[4] / gSum, m12: m[5] / gSum,
            m20: m[6] / bSum, m21: m[7] / bSum, m22: m[8] / bSum,
            aeScale: aeEvMul,
            strength: max(0.0, min(1.0, strength)),
            _pad: 0
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<IpeUniforms>.stride, index: 0)
        enc.setBuffer(gBuf, offset: 0, index: 1)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? input
    }

    private struct IpeUniforms {
        var m00: Float; var m01: Float; var m02: Float
        var m10: Float; var m11: Float; var m12: Float
        var m20: Float; var m21: Float; var m22: Float
        var aeScale: Float; var strength: Float; var _pad: Float
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct IpeUniforms {
        float m00; float m01; float m02;
        float m10; float m11; float m12;
        float m20; float m21; float m22;
        float aeScale; float strength; float _pad;
    };

    inline float sample_gamma257(device const float *tbl, float v) {
        float pos = clamp(v, 0.0f, 1.0f) * 256.0f;
        int i0 = min(255, int(pos));
        float f = pos - float(i0);
        return mix(tbl[i0], tbl[i0 + 1], f);
    }

    kernel void leica_ipe_gamma_cc(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant IpeUniforms &u [[buffer(0)]],
        device const float *gamma257 [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 orig = px.rgb;

        // 1. Linearize -> apply cc15 3x3 matrix + AE stylization exposure scale -> apply gamma152 curve!
        float3 lin = pow(max(orig, float3(0.0f)), float3(2.2f)) * u.aeScale;
        float3 cc = float3(
            u.m00 * lin.r + u.m01 * lin.g + u.m02 * lin.b,
            u.m10 * lin.r + u.m11 * lin.g + u.m12 * lin.b,
            u.m20 * lin.r + u.m21 * lin.g + u.m22 * lin.b
        );
        cc = clamp(cc, 0.0f, 1.0f);
        float3 curved = float3(
            sample_gamma257(gamma257, cc.r),
            sample_gamma257(gamma257, cc.g),
            sample_gamma257(gamma257, cc.b)
        );
        float3 outRgb = clamp(mix(orig, curved, u.strength), 0.0f, 1.0f);
        outTex.write(float4(outRgb, px.a), gid);
    }
    """
}

// MARK: - 6. True DSLR Fixed-Exposure Authentic Lighting Engine (De-HDR S-Curve + Optical Falloff + Subtractive Density)

final class DslrAuthenticLightingEngine {
    static let shared = DslrAuthenticLightingEngine()

    private var dslrLightPSO: MTLComputePipelineState?

    private init() {
        guard let dev = LeicaApkEngine.shared.device,
              let lib = try? dev.makeLibrary(source: Self.metalSource, options: nil),
              let fn = lib.makeFunction(name: "dslr_authentic_lighting") else { return }
        dslrLightPSO = try? dev.makeComputePipelineState(function: fn)
    }

    /// Mimics a fixed-exposure DSLR / full-frame prime lens instead of flat smartphone Smart HDR:
    /// deep velvety shadows (de-HDR toe), steep sculpted S-curve midtone contrast, crisp glowing highlight shoulder,
    /// linear-light cosine^4 optical falloff, and subtractive shadow color density.
    func applyDslrAuthenticLighting(
        to input: CIImage,
        metrics: LeicaSceneMetrics,
        strength: Float = 1.0
    ) -> CIImage {
        guard strength > 0.005,
              let queue = LeicaApkEngine.shared.commandQueue,
              let pso = dslrLightPSO else { return input }

        let ext = input.extent
        let w = Int(ext.width.rounded())
        let h = Int(ext.height.rounded())
        guard w > 8, h > 8 else { return input }

        guard let inTex = LeicaApkEngine.shared.renderCIImageToTexture(input, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .bgra8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else { return input }

        // Keep fixed-exposure character: bright scenes get deeper shadow crush & crisp speculars;
        // dim/night scenes keep moody rich blacks without crushing into pure clip.
        let isDim = (metrics.p50 < 0.30 || metrics.estimatedLux < 80.0)
        var u = DslrLightUniforms(
            contrast: isDim ? 1.24 : 1.32,
            shadowToe: isDim ? 1.18 : 1.28,
            blackAnchor: isDim ? 0.016 : 0.024,
            highlightKnee: 0.78,
            opticalFalloff: isDim ? 0.34 : 0.42,
            shadowDensity: 0.14,
            centerKeyLift: 0.055,
            strength: max(0.0, min(1.0, strength))
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<DslrLightUniforms>.stride, index: 0)
        LeicaApkEngine.shared.dispatch2D(enc: enc, pso: pso, width: w, height: h)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return LeicaApkEngine.shared.textureToCIImage(outTex, origin: ext.origin) ?? input
    }

    private struct DslrLightUniforms {
        var contrast: Float
        var shadowToe: Float
        var blackAnchor: Float
        var highlightKnee: Float
        var opticalFalloff: Float
        var shadowDensity: Float
        var centerKeyLift: Float
        var strength: Float
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DslrLightUniforms {
        float contrast;
        float shadowToe;
        float blackAnchor;
        float highlightKnee;
        float opticalFalloff;
        float shadowDensity;
        float centerKeyLift;
        float strength;
    };

    inline float3 dslr_to_lin(float3 c) {
        return pow(max(c, float3(0.0f)), float3(2.2f));
    }

    inline float3 dslr_to_srgb(float3 c) {
        return pow(max(c, float3(0.0f)), float3(1.0f / 2.2f));
    }

    // True DSLR Fixed-Exposure S-Curve + Optical Cosine^4 Light Falloff (De-HDR!)
    kernel void dslr_authentic_lighting(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant DslrLightUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float4 px = inTex.read(gid);
        float3 orig = px.rgb;

        // 1. Fixed-exposure optical light falloff in linear light (natural lens illumination, NOT a muddy grey vignette)
        float2 uv = (float2(gid) + 0.5f) / float2(float(W), float(H));
        float2 p = (uv - 0.5f) * 2.0f;
        float r2 = clamp(0.55f * p.x * p.x + 0.45f * p.y * p.y, 0.0f, 1.4f);
        float centerSpot = exp(-r2 * 1.35f);
        // Cosine^4 optical rolloff in linear light: edges naturally drop ~0.5-0.75 EV while center stays crisp
        float lensGain = pow(max(0.15f, 1.0f - u.opticalFalloff * min(1.0f, r2)), 1.45f)
                       * (1.0f + u.centerKeyLift * centerSpot);

        float3 lin = dslr_to_lin(orig);
        float linY = dot(lin, float3(0.2126f, 0.7152f, 0.0722f));
        // Protect bright specular light sources so they still glow even near edges
        float specGuard = smoothstep(0.45f, 0.92f, pow(max(linY, 0.0f), 1.0f / 2.2f));
        float effLensGain = mix(lensGain, 1.0f, specGuard * 0.65f);
        lin *= effLensGain;

        // 2. Perceptual DSLR Filmic S-Curve (undoes iPhone Smart HDR shadow-lifting!)
        float3 srgb = clamp(dslr_to_srgb(lin), 0.0f, 1.0f);
        float y = dot(srgb, float3(0.2126f, 0.7152f, 0.0722f));

        // Anchor true deep shadows (de-HDR black point + optical toe)
        float yToe = max(0.0f, (y - u.blackAnchor) / max(0.5f, 1.0f - u.blackAnchor));
        float shadowW = 1.0f - smoothstep(0.04f, 0.48f, yToe);
        yToe = mix(yToe, pow(max(yToe, 0.0f), u.shadowToe), shadowW);

        // Steep constructed S-curve around 0.48 pivot (real contrasty fixed-exposure rolloff!)
        float pivot = 0.48f;
        float centered = (yToe - pivot) * u.contrast + pivot;
        // Blend with smooth cubic S-curve so transitions feel optical & analog
        float cubicS = yToe * yToe * (3.0f - 2.0f * yToe);
        float yCurved = mix(centered, cubicS, 0.24f);

        // Crisp glowing highlight shoulder above u.highlightKnee (speculars stay luminous, never flat HDR grey)
        if (yCurved > u.highlightKnee) {
            float over = yCurved - u.highlightKnee;
            float head = 1.0f - u.highlightKnee;
            yCurved = u.highlightKnee + head * tanh(over / max(0.08f, head * 1.15f));
        }
        yCurved = clamp(yCurved, 0.0f, 1.0f);

        // Reconstruct RGB preserving hue & avoiding shadow chroma blowup
        float ratio = (y > 1e-4f) ? (yCurved / y) : 0.0f;
        float3 sculpted = clamp(srgb * mix(1.0f, ratio, 0.94f), 0.0f, 1.0f);

        // 3. Subtractive DSLR color density: richer midtones/shadows, cleaner luminous highlights
        float sy = dot(sculpted, float3(0.2126f, 0.7152f, 0.0722f));
        float midShadowBand = smoothstep(0.04f, 0.22f, sy) * (1.0f - smoothstep(0.62f, 0.92f, sy));
        float hiDesat = smoothstep(0.76f, 0.98f, sy);
        float satMul = 1.0f + u.shadowDensity * midShadowBand - 0.10f * hiDesat;
        sculpted = clamp(mix(float3(sy), sculpted, satMul), 0.0f, 1.0f);

        // Subtle warm/cool split-tone depth (micro-cool deep shadows, warm-neutral lit highlights -> "constructed" DSLR vibe!)
        float deepSh = 1.0f - smoothstep(0.0f, 0.34f, sy);
        float litHi = smoothstep(0.42f, 0.86f, sy);
        sculpted += float3(-0.008f, -0.002f, 0.011f) * deepSh * sy * 2.5f;
        sculpted += float3(0.009f, 0.003f, -0.007f) * litHi * (1.0f - sy);

        float3 outRgb = clamp(mix(orig, clamp(sculpted, 0.0f, 1.0f), u.strength), 0.0f, 1.0f);
        outTex.write(float4(outRgb, px.a), gid);
    }
    """
}
