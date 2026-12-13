import Foundation
import UIKit
import CoreImage
import CoreGraphics
import Accelerate

// MARK: - Scene Statistics & EV100 Tiering

struct LunaSceneStats: Equatable {
    var p05: Float = 0.08
    var p50: Float = 0.45
    var p95: Float = 0.85
    var darkFrac: Float = 0.10
    var brightFrac: Float = 0.01
    var protectSkin: Float = 0.0
    var warmNorm: Float = 0.0
    var tintNorm: Float = 0.0
    var isoNorm: Float = 0.0
}

final class LunaAiEngine {
    static let shared = LunaAiEngine()

    static let modeNone = 0
    static let modeCinema = 1
    static let modeVibrant = 2
    static let modeReal = 3

    private let tanhLut: [Float]

    private init() {
        var lut = [Float](repeating: 0, count: 513)
        for i in 0..<513 {
            let x = -6.0 + Double(i) * (12.0 / 512.0)
            lut[i] = Float(tanh(x))
        }
        self.tanhLut = lut
    }

    @inline(__always)
    private func fastTanh(_ x: Float) -> Float {
        let idx = max(0, min(512, Int(((x + 6.0) * (512.0 / 12.0) + 0.5))))
        return tanhLut[idx]
    }

    @inline(__always)
    private func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
        let t = max(0, min(1, (x - e0) / (e1 - e0)))
        return t * t * (3.0 - 2.0 * t)
    }

    // MARK: - EV100 Scene Tiering (LowLight.kt)

    static func ev100(aperture: Double, exposureSec: Double, iso: Double) -> Double {
        let ap = max(1.0, aperture)
        let exp = max(1e-5, exposureSec)
        let isoClamped = max(25.0, iso)
        return log2((ap * ap) / exp) - log2(isoClamped / 100.0)
    }

    static func sceneTier(ev100: Double, iso: Double) -> SceneTier {
        if ev100 >= 8.5 && iso <= 160 { return .daylight }
        if ev100 >= 5.5 && iso <= 380 { return .indoor }
        if ev100 >= 2.5 && iso <= 1500 { return .dim }
        return .dark
    }

    // MARK: - Scene Analyzer (96x96 subsample)

    func analyze(cgImage: CGImage, iso: Float = 100) -> LunaSceneStats {
        let sw = min(96, max(16, cgImage.width))
        let sh = min(96, max(16, cgImage.height))
        var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: sw, height: sh,
            bitsPerComponent: 8, bytesPerRow: sw * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return LunaSceneStats()
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sw, height: sh))
        return analyzeRGBA(rgba, count: sw * sh, iso: iso)
    }

    func analyzeRGBA(_ rgba: [UInt8], count: Int, iso: Float = 100) -> LunaSceneStats {
        guard count > 0 else { return LunaSceneStats() }
        var hist = [Int](repeating: 0, count: 256)
        var darkCnt = 0
        var brightCnt = 0
        var skinCnt = 0
        var midCnt = 0
        var sumWarm: Float = 0
        var sumTint: Float = 0

        for i in 0..<count {
            let p = i * 4
            let r = Float(rgba[p])
            let g = Float(rgba[p + 1])
            let b = Float(rgba[p + 2])
            let y = 0.299 * r + 0.587 * g + 0.114 * b
            let yi = max(0, min(255, Int(y)))
            hist[yi] += 1
            if yi < 56 { darkCnt += 1 }
            if yi > 232 { brightCnt += 1 }

            if yi >= 48 && yi <= 225 {
                let cb = b - y
                let cr = r - y
                if cb >= -30 && cb <= -4 && cr >= 8 && cr <= 36 && r > g && g > b - 10 {
                    skinCnt += 1
                }
            }
            if yi >= 28 && yi <= 224 {
                let mx = max(r, max(g, b))
                let mn = min(r, min(g, b))
                if mx - mn < 85 {
                    sumWarm += (r - b)
                    sumTint += (g - 0.5 * (r + b))
                    midCnt += 1
                }
            }
        }

        func percentile(_ frac: Float) -> Float {
            let target = Int(Float(count) * frac)
            var acc = 0
            for v in 0..<256 {
                acc += hist[v]
                if acc >= target { return Float(v) / 255.0 }
            }
            return 1.0
        }

        let warmNorm: Float
        let tintNorm: Float
        if midCnt >= 16 {
            warmNorm = max(-0.65, min(0.85, (sumWarm / Float(midCnt)) / 58.0))
            tintNorm = max(-0.55, min(0.55, (sumTint / Float(midCnt)) / 42.0))
        } else {
            warmNorm = 0
            tintNorm = 0
        }

        let isoNorm = max(0, min(1, log(max(50, iso) / 100.0) / (log(2.0) * 6.0)))
        return LunaSceneStats(
            p05: percentile(0.05),
            p50: percentile(0.50),
            p95: percentile(0.95),
            darkFrac: Float(darkCnt) / Float(count),
            brightFrac: Float(brightCnt) / Float(count),
            protectSkin: (Float(skinCnt) / Float(count) >= 0.09) ? 1.0 : 0.0,
            warmNorm: warmNorm,
            tintNorm: tintNorm,
            isoNorm: isoNorm
        )
    }

    // MARK: - Adaptive 17x17x17 Neural 3D-LUT Builder (exact LunaAi.kt)

    func buildAdaptiveCube(mode: Int, stats: LunaSceneStats) -> CubePayload? {
        guard mode == Self.modeCinema || mode == Self.modeVibrant || mode == Self.modeReal else { return nil }

        let w1: [Float], b1: [Float], w2: [Float], b2: [Float], w3: [Float], b3: [Float]
        let c0: Float, c1: Float, c2: Float

        switch mode {
        case Self.modeCinema:
            w1 = LunaAiWeights.CIN_W1; b1 = LunaAiWeights.CIN_B1
            w2 = LunaAiWeights.CIN_W2; b2 = LunaAiWeights.CIN_B2
            w3 = LunaAiWeights.CIN_W3; b3 = LunaAiWeights.CIN_B3
            c0 = max(-0.3, min(0.8, stats.warmNorm))
            c1 = stats.isoNorm
            c2 = stats.protectSkin
        case Self.modeVibrant:
            w1 = LunaAiWeights.VIB_W1; b1 = LunaAiWeights.VIB_B1
            w2 = LunaAiWeights.VIB_W2; b2 = LunaAiWeights.VIB_B2
            w3 = LunaAiWeights.VIB_W3; b3 = LunaAiWeights.VIB_B3
            c0 = max(-0.4, min(0.8, stats.warmNorm))
            c1 = stats.isoNorm
            c2 = stats.protectSkin
        default:
            w1 = LunaAiWeights.REAL_W1; b1 = LunaAiWeights.REAL_B1
            w2 = LunaAiWeights.REAL_W2; b2 = LunaAiWeights.REAL_B2
            w3 = LunaAiWeights.REAL_W3; b3 = LunaAiWeights.REAL_B3
            c0 = stats.warmNorm
            c1 = stats.tintNorm
            c2 = stats.isoNorm
        }

        let hiTrim: Float = (stats.p95 > 0.78 || stats.brightFrac > 0.015)
            ? max(0, min(0.42, max(0, stats.p95 - 0.78) * 1.45 + max(0, stats.brightFrac - 0.012) * 1.65))
            : 0
        let overPull: Float = (stats.p50 > 0.56)
            ? max(0, min(0.18, (stats.p50 - 0.56) * 0.58))
            : 0
        let darkLift: Float
        if mode == Self.modeCinema {
            darkLift = (stats.p50 < 0.12 && stats.p95 < 0.42)
                ? max(0, min(0.07, (0.12 - stats.p50) * 0.65)) * (1.0 - 0.35 * stats.isoNorm)
                : 0
        } else {
            darkLift = (stats.p50 < 0.24 && stats.p95 < 0.68)
                ? max(0, min(0.13, (0.24 - stats.p50) * 0.62)) * (1.0 - 0.50 * smoothstep(0.55, 0.70, stats.p95)) * (1.0 - 0.30 * stats.isoNorm)
                : 0
        }

        let dim = 17
        var out = [Float](repeating: 1.0, count: dim * dim * dim * 4)
        var h1 = [Float](repeating: 0, count: 24)
        var h2 = [Float](repeating: 0, count: 16)
        var baseBias1 = [Float](repeating: 0, count: 24)

        // Precompute context contribution to layer 1
        for j in 0..<24 {
            baseBias1[j] = b1[j] + c0 * w1[3 * 24 + j] + c1 * w1[4 * 24 + j] + c2 * w1[5 * 24 + j]
        }

        var dst = 0
        let inv16: Float = 1.0 / 16.0

        for bi in 0..<dim {
            let b0 = Float(bi) * inv16
            for gi in 0..<dim {
                let g0 = Float(gi) * inv16
                for ri in 0..<dim {
                    let r0 = Float(ri) * inv16

                    // Stage 1: Adaptive Exposure & Highlight Protection
                    let y0 = 0.299 * r0 + 0.587 * g0 + 0.114 * b0
                    var yAdj = y0
                    if darkLift > 0.002 && y0 > 0.004 {
                        yAdj += darkLift * smoothstep(0.015, 0.20, y0) * (1.0 - smoothstep(0.48, 0.86, y0)) * (0.28 + 0.72 * (1.0 - y0))
                    }
                    if overPull > 0.002 && y0 > 0.05 {
                        yAdj *= (1.0 - overPull * smoothstep(0.06, 0.55, y0))
                    }
                    if hiTrim > 0.002 && y0 > 0.62 {
                        yAdj -= hiTrim * smoothstep(0.62, 0.96, y0) * (y0 - 0.58)
                    }
                    yAdj = max(0, min(1, yAdj))
                    let expScale: Float = (y0 > 0.002) ? max(0.68, min(1.48, yAdj / y0)) : 1.0
                    var r = max(0, min(1, r0 * expScale))
                    var g = max(0, min(1, g0 * expScale))
                    var b = max(0, min(1, b0 * expScale))

                    if hiTrim > 0.02 && y0 > 0.82 {
                        let desat = 0.25 * hiTrim * smoothstep(0.82, 0.98, y0)
                        r += (yAdj - r) * desat
                        g += (yAdj - g) * desat
                        b += (yAdj - b) * desat
                    }

                    // Stage 2: 6 -> 24 -> 16 -> 3 Residual MLP
                    for j in 0..<24 {
                        let v = baseBias1[j] + r * w1[j] + g * w1[24 + j] + b * w1[48 + j]
                        h1[j] = v > 0 ? v : 0
                    }
                    for j in 0..<16 {
                        var v = b2[j]
                        for k in 0..<24 {
                            let hk = h1[k]
                            if hk > 0 { v += hk * w2[k * 16 + j] }
                        }
                        h2[j] = v > 0 ? v : 0
                    }
                    var z0 = b3[0], z1 = b3[1], z2 = b3[2]
                    for k in 0..<16 {
                        let hk = h2[k]
                        if hk > 0 {
                            let row = k * 3
                            z0 += hk * w3[row]
                            z1 += hk * w3[row + 1]
                            z2 += hk * w3[row + 2]
                        }
                    }

                    out[dst] = max(0, min(1, r + fastTanh(z0) * 0.25))
                    out[dst + 1] = max(0, min(1, g + fastTanh(z1) * 0.25))
                    out[dst + 2] = max(0, min(1, b + fastTanh(z2) * 0.25))
                    out[dst + 3] = 1.0
                    dst += 4
                }
            }
        }

        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        return CubePayload(dimension: dim, data: data)
    }
}

// MARK: - LUNA.4I Computational Finishing (Starlet Denoise, Dark-Lift & Night Linear Merge)

final class Luna4IProcessor {
    static let shared = Luna4IProcessor()

    /// Applies LUNA.4I Starlet-inspired edge-preserving denoise, shadow dark-lift (when dark tier),
    /// and edge-coherent anti-halo sharpening via CoreImage/Metal.
    func enhance(
        ciImage: CIImage,
        iso: Double,
        tier: SceneTier,
        extraSharpen: Double = 0,
        fastMode: Bool = false
    ) -> CIImage {
        var out = ciImage
        let extent = ciImage.extent
        let isoNorm = Float(max(0, min(1, (iso - 80.0) / 1000.0)))

        // 1. Chroma & Luma edge-preserving denoise calibrated to ISO & Scene Tier
        let noiseLevel: Float
        let sharpVal: Float
        if fastMode {
            noiseLevel = 0.008 + 0.016 * isoNorm
            sharpVal = Float(0.32 - 0.08 * Double(isoNorm) + extraSharpen * 0.45)
        } else {
            switch tier {
            case .daylight:
                noiseLevel = 0.006 + 0.010 * isoNorm
                sharpVal = Float(0.45 + extraSharpen * 0.45)
            case .indoor:
                noiseLevel = 0.014 + 0.022 * isoNorm
                sharpVal = Float(0.42 + extraSharpen * 0.45)
            case .dim:
                noiseLevel = 0.024 + 0.032 * isoNorm
                sharpVal = Float(0.36 + extraSharpen * 0.40)
            case .dark:
                noiseLevel = 0.035 + 0.040 * isoNorm
                sharpVal = Float(0.30 + extraSharpen * 0.35)
            }
        }

        if let nr = CIFilter(name: "CINoiseReduction") {
            nr.setValue(out, forKey: kCIInputImageKey)
            nr.setValue(noiseLevel, forKey: "inputNoiseLevel")
            nr.setValue(max(0.15, min(0.85, sharpVal)), forKey: "inputSharpness")
            if let res = nr.outputImage { out = res.cropped(to: extent) }
        }

        // 2. LUNA.4I brightenDark illumination-preserving shadow lift for dark scenes
        if !fastMode && (tier == .dim || tier == .dark) {
            if let hs = CIFilter(name: "CIHighlightShadowAdjust") {
                hs.setValue(out, forKey: kCIInputImageKey)
                hs.setValue(tier == .dark ? 0.36 : 0.18, forKey: "inputShadowAmount")
                hs.setValue(0.92, forKey: "inputHighlightAmount")
                if let res = hs.outputImage { out = res.cropped(to: extent) }
            }
        }

        // 3. Edge-coherent anti-halo luminance sharpening
        if extraSharpen > 0.02 || !fastMode {
            let sh = CIFilter.sharpenLuminance()
            sh.inputImage = out
            sh.sharpness = Float(max(0.12, min(0.95, 0.22 + extraSharpen * 0.65)))
            sh.radius = 1.4
            if let res = sh.outputImage { out = res.cropped(to: extent) }
        }

        return out
    }
}

// MARK: - LUNA Night Linear Multi-Frame Accumulator & Tone Mapper

final class LunaNightAccumulator {
    private let width: Int
    private let height: Int
    private var accR: [Float]
    private var accG: [Float]
    private var accB: [Float]
    private var accW: [Float]
    private var baseLuma: [Float]?
    private var bestSharpness: Float = 0
    private(set) var frameCount: Int = 0

    // Exact sRGB -> Linear EOTF LUT
    private static let srgbToLinear: [Float] = (0..<256).map { i in
        let x = Float(i) / 255.0
        return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        let n = width * height
        self.accR = [Float](repeating: 0, count: n)
        self.accG = [Float](repeating: 0, count: n)
        self.accB = [Float](repeating: 0, count: n)
        self.accW = [Float](repeating: 0, count: n)
    }

    func addFrame(_ cgImage: CGImage) {
        guard frameCount < 28 else { return }
        let n = width * height
        var rgba = [UInt8](repeating: 0, count: n * 4)
        guard let ctx = CGContext(
            data: &rgba, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Lucky imaging sharpness estimate in center 50%
        let x0 = width / 4, x1 = (width * 3) / 4
        let y0 = height / 4, y1 = (height * 3) / 4
        var gradSum: Float = 0
        var gradCnt = 0
        var y = y0
        while y < y1 - 2 {
            var x = x0
            while x < x1 - 2 {
                let p = (y * width + x) * 4
                let pr = (y * width + x + 2) * 4
                let pd = ((y + 2) * width + x) * 4
                let l0 = Float(rgba[p + 1])
                gradSum += abs(l0 - Float(rgba[pr + 1])) + abs(l0 - Float(rgba[pd + 1]))
                gradCnt += 1
                x += 4
            }
            y += 4
        }
        let sharp = gradCnt > 0 ? gradSum / Float(gradCnt) : 1.0
        if frameCount == 0 {
            bestSharpness = max(sharp, 0.1)
        } else {
            bestSharpness = max(bestSharpness, sharp)
        }
        let q = sharp / max(bestSharpness, 0.1)
        if frameCount > 1 && q < 0.72 { return }
        let fw = pow(min(1.0, q), 4.0)

        let lin = Self.srgbToLinear
        if baseLuma == nil {
            var base = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let p = i * 4
                let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
                base[i] = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
                accR[i] = lin[r] * fw
                accG[i] = lin[g] * fw
                accB[i] = lin[b] * fw
                accW[i] = fw
            }
            baseLuma = base
            frameCount = 1
            return
        }

        guard let base = baseLuma else { return }
        for i in 0..<n {
            let p = i * 4
            let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
            let l = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
            let thr = max(18.0, 20.0 * sqrt(1.0 + base[i] / 40.0))
            let diff = abs(l - base[i]) / thr
            let d2 = diff * diff
            let wt = fw / (1.0 + d2 * d2)
            accR[i] += lin[r] * wt
            accG[i] += lin[g] * wt
            accB[i] += lin[b] * wt
            accW[i] += wt
        }
        frameCount += 1
    }

    /// Performs LUNA Night linear tone-mapping with per-channel black point, partial grey-world WB,
    /// adaptive shadow lift, highlight knee, low-luma chroma reliability desat, and cinematic S-curve.
    func finalize() -> UIImage? {
        guard frameCount > 0 else { return nil }
        let n = width * height
        var linR = [Float](repeating: 0, count: n)
        var linG = [Float](repeating: 0, count: n)
        var linB = [Float](repeating: 0, count: n)
        var histY = [Int](repeating: 0, count: 1024)
        var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0
        var wbCnt = 0

        for i in 0..<n {
            let invW = 1.0 / max(accW[i], 1e-5)
            let r = accR[i] * invW
            let g = accG[i] * invW
            let b = accB[i] * invW
            linR[i] = r; linG[i] = g; linB[i] = b
            let yl = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let bin = max(0, min(1023, Int(sqrt(max(0, min(1, yl))) * 1023.0)))
            histY[bin] += 1
            if yl > 0.04 && yl < 0.60 {
                sumR += r; sumG += g; sumB += b
                wbCnt += 1
            }
        }

        // Median luma & black point
        func histPct(_ p: Float) -> Float {
            let target = Int(Float(n) * p)
            var c = 0
            for i in 0..<1024 {
                c += histY[i]
                if c >= target {
                    let s = Float(i) / 1023.0
                    return s * s
                }
            }
            return 1.0
        }

        let bp = min(histPct(0.002) * 0.9, 0.006)
        let medY = max((histPct(0.50) - bp) / max(1e-4, 1.0 - bp), 1e-4)
        let liftExp: Float = medY < 0.06 ? max(0.50, min(1.0, log(0.06) / log(medY))) : 1.0

        // Partial grey-world WB
        var wR: Float = 1.0, wG: Float = 1.0, wB: Float = 1.0
        if wbCnt > n / 50 && sumR > 0 && sumB > 0 {
            let mr = sumR / Float(wbCnt), mg = sumG / Float(wbCnt), mb = sumB / Float(wbCnt)
            wR = max(0.85, min(1.18, pow(mg / mr, 0.25)))
            wB = max(0.85, min(1.18, pow(mg / mb, 0.25)))
            let norm = 0.2126 * wR + 0.7152 * wG + 0.0722 * wB
            wR /= norm; wG /= norm; wB /= norm
        }

        @inline(__always)
        func ss(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
            let t = max(0, min(1, (x - e0) / (e1 - e0)))
            return t * t * (3.0 - 2.0 * t)
        }

        @inline(__always)
        func linearToSrgb(_ x: Float) -> UInt8 {
            let c = max(0, min(1, x))
            let s = c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1.0 / 2.4) - 0.055
            return UInt8(max(0, min(255, Int(s * 255.0 + 0.5))))
        }

        var out = [UInt8](repeating: 255, count: n * 4)
        for i in 0..<n {
            var r = max(0, linR[i] - bp) / (1.0 - bp)
            var g = max(0, linG[i] - bp) / (1.0 - bp)
            var b = max(0, linB[i] - bp) / (1.0 - bp)

            let yp = max(1e-5, 0.2126 * r + 0.7152 * g + 0.0722 * b)
            var lnf = (liftExp - 1.0) * log(yp)
            lnf = max(0, min(log(12.0), lnf))
            lnf *= (1.0 - ss(0.25, 0.70, yp))
            lnf *= ss(0.0002, 0.002, yp)
            let gain = exp(lnf)

            r *= gain * wR
            g *= gain * wG
            b *= gain * wB

            // Highlight knee
            let yo = max(1e-5, 0.2126 * r + 0.7152 * g + 0.0722 * b)
            if yo > 0.80 {
                let yc = 0.80 + 0.20 * tanh((yo - 0.80) / 0.20)
                let ks = yc / yo
                r *= ks; g *= ks; b *= ks
            }

            // Low-luma chroma reliability desaturation
            let yl = max(1e-5, 0.2126 * r + 0.7152 * g + 0.0722 * b)
            let sw = ss(0.0006, 0.008, yp)
            r = yl + (r - yl) * sw
            g = yl + (g - yl) * sw
            b = yl + (b - yl) * sw

            // Cinematic S-curve + subtle split-tone
            let v = sqrt(min(yl, 1.0))
            let v2 = max(0, v + 0.22 * (v * v * (3.0 - 2.0 * v) - v))
            let sc = (v2 * v2) / yl
            r *= sc; g *= sc; b *= sc

            let sh = 1.0 - ss(0, 0.55, v2)
            let hl = ss(0.50, 1.0, v2)
            r *= (1.0 - 0.012 * sh + 0.020 * hl)
            b *= (1.0 + 0.018 * sh - 0.030 * hl)

            let p = i * 4
            out[p] = linearToSrgb(r)
            out[p + 1] = linearToSrgb(g)
            out[p + 2] = linearToSrgb(b)
            out[p + 3] = 255
        }

        let data = Data(out)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                width: width, height: height,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Long Exposure Mean + Light-Trail Accumulator (LongExp.kt)

final class LongExposureAccumulator {
    private let width: Int
    private let height: Int
    private var sumR: [Float]
    private var sumG: [Float]
    private var sumB: [Float]
    private var maxR: [UInt8]
    private var maxG: [UInt8]
    private var maxB: [UInt8]
    private(set) var frameCount: Int = 0

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        let n = width * height
        self.sumR = [Float](repeating: 0, count: n)
        self.sumG = [Float](repeating: 0, count: n)
        self.sumB = [Float](repeating: 0, count: n)
        self.maxR = [UInt8](repeating: 0, count: n)
        self.maxG = [UInt8](repeating: 0, count: n)
        self.maxB = [UInt8](repeating: 0, count: n)
    }

    func addFrame(_ cgImage: CGImage) {
        guard frameCount < 400 else { return }
        let n = width * height
        var rgba = [UInt8](repeating: 0, count: n * 4)
        guard let ctx = CGContext(
            data: &rgba, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        for i in 0..<n {
            let p = i * 4
            let r = rgba[p], g = rgba[p + 1], b = rgba[p + 2]
            sumR[i] += Float(r)
            sumG[i] += Float(g)
            sumB[i] += Float(b)
            if r > maxR[i] { maxR[i] = r }
            if g > maxG[i] { maxG[i] = g }
            if b > maxB[i] { maxB[i] = b }
        }
        frameCount += 1
    }

    func renderCurrent() -> UIImage? {
        guard frameCount > 0 else { return nil }
        let n = width * height
        let invN = 1.0 / Float(frameCount)
        var out = [UInt8](repeating: 255, count: n * 4)

        for i in 0..<n {
            let mr = sumR[i] * invN
            let mg = sumG[i] * invN
            let mb = sumB[i] * invN
            let xr = Float(maxR[i])
            let xg = Float(maxG[i])
            let xb = Float(maxB[i])

            let meanL = 0.299 * mr + 0.587 * mg + 0.114 * mb
            let maxL = 0.299 * xr + 0.587 * xg + 0.114 * xb
            let delta = maxL - meanL
            // Exact LongExp.kt smoothstep blend where (max - mean) in [24, 80]
            let t = max(0, min(1, (delta - 24.0) / 56.0))
            let w = t * t * (3.0 - 2.0 * t)

            let p = i * 4
            out[p] = UInt8(max(0, min(255, Int(mr + (xr - mr) * w + 0.5))))
            out[p + 1] = UInt8(max(0, min(255, Int(mg + (xg - mg) * w + 0.5))))
            out[p + 2] = UInt8(max(0, min(255, Int(mb + (xb - mb) * w + 0.5))))
            out[p + 3] = 255
        }

        let data = Data(out)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                width: width, height: height,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        return UIImage(cgImage: cg)
    }
}
