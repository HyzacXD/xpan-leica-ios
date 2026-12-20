import Foundation
import Darwin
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

    // MARK: - Scene Analyzer (64x64 / 96x96 subsample)

    func analyze(cgImage: CGImage, iso: Float = 100) -> LunaSceneStats {
        let sw = min(64, max(16, cgImage.width))
        let sh = min(64, max(16, cgImage.height))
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

    // MARK: - vDSP-Accelerated Adaptive 17x17x17 Neural 3D-LUT Builder

    /// Evaluates all 4,913 grid points through the 3 -> 24 -> 16 -> 3 residual MLP via Accelerate vDSP_mmul (~10-15x faster!).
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
        let N = dim * dim * dim // 4913
        var rgbIn = [Float](repeating: 0, count: N * 3)
        let inv16: Float = 1.0 / 16.0

        // Stage 1: Adaptive Exposure & Highlight Protection across all 4,913 LUT grid nodes
        var p = 0
        for bi in 0..<dim {
            let b0 = Float(bi) * inv16
            for gi in 0..<dim {
                let g0 = Float(gi) * inv16
                for ri in 0..<dim {
                    let r0 = Float(ri) * inv16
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
                    rgbIn[p] = r
                    rgbIn[p + 1] = g
                    rgbIn[p + 2] = b
                    p += 3
                }
            }
        }

        // Stage 2: Batched vDSP Matrix Multiplications (N x 3) * (3 x 24) -> (N x 24) * (24 x 16) -> (N x 16) * (16 x 3)
        var baseBias1 = [Float](repeating: 0, count: 24)
        for j in 0..<24 {
            baseBias1[j] = b1[j] + c0 * w1[3 * 24 + j] + c1 * w1[4 * 24 + j] + c2 * w1[5 * 24 + j]
        }
        let w1Rgb = Array(w1[0..<72]) // 3 x 24

        var h1 = [Float](repeating: 0, count: N * 24)
        vDSP_mmul(rgbIn, 1, w1Rgb, 1, &h1, 1, vDSP_Length(N), vDSP_Length(24), vDSP_Length(3))
        for row in 0..<N {
            let off = row * 24
            for j in 0..<24 {
                let v = h1[off + j] + baseBias1[j]
                h1[off + j] = v > 0 ? v : 0
            }
        }

        var h2 = [Float](repeating: 0, count: N * 16)
        vDSP_mmul(h1, 1, w2, 1, &h2, 1, vDSP_Length(N), vDSP_Length(16), vDSP_Length(24))
        for row in 0..<N {
            let off = row * 16
            for j in 0..<16 {
                let v = h2[off + j] + b2[j]
                h2[off + j] = v > 0 ? v : 0
            }
        }

        var z = [Float](repeating: 0, count: N * 3)
        vDSP_mmul(h2, 1, w3, 1, &z, 1, vDSP_Length(N), vDSP_Length(3), vDSP_Length(16))

        var out = [Float](repeating: 1.0, count: N * 4)
        for i in 0..<N {
            let s3 = i * 3
            let d4 = i * 4
            out[d4] = max(0, min(1, rgbIn[s3] + fastTanh(z[s3] + b3[0]) * 0.25))
            out[d4 + 1] = max(0, min(1, rgbIn[s3 + 1] + fastTanh(z[s3 + 1] + b3[1]) * 0.25))
            out[d4 + 2] = max(0, min(1, rgbIn[s3 + 2] + fastTanh(z[s3 + 2] + b3[2]) * 0.25))
            out[d4 + 3] = 1.0
        }

        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        return CubePayload(dimension: dim, data: data)
    }
}

// MARK: - Verbatim leica.apk Night Policies & Native raw_fusion::guide (classes11.dex + libm9base.so)

enum LeicaLowLightPolicy {
    /// Exact `LowLightPolicy.dark(iso, postRawBoost, expNs)` verified from classes11.dex bytecode
    /// (`dump_c11_night.txt:1187-1208`: `iso*max(100,boost) >= 80_000 || expNs >= 20_000_000`).
    static func isDarkScene(iso: Float, expSec: Double, postRawBoost: Float = 100.0) -> Bool {
        let expNs = Int64((expSec * 1_000_000_000.0).rounded())
        guard iso > 0, expNs > 0 else { return false }
        let effBoost = max(postRawBoost, 100.0)
        return (Double(iso) * Double(effBoost) >= 80_000.0) || expNs >= 20_000_000
    }

    /// Exact `LowLightPolicy.exposureLimit(zoom)` verified from classes11.dex bytecode
    /// (`dump_c11_night.txt:1254-1269`): telephoto `>= 5x` -> 1/60s (16.67ms), wide `< 5x` -> 1/30s (33.33ms).
    static func shortBracketExposureLimitSec(zoom: Float) -> Double {
        let z = (zoom.isFinite && zoom > 0) ? zoom : 1.0
        return z >= 5.0 ? (1.0 / 60.0) : (1.0 / 30.0)
    }

    /// Exact `RawBurstPolicy.frames(iso, expNs, flashFired)` verified from classes11.dex bytecode
    /// (`dump_c11_night.txt:1628-1670`): `||` and `>=` (longer exposure or higher ISO -> more burst frames, up to 5).
    static func rawBurstFrameCount(iso: Float, expSec: Double, flashFired: Bool) -> Int {
        guard !flashFired, iso > 0, expSec > 0 else { return 1 }
        let expNs = Int64((expSec * 1_000_000_000.0).rounded())
        if iso >= 1200 || expNs >= 30_000_000 { return 5 }
        if iso >= 600  || expNs >= 15_000_000 { return 4 }
        if iso >= 200  || expNs >= 8_000_000  { return 3 }
        if iso >= 100  || expNs >= 4_000_000  { return 2 }
        return 1
    }

    /// EV-product consistency gate for Night bursts (5% strict for AE, 12% when hardware custom shutter is locked).
    /// M4: Missing candidate EXIF exposure/ISO is rejected whenever the anchor has valid EXIF!
    static func withinExposureProductGate(anchorExpSec: Double, anchorISO: Float, candExpSec: Double, candISO: Float, tolerance: Double = 0.05) -> Bool {
        let prodA = anchorExpSec * Double(max(0, anchorISO))
        let prodB = candExpSec * Double(max(0, candISO))
        if prodA > 1e-9 {
            guard prodB > 1e-9 else { return false }
            return abs(prodB / prodA - 1.0) <= tolerance
        }
        return true
    }

    /// Approximate 4x4 block-mean luminance motion guide (`[ceil(W/4) x ceil(H/4)]`) inspired by `raw_fusion::guide`.
    /// Note: CFA reachable via a new DNG-parse path we have not built; guide is a demosaiced-luma approximation. Handles partial edge blocks cleanly.
    static func compute4x4MotionGuide(luma: [Float], width: Int, height: Int, scale: Float = 1.0) -> (guide: [Float], gw: Int, gh: Int) {
        let gw = (width + 3) / 4
        let gh = (height + 3) / 4
        var out = [Float](repeating: 0, count: gw * gh)
        for by in 0..<gh {
            let y0 = by * 4
            let yEnd = min(height, y0 + 4)
            for bx in 0..<gw {
                let x0 = bx * 4
                let xEnd = min(width, x0 + 4)
                var sum: Float = 0
                var cnt = 0
                for y in y0..<yEnd {
                    let row = y * width
                    for x in x0..<xEnd {
                        sum += luma[row + x]
                        cnt += 1
                    }
                }
                out[by * gw + bx] = cnt > 0 ? (scale * sum / Float(cnt)) : 0
            }
        }
        return (out, gw, gh)
    }
}

// MARK: - LUNA Night: leica.apk SoftwareRaw Guide-Weighted Homography Accumulator + Halo-Free Bilateral Night Tone Mapper

/// File-backed `MAP_SHARED` Float32 plane (B4): preserves full 32-bit IEEE float precision (zero Float16 highlight
/// saturation or ulp loss!) while backing large Night accumulator planes on immediately-unlinked, preallocated
/// (`F_PREALLOCATE`) APFS temp files with `MADV_SEQUENTIAL` + `msync(..., MS_ASYNC)` strip writeback so iOS VM
/// flushes and reclaims completed strips cleanly without ever discarding dirty data!
/// Falls back cleanly to heap if temp storage is unavailable (with accumulator resolution cap in `LunaNightAccumulator`).
private final class MmapFloatBuffer {
    private var rawPtr: UnsafeMutableRawPointer?
    private var byteCount: Int = 0
    private(set) var isFileBacked: Bool = false
    private(set) var count: Int = 0

    init(count: Int, allowFileBacking: Bool = true) {
        guard count > 0 else { return }
        let bytes = count * MemoryLayout<Float>.stride
        if allowFileBacking {
            let tempPath = FileManager.default.temporaryDirectory
                .appendingPathComponent("xpan_night_\(UUID().uuidString).f32").path
            let fd = open(tempPath, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            if fd >= 0 {
                // Immediately unlink so APFS auto-reclaims disk space on close/munmap or crash
                _ = unlink(tempPath)
                // Physically reserve storage via F_PREALLOCATE before mmap to guarantee zero SIGBUS on low-disk devices
                var store = fstore_t(
                    fst_flags: UInt32(F_ALLOCATEALL),
                    fst_posmode: F_PEOFPOSMODE,
                    fst_offset: 0,
                    fst_length: off_t(bytes),
                    fst_bytesalloc: 0
                )
                let preallocOK = (fcntl(fd, F_PREALLOCATE, &store) != -1)
                if preallocOK && ftruncate(fd, off_t(bytes)) == 0 {
                    let mapped = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
                    _ = close(fd)
                    if let ptr = mapped, ptr != MAP_FAILED {
                        // Hint XNU VM for streaming strip access so behind-the-cursor clean pages are reclaimed first
                        _ = madvise(ptr, bytes, MADV_SEQUENTIAL)
                        self.rawPtr = ptr
                        self.byteCount = bytes
                        self.isFileBacked = true
                        self.count = count
                        return
                    }
                } else {
                    _ = close(fd)
                }
            }
        }
        // Safe heap fallback if disk space / temp dir unavailable
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
        ptr.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
        self.rawPtr = ptr
        self.byteCount = bytes
        self.isFileBacked = false
        self.count = count
    }

    @inline(__always)
    subscript(index: Int) -> Float {
        get {
            guard let p = rawPtr else { return 0 }
            return p.assumingMemoryBound(to: Float.self)[index]
        }
        set {
            guard let p = rawPtr else { return }
            p.assumingMemoryBound(to: Float.self)[index] = newValue
        }
    }

    /// Base address for bulk access; valid until `release()`.
    var floats: UnsafeMutablePointer<Float>? { rawPtr?.assumingMemoryBound(to: Float.self) }

    /// Schedules asynchronous writeback (`MS_ASYNC`) of completed strip pages to the backing file so XNU VM can
    /// reclaim the resulting clean pages under `MADV_SEQUENTIAL` — POSIX-guaranteed never to discard dirty bytes!
    func adviseStripDone(startIndex: Int, elementCount: Int) {
        guard isFileBacked, let ptr = rawPtr, elementCount > 0 else { return }
        let pageSize = Int(getpagesize())
        guard pageSize > 0 else { return }
        let startByte = startIndex * MemoryLayout<Float>.stride
        let endByte = min(byteCount, (startIndex + elementCount) * MemoryLayout<Float>.stride)
        let alignedStart = (startByte + pageSize - 1) & ~(pageSize - 1)
        let alignedEnd = endByte & ~(pageSize - 1)
        if alignedEnd > alignedStart {
            _ = msync(ptr.advanced(by: alignedStart), alignedEnd - alignedStart, MS_ASYNC)
        }
    }

    func release() {
        guard let ptr = rawPtr else { return }
        if isFileBacked {
            _ = munmap(ptr, byteCount)
        } else {
            ptr.deallocate()
        }
        rawPtr = nil
        byteCount = 0
        count = 0
        isFileBacked = false
    }

    deinit {
        release()
    }
}

final class LunaNightAccumulator {
    private let width: Int
    private let height: Int
    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let linearColorSpace = CGColorSpace(name: CGColorSpace.linearSRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // B4: Full Float32 precision planes backed by preallocated unlinked mmap temp files (zero dirty heap retention!)
    private var accR: MmapFloatBuffer
    private var accG: MmapFloatBuffer
    private var accB: MmapFloatBuffer
    private let accW: MmapFloatBuffer
    private var normalizedInPlace: Bool = false
    // B4: Compact UInt8 perceptual base luma (~6.5 MB vs 26 MB Float) + 4x4 motion guide (~1.6 MB)
    private var baseLuma: [UInt8]?
    private var baseGuide: [Float]?
    private var guideW: Int = 0
    private var guideH: Int = 0
    private var baseCI: CIImage?
    private var baseAlignProxy: CIImage?
    private var baseAlignEV: Float = 0.0
    private var baseIsLinear: Bool = false
    private var baseProbeMean: Float = 64.0
    private var noiseThr: [Float] = [Float](repeating: 20.0, count: 256)
    private var bestSharpness: Float = 0
    private var measuredISO: Float = 1600
    private var measuredExpSec: Double = 0.15

    private(set) var frameCount: Int = 0
    private(set) var rejectedCount: Int = 0
    /// True once `finalize` has cleaned the merged stack with the neural denoiser (false = classic denoiser only).
    private(set) var usedNeuralDenoise: Bool = false

    init(width: Int, height: Int, iso: Float = 1600, exposureSec: Double = 0.15, ciContext: CIContext = ImagePipeline.shared.ciContext) {
        var w = max(64, width)
        var h = max(64, height)
        self.measuredISO = max(100, iso)
        self.measuredExpSec = max(0.01, exposureSec)
        self.ciContext = ciContext
        let n = w * h
        let rBuf = MmapFloatBuffer(count: n)
        let gBuf = MmapFloatBuffer(count: n)
        let bBuf = MmapFloatBuffer(count: n)
        let wBuf = MmapFloatBuffer(count: n)

        // B4: If disk spilling fails (e.g. full device storage) and total pixels exceed 3.0 MP, release the full-size
        // fallback buffers and cap heap-backed Night resolution to <=3.0 MP (~48 MB total across all 4 planes) so
        // even low-storage fallback stays safely below Jetsam limits!
        let allFileBacked = rBuf.isFileBacked && gBuf.isFileBacked && bBuf.isFileBacked && wBuf.isFileBacked
        if !allFileBacked && n > 3_000_000 {
            rBuf.release(); gBuf.release(); bBuf.release(); wBuf.release()
            let scale = sqrt(3_000_000.0 / Double(n))
            w = max(64, Int((Double(w) * scale / 2.0).rounded()) * 2)
            h = max(64, Int((Double(h) * scale / 2.0).rounded()) * 2)
            let cappedN = w * h
            self.width = w
            self.height = h
            self.accR = MmapFloatBuffer(count: cappedN, allowFileBacking: false)
            self.accG = MmapFloatBuffer(count: cappedN, allowFileBacking: false)
            self.accB = MmapFloatBuffer(count: cappedN, allowFileBacking: false)
            self.accW = MmapFloatBuffer(count: cappedN, allowFileBacking: false)
        } else {
            self.width = w
            self.height = h
            self.accR = rBuf
            self.accG = gBuf
            self.accB = bBuf
            self.accW = wBuf
        }
    }

    @inline(__always)
    private static func srgbEOTF(_ x: Float) -> Float {
        let c = max(0.0, x)
        if c <= 0.04045 { return c / 12.92 }
        return pow((c + 0.055) / 1.055, 2.4)
    }

    /// Fast 256x256 float32 linear probe (~1 MB scratch) computing center-70% sharpness and mean perceptual luma
    /// so blurry frames are rejected BEFORE any full-resolution strip rendering (B4).
    private func probeSharpnessAndMean(of ci: CIImage, isLinearInput: Bool) -> (sharp: Float, meanLuma: Float) {
        let pw = 256, ph = 256
        let ext = ci.extent
        guard ext.width > 16, ext.height > 16 else { return (1.0, 64.0) }
        let small = ci
            .transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(pw) / ext.width, y: CGFloat(ph) / ext.height))
        var buf = [Float](repeating: 0, count: pw * ph * 4)
        let renderCS = isLinearInput ? linearColorSpace : srgbColorSpace
        ciContext.render(
            small,
            toBitmap: &buf,
            rowBytes: pw * 4 * MemoryLayout<Float>.stride,
            bounds: CGRect(x: 0, y: 0, width: pw, height: ph),
            format: .RGBAf,
            colorSpace: renderCS
        )
        var luma = [Float](repeating: 0, count: pw * ph)
        var valid = [Bool](repeating: false, count: pw * ph)
        var sumL: Double = 0
        var validCnt = 0
        for i in 0..<(pw * ph) {
            let p = i * 4
            let a = buf[p + 3]
            if a < 0.96 { continue }
            let r = isLinearInput ? max(0.0, buf[p]) : Self.srgbEOTF(buf[p])
            let g = isLinearInput ? max(0.0, buf[p + 1]) : Self.srgbEOTF(buf[p + 1])
            let b = isLinearInput ? max(0.0, buf[p + 2]) : Self.srgbEOTF(buf[p + 2])
            let linY = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let pl = sqrt(max(0.0, min(1.0, linY))) * 255.0
            luma[i] = pl
            valid[i] = true
            sumL += Double(pl)
            validCnt += 1
        }
        let meanL = Float(sumL / Double(max(1, validCnt)))
        // Center-70% 2x2 block gradients suppress high-ISO noise while capturing off-center subjects cleanly
        let x0 = 38, x1 = 218
        let y0 = 38, y1 = 218
        var gradSum: Float = 0
        var gradCnt = 0
        var y = y0
        while y < y1 - 2 {
            var x = x0
            while x < x1 - 2 {
                let p0 = y * pw + x
                let p1 = p0 + 2
                let p2 = (y + 2) * pw + x
                if valid[p0] && valid[p0 + 1] && valid[p1] && valid[p1 + 1] && valid[p2] && valid[p2 + 1] {
                    let l0 = luma[p0] + luma[p0 + 1]
                    let l1 = luma[p1] + luma[p1 + 1]
                    let l2 = luma[p2] + luma[p2 + 1]
                    gradSum += abs(l0 - l1) + abs(l0 - l2)
                    gradCnt += 1
                }
                x += 2
            }
            y += 2
        }
        let sharp = gradCnt > 0 ? (gradSum / Float(gradCnt)) : 1.0
        return (sharp, meanL)
    }

    /// Accepts a cropped CIImage (linear float CIRAWFilter `.nightRaw` with `isLinearInput = true`, or display-referred
    /// sRGB OIS still with `isLinearInput = false`), aligns it via shared-gain photometrically-verified 3x3 Vision
    /// homography + sub-pixel polish (H2), and fuses linear float accumulation directly inside 256-row strips (~15 MB
    /// scratch RAM, zero full-frame per-frame plane allocations — B4!).
    func addFrame(_ ciImage: CIImage, isTripod: Bool, isLinearInput: Bool = false) {
        guard frameCount < 24 else { return }
        let targetRect = CGRect(x: 0, y: 0, width: width, height: height)
        let e = ciImage.extent
        guard e.width > 16, e.height > 16 else { return }

        // Normalize and scale cleanly to accumulator canvas
        let sx = CGFloat(width) / e.width
        let sy = CGFloat(height) / e.height
        let normalized = ciImage
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: targetRect)

        // H2: Compute alignment proxy EV ONCE on anchor frame 0, then apply the EXACT SAME EV lift to every candidate!
        let curProxy: CIImage
        if baseAlignProxy == nil {
            baseAlignEV = ImagePipeline.shared.computeAlignmentProxyEV(for: normalized, isLinearInput: isLinearInput)
            curProxy = ImagePipeline.shared.applyAlignmentProxy(normalized, evLift: baseAlignEV, isLinearInput: isLinearInput)
        } else {
            curProxy = ImagePipeline.shared.applyAlignmentProxy(normalized, evLift: baseAlignEV, isLinearInput: isLinearInput)
        }

        var alignedCI = normalized
        if let refProxy = baseAlignProxy, !isTripod {
            guard let warped = ImagePipeline.shared.alignImageHomography(
                reference: refProxy,
                moving: curProxy,
                movingToWarp: normalized,
                maxCornerShiftFraction: 0.085,
                refineSubPixel: true,
                maxAcceptedMAD: 18.0,
                iso: measuredISO
            ) else {
                rejectedCount += 1
                return
            }
            alignedCI = warped
        }

        // B4: Fast 256x256 sharpness + exposure probe BEFORE full-res strip rendering
        let probe = probeSharpnessAndMean(of: alignedCI, isLinearInput: isLinearInput)
        let sharp = probe.sharp
        if frameCount == 0 {
            bestSharpness = max(sharp, 1e-4)
        } else {
            bestSharpness = max(bestSharpness, sharp)
        }
        let q = sharp / max(bestSharpness, 1e-4)
        if frameCount > 1 && q < 0.68 {
            rejectedCount += 1
            return
        }
        let qClamped = min(1.0, q)
        let q2 = qClamped * qClamped
        let fw = q2 * q2

        let n = width * height
        let gw = (width + 3) / 4
        let gh = (height + 3) / 4
        // Strip height MUST be a multiple of 4 so 4x4 motion guide blocks never straddle strip boundaries!
        let stripH = 256
        let renderCS = isLinearInput ? linearColorSpace : srgbColorSpace
        var stripBuf = [Float](repeating: 0, count: width * stripH * 4)
        var stripLuma = [Float](repeating: 0, count: width * stripH)

        if baseLuma == nil {
            baseCI = normalized
            baseAlignProxy = curProxy
            baseIsLinear = isLinearInput
            baseProbeMean = max(probe.meanLuma, 1.0)
            var bLuma = [UInt8](repeating: 0, count: n)
            var bGuide = [Float](repeating: 0, count: gw * gh)

            var yTop = 0
            while yTop < height {
                autoreleasepool {
                    let rowCount = min(stripH, height - yTop)
                    let ciMinY = height - (yTop + rowCount)
                    let bandRect = CGRect(x: 0, y: ciMinY, width: width, height: rowCount)
                    ciContext.render(
                        alignedCI,
                        toBitmap: &stripBuf,
                        rowBytes: width * 4 * MemoryLayout<Float>.stride,
                        bounds: bandRect,
                        format: .RGBAf,
                        colorSpace: renderCS
                    )
                    let count = width * rowCount
                    let dstBase = yTop * width
                    for i in 0..<count {
                        let p = i * 4
                        let r = isLinearInput ? max(0.0, stripBuf[p]) : Self.srgbEOTF(stripBuf[p])
                        let g = isLinearInput ? max(0.0, stripBuf[p + 1]) : Self.srgbEOTF(stripBuf[p + 1])
                        let b = isLinearInput ? max(0.0, stripBuf[p + 2]) : Self.srgbEOTF(stripBuf[p + 2])
                        let d = dstBase + i
                        accR[d] = r * fw
                        accG[d] = g * fw
                        accB[d] = b * fw
                        accW[d] = fw
                        let linY = 0.2126 * r + 0.7152 * g + 0.0722 * b
                        let pl = sqrt(max(0.0, min(1.0, linY))) * 255.0
                        stripLuma[i] = pl
                        bLuma[d] = UInt8(max(0, min(255, Int(pl + 0.5))))
                    }
                    // Populate this strip's 4x4 block-mean motion guide rows
                    let stripGH = (rowCount + 3) / 4
                    let blockYBase = yTop >> 2
                    for sby in 0..<stripGH {
                        let y0 = sby * 4
                        let yEnd = min(rowCount, y0 + 4)
                        let gRow = (blockYBase + sby) * gw
                        for bx in 0..<gw {
                            let x0 = bx * 4
                            let xEnd = min(width, x0 + 4)
                            var sum: Float = 0
                            var cnt = 0
                            for ry in y0..<yEnd {
                                let row = ry * width
                                for rx in x0..<xEnd {
                                    sum += stripLuma[row + rx]
                                    cnt += 1
                                }
                            }
                            bGuide[gRow + bx] = cnt > 0 ? (sum / Float(cnt)) : 0
                        }
                    }
                    accR.adviseStripDone(startIndex: dstBase, elementCount: count)
                    accG.adviseStripDone(startIndex: dstBase, elementCount: count)
                    accB.adviseStripDone(startIndex: dstBase, elementCount: count)
                    accW.adviseStripDone(startIndex: dstBase, elementCount: count)
                }
                yTop += stripH
            }

            // Estimate Immerkær noise sigma directly on compact UInt8 base luma
            let sigma = estimateNoiseSigma(bLuma, w: width, h: height)
            for lv in 0..<256 {
                noiseThr[lv] = max(18.0, 5.2 * sigma * sqrt(1.0 + Float(lv) / 40.0))
            }
            baseLuma = bLuma
            baseGuide = bGuide
            guideW = gw
            guideH = gh
            frameCount = 1
            return
        }

        // Global linear exposure ratio against anchor frame 0
        let globalRatio = baseProbeMean / max(probe.meanLuma, 1.0)
        var globalEs = pow(max(0.5, min(2.0, globalRatio)), 2.0)
        globalEs = max(0.72, min(1.38, globalEs))
        if abs(globalEs - 1.0) < 0.025 { globalEs = 1.0 }
        let globalEsG = sqrt(globalEs)

        guard let base = baseLuma, let refGuide = baseGuide else { return }
        var stripMovGuide = [Float](repeating: 0, count: gw * (stripH / 4))

        var yTop = 0
        while yTop < height {
            autoreleasepool {
                let rowCount = min(stripH, height - yTop)
                let ciMinY = height - (yTop + rowCount)
                let bandRect = CGRect(x: 0, y: ciMinY, width: width, height: rowCount)
                ciContext.render(
                    alignedCI,
                    toBitmap: &stripBuf,
                    rowBytes: width * 4 * MemoryLayout<Float>.stride,
                    bounds: bandRect,
                    format: .RGBAf,
                    colorSpace: renderCS
                )
                let count = width * rowCount
                let dstBase = yTop * width

                // Linearize strip in-place + gather static-inlier per-band flicker stats (M4 rolling-shutter AC banding!)
                var sumBaseBand: Double = 0
                var sumCurBand: Double = 0
                var bandInlierCnt = 0
                for i in 0..<count {
                    let p = i * 4
                    let a = stripBuf[p + 3]
                    if a < 0.96 {
                        stripLuma[i] = 0
                        continue
                    }
                    let r = isLinearInput ? max(0.0, stripBuf[p]) : Self.srgbEOTF(stripBuf[p])
                    let g = isLinearInput ? max(0.0, stripBuf[p + 1]) : Self.srgbEOTF(stripBuf[p + 1])
                    let b = isLinearInput ? max(0.0, stripBuf[p + 2]) : Self.srgbEOTF(stripBuf[p + 2])
                    stripBuf[p] = r
                    stripBuf[p + 1] = g
                    stripBuf[p + 2] = b
                    let linY = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let pl = sqrt(max(0.0, min(1.0, linY))) * 255.0
                    stripLuma[i] = pl

                    let bL = Float(base[dstBase + i])
                    if bL > 10.0 && bL < 240.0 && abs(pl * globalEsG - bL) < 28.0 {
                        sumBaseBand += Double(bL)
                        sumCurBand += Double(pl)
                        bandInlierCnt += 1
                    }
                }

                // Per-band exposure refinement (tightly bounded around globalEs to suppress 50/60Hz rolling-shutter flicker
                // without being biased by moving cars/people in this band!)
                var bandEs = globalEs
                if bandInlierCnt >= width * 16 && sumCurBand > 1.0 {
                    let bandRatio = Float(sumBaseBand / sumCurBand)
                    let candidateEs = bandRatio * bandRatio
                    let lo = max(0.72, globalEs * 0.85)
                    let hi = min(1.38, globalEs * 1.18)
                    bandEs = max(lo, min(hi, candidateEs))
                    if abs(bandEs - 1.0) < 0.025 { bandEs = 1.0 }
                }
                let bandEsG = sqrt(bandEs)
                if abs(bandEsG - 1.0) > 1e-4 {
                    for i in 0..<count { stripLuma[i] *= bandEsG }
                }

                // Compute 4x4 block means for this strip (~20 KB scratch!)
                let stripGH = (rowCount + 3) / 4
                for sby in 0..<stripGH {
                    let y0 = sby * 4
                    let yEnd = min(rowCount, y0 + 4)
                    let sgRow = sby * gw
                    for bx in 0..<gw {
                        let x0 = bx * 4
                        let xEnd = min(width, x0 + 4)
                        var sum: Float = 0
                        var cnt = 0
                        for ry in y0..<yEnd {
                            let row = ry * width
                            for rx in x0..<xEnd {
                                sum += stripLuma[row + rx]
                                cnt += 1
                            }
                        }
                        stripMovGuide[sgRow + bx] = cnt > 0 ? (sum / Float(cnt)) : 0
                    }
                }

                // Accumulate motion-weighted linear RGB directly into full-frame accumulators
                let blockYBase = yTop >> 2
                for ry in 0..<rowCount {
                    let sRow = ry * width
                    let dRow = (yTop + ry) * width
                    let sgRow = (ry >> 2) * gw
                    let rgRow = (blockYBase + (ry >> 2)) * guideW
                    for x in 0..<width {
                        let si = sRow + x
                        let p = si * 4
                        if stripBuf[p + 3] < 0.96 { continue }
                        let di = dRow + x
                        let l = stripLuma[si]
                        let bv = Int(base[di])
                        let bx = x >> 2
                        let blockDiff = abs(stripMovGuide[sgRow + bx] - refGuide[rgRow + bx])
                        let pixDiff = abs(l - Float(bv))
                        let effDiff = max(pixDiff, blockDiff * 1.35) / noiseThr[bv]
                        let d2 = effDiff * effDiff
                        let wt = fw / (1.0 + d2 * d2)
                        accR[di] += stripBuf[p] * bandEs * wt
                        accG[di] += stripBuf[p + 1] * bandEs * wt
                        accB[di] += stripBuf[p + 2] * bandEs * wt
                        accW[di] += wt
                    }
                }
                accR.adviseStripDone(startIndex: dstBase, elementCount: count)
                accG.adviseStripDone(startIndex: dstBase, elementCount: count)
                accB.adviseStripDone(startIndex: dstBase, elementCount: count)
                accW.adviseStripDone(startIndex: dstBase, elementCount: count)
            }
            yTop += stripH
        }
        frameCount += 1
    }

    private func estimateNoiseSigma(_ luma: [UInt8], w: Int, h: Int) -> Float {
        guard w >= 8, h >= 8 else { return 3.5 }
        var sum: Double = 0
        var cnt = 0
        var y = 1
        while y < h - 1 {
            var x = 1
            while x < w - 1 {
                let i = y * w + x
                let v = Float(luma[i - w - 1]) - 2 * Float(luma[i - w]) + Float(luma[i - w + 1])
                      - 2 * Float(luma[i - 1]) + 4 * Float(luma[i]) - 2 * Float(luma[i + 1])
                      + Float(luma[i + w - 1]) - 2 * Float(luma[i + w]) + Float(luma[i + w + 1])
                let a = abs(v)
                if a < 90.0 {
                    sum += Double(a)
                    cnt += 1
                }
                x += 3
            }
            y += 3
        }
        guard cnt > 0 else { return 3.5 }
        let sigma = Float(sqrt(Double.pi / 2.0) * sum / (6.0 * Double(cnt)))
        return max(2.0, min(10.0, sigma))
    }

    /// Neural denoise of the merged linear stack, using the weight plane as a per-pixel noise guide. On success the
    /// accumulators hold normalised, clean linear RGB; on any failure they are left exactly as they were.
    private func neuralDenoiseMergedStack(amount: Float) -> Bool {
        let n = width * height
        guard amount > 0.01, !normalizedInPlace,
              let r = accR.floats, let g = accG.floats, let b = accB.floats, let w = accW.floats else { return false }
        let outR = MmapFloatBuffer(count: n)
        let outG = MmapFloatBuffer(count: n)
        let outB = MmapFloatBuffer(count: n)
        // Same memory rule as init: never hold full-size planes on the heap if the disk filled up meanwhile
        let allFileBacked = outR.isFileBacked && outG.isFileBacked && outB.isFileBacked
        guard allFileBacked || n <= 3_000_000 else { return false }
        guard let dr = outR.floats, let dg = outG.floats, let db = outB.floats else { return false }
        let ok = IroNightNeuralDenoiser.shared.denoise(
            IroNightDenoiseCore.Source(
                r: UnsafePointer(r), g: UnsafePointer(g), b: UnsafePointer(b), w: UnsafePointer(w),
                width: width, height: height
            ),
            into: IroNightDenoiseCore.Destination(r: dr, g: dg, b: db),
            amount: amount
        )
        guard ok else { return false }
        accR.release(); accG.release(); accB.release()
        accR = outR
        accG = outG
        accB = outB
        normalizedInPlace = true
        return true
    }

    /// True LUNA Night local-bilateral linear tone-mapping (ported faithfully from LunaNight.kt):
    /// Normalizes `accR/G/B` IN PLACE (saving ~104 MB vs separate `linR/G/B/Y` planes — B4!) and writes directly
    /// into a single zero-copy CGDataProvider output buffer!
    ///
    /// `neuralDenoise` (0...1) is the AI denoise amount, applied first while the data is still linear; 0 disables it.
    func finalize(neuralDenoise: Float = 0) -> UIImage? {
        guard frameCount > 0, accR.count == width * height else { return nil }
        // B4: Release registration/guide buffers immediately before tone-mapping
        baseLuma = nil
        baseGuide = nil
        baseCI = nil
        baseAlignProxy = nil

        // Must stay ahead of the histogram, white balance and tone curve below: they all read the cleaned planes
        usedNeuralDenoise = neuralDenoiseMergedStack(amount: neuralDenoise)

        let n = width * height
        let HB = 2048
        var histY = [Int](repeating: 0, count: HB)
        var histR = [Int](repeating: 0, count: HB)
        var histG = [Int](repeating: 0, count: HB)
        var histB = [Int](repeating: 0, count: HB)
        var sumR: Double = 0, sumG: Double = 0, sumB: Double = 0
        var wbCnt = 0

        let hbScale = Float(HB - 1)
        let hasWeights = !normalizedInPlace && accW.count == n
        for i in 0..<n {
            let invW: Float = hasWeights ? (1.0 / max(accW[i], 1e-5)) : 1.0
            let r = accR[i] * invW
            let g = accG[i] * invW
            let b = accB[i] * invW
            if hasWeights {
                accR[i] = r
                accG[i] = g
                accB[i] = b
            }
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            histY[max(0, min(HB - 1, Int(sqrt(max(0, min(1, y))) * hbScale)))] += 1
            histR[max(0, min(HB - 1, Int(sqrt(max(0, min(1, r))) * hbScale)))] += 1
            histG[max(0, min(HB - 1, Int(sqrt(max(0, min(1, g))) * hbScale)))] += 1
            histB[max(0, min(HB - 1, Int(sqrt(max(0, min(1, b))) * hbScale)))] += 1
            if y > 0.04 && y < 0.60 {
                sumR += Double(r); sumG += Double(g); sumB += Double(b)
                wbCnt += 1
            }
        }
        // B4: Immediately unmap & free weight plane before allocating output buffer!
        normalizedInPlace = true
        accW.release()

        func histPct(_ hist: [Int], _ p: Float) -> Float {
            let target = Int(Float(n) * p)
            var c = 0
            for i in 0..<HB {
                c += hist[i]
                if c >= target {
                    let s = Float(i) / hbScale
                    return s * s
                }
            }
            return 1.0
        }

        // Luminance-anchored per-channel black points prevent premature R/B clipping from leaving a green floor in dark corners
        let bp = min(histPct(histY, 0.002) * 0.85, 0.005)
        let rawBpR = min(histPct(histR, 0.002) * 0.9, 0.006)
        let rawBpG = min(histPct(histG, 0.002) * 0.9, 0.006)
        let rawBpB = min(histPct(histB, 0.002) * 0.9, 0.006)
        let bpR = bp + (rawBpR - bp) * 0.45
        let bpB = bp + (rawBpB - bp) * 0.45
        let bpG = max(bp + (rawBpG - bp) * 0.55, min(bpR, bpB))
        let invR = 1.0 / max(1e-4, 1.0 - bpR)
        let invG = 1.0 / max(1e-4, 1.0 - bpG)
        let invB = 1.0 / max(1e-4, 1.0 - bpB)

        let invBp = 1.0 / max(1e-4, 1.0 - bp)
        let medY = max((histPct(histY, 0.50) - bp) * invBp, 1e-4)

        // Adaptive night exposure lift: genuinely lift dark/dim scenes cleanly while anchoring deep night blacks!
        let p20 = max((histPct(histY, 0.20) - bp) * invBp, 1e-4)
        let targetKey: Float = 0.175
        let baseExp: Float = medY < targetKey ? max(0.42, min(0.92, log(targetKey) / log(medY))) : 0.92
        let shadowExtra: Float = p20 < 0.045 ? max(0.0, min(0.18, (0.045 - p20) * 4.2)) : 0.0
        let aExp: Float = max(0.38, baseExp - shadowExtra)

        // Partial grey-world WB (25% pull toward neutral)
        var wR: Float = 1.0, wG: Float = 1.0, wB: Float = 1.0
        if wbCnt > n / 50 && sumR > 0 && sumB > 0 {
            let mr = Float(sumR / Double(wbCnt))
            let mg = Float(sumG / Double(wbCnt))
            let mb = Float(sumB / Double(wbCnt))
            wR = max(0.85, min(1.18, pow(mg / max(mr, 1e-4), 0.25)))
            wB = max(0.85, min(1.18, pow(mg / max(mb, 1e-4), 0.25)))
            let norm = 0.2126 * wR + 0.7152 * wG + 0.0722 * wB
            wR /= norm; wG /= norm; wB /= norm
        }

        // Local-bilateral illumination base layer on 8x8 grid (reads normalized accR/G/B directly — zero linY allocation!)
        let gw = max(1, width / 8)
        let gh = max(1, height / 8)
        let ln2: Float = 0.6931472
        var grid = [Float](repeating: 0, count: gw * gh)
        var gm = [Float](repeating: 0, count: gw * gh)

        for gy in 0..<gh {
            for gx in 0..<gw {
                var mn = Float.greatestFiniteMagnitude
                var tot: Float = 0
                for sy in 0...1 {
                    for sx in 0...1 {
                        var s: Float = 0
                        for j in 0..<4 {
                            let row = min(gy * 8 + sy * 4 + j, height - 1) * width + gx * 8 + sx * 4
                            for i in 0..<4 {
                                let idx = min(row + i, n - 1)
                                s += 0.2126 * accR[idx] + 0.7152 * accG[idx] + 0.0722 * accB[idx]
                            }
                        }
                        let m = s * (1.0 / 16.0)
                        tot += m
                        if m < mn { mn = m }
                    }
                }
                let yb = max(0, mn - bp) * invBp
                grid[gy * gw + gx] = log(max(yb, 1e-4)) / ln2
                gm[gy * gw + gx] = log(max(max(0, tot * 0.25 - bp) * invBp, 1e-4)) / ln2
            }
        }

        // Sparse bilateral smooth on the 1/8th grid (radius 4)
        let rr = 4
        let side = 2 * rr + 1
        let spat: [Float] = (0..<(side * side)).map { k in
            let dy = Float(k / side - rr)
            let dx = Float(k % side - rr)
            return exp(-(dx * dx + dy * dy) / (2.0 * 3.0 * 3.0))
        }
        var smooth = [Float](repeating: 0, count: gw * gh)
        for gy in 0..<gh {
            for gx in 0..<gw {
                let cv = grid[gy * gw + gx]
                var s: Float = 0, ws: Float = 0
                for dy in -rr...rr {
                    let yy = max(0, min(gh - 1, gy + dy))
                    for dx in -rr...rr {
                        let xx = max(0, min(gw - 1, gx + dx))
                        let v = grid[yy * gw + xx]
                        let d = v - cv
                        let wg = spat[(dy + rr) * side + (dx + rr)] * exp(-(d * d) / (2.0 * 0.9 * 0.9))
                        s += v * wg
                        ws += wg
                    }
                }
                smooth[gy * gw + gx] = min(0, s / max(ws, 1e-5))
            }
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

        let lnA1 = (aExp - 1.0) * ln2
        let lnKappa = log(Float(1.25))
        let outByteCount = n * 4
        let outRawPtr = UnsafeMutableRawPointer.allocate(byteCount: outByteCount, alignment: 16)
        let outBytes = outRawPtr.bindMemory(to: UInt8.self, capacity: outByteCount)

        for y in 0..<height {
            let gyf = max(0, min(Float(gh - 1), (Float(y) + 0.5) / 8.0 - 0.5))
            let gy0 = Int(gyf)
            let gy1 = min(gy0 + 1, gh - 1)
            let fy = gyf - Float(gy0)
            let rowA = gy0 * gw
            let rowB = gy1 * gw

            for x in 0..<width {
                let i = y * width + x
                var r = max(0, accR[i] - bpR) * invR
                var g = max(0, accG[i] - bpG) * invG
                var b = max(0, accB[i] - bpB) * invB

                let yp = max(1e-5, 0.2126 * r + 0.7152 * g + 0.0722 * b)
                let lnyp = log(max(yp, 1e-4))
                let ly = lnyp / ln2

                let gxf = max(0, min(Float(gw - 1), (Float(x) + 0.5) / 8.0 - 0.5))
                let gx0 = Int(gxf)
                let gx1 = min(gx0 + 1, gw - 1)
                let fx = gxf - Float(gx0)

                let ia = rowA + gx0, ib = rowA + gx1, ic = rowB + gx0, id = rowB + gx1
                let q0 = (1 - fx) * (1 - fy) * (exp(-pow(ly - gm[ia], 2) / 1.125) + 0.002)
                let q1 = fx * (1 - fy) * (exp(-pow(ly - gm[ib], 2) / 1.125) + 0.002)
                let q2 = (1 - fx) * fy * (exp(-pow(ly - gm[ic], 2) / 1.125) + 0.002)
                let q3 = fx * fy * (exp(-pow(ly - gm[id], 2) / 1.125) + 0.002)
                let bb = (smooth[ia] * q0 + smooth[ib] * q1 + smooth[ic] * q2 + smooth[id] * q3) / (q0 + q1 + q2 + q3)

                var lnf = lnA1 * bb
                let cap = lnKappa + (aExp - 1.0) * lnyp
                if lnf > cap { lnf = cap }
                if lnf < 0 { lnf = 0 }
                lnf *= (1.0 - ss(0.25, 0.70, yp))
                lnf *= ss(0.0002, 0.002, yp)
                if lnf > 0 {
                    let gain = exp(min(lnf, log(8.0)))
                    r *= gain; g *= gain; b *= gain
                }

                r *= wR; g *= wG; b *= wB

                // Soft highlight knee (protects neon signs & streetlights)
                var yo = max(1e-5, 0.2126 * r + 0.7152 * g + 0.0722 * b)
                if yo > 0.80 {
                    let yc = 0.80 + 0.20 * tanh((yo - 0.80) / 0.20)
                    let ks = yc / yo
                    r *= ks; g *= ks; b *= ks
                    yo = yc
                }

                // Low-luma chroma reliability desaturation (keeps deep blacks & dark corners clean & neutral)
                let sw = ss(0.0008, 0.014, yp)
                if sw < 1.0 {
                    r = yo + (r - yo) * sw
                    g = yo + (g - yo) * sw
                    b = yo + (b - yo) * sw
                }

                // Cinematic S-curve + subtle highlight warmth / shadow coolness
                let yl = max(1e-5, 0.2126 * r + 0.7152 * g + 0.0722 * b)
                let v = sqrt(min(yl, 1.0))
                let v2 = max(0, v + 0.20 * (v * v * (3.0 - 2.0 * v) - v))
                let sc = (v2 * v2) / yl
                r *= sc; g *= sc; b *= sc

                let sh = 1.0 - ss(0, 0.55, v2)
                let hl = ss(0.50, 1.0, v2)
                r *= (1.0 - 0.010 * sh + 0.016 * hl)
                b *= (1.0 + 0.014 * sh - 0.022 * hl)

                let p = i * 4
                outBytes[p] = linearToSrgb(r)
                outBytes[p + 1] = linearToSrgb(g)
                outBytes[p + 2] = linearToSrgb(b)
                outBytes[p + 3] = 255
            }
        }

        // B4: Immediately unmap all remaining Night float32 planes before wrapping output CGImage!
        accR.release()
        accG.release()
        accB.release()

        // Zero-copy CGDataProvider takes ownership of `outRawPtr`
        guard let provider = CGDataProvider(
            dataInfo: outRawPtr,
            data: outRawPtr,
            size: outByteCount,
            releaseData: { info, _, _ in info?.deallocate() }
        ) else {
            outRawPtr.deallocate()
            return nil
        }
        guard let cg = CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        ) else { return nil }
        let stacked = UIImage(cgImage: cg)
        // SOTA 6-pass Metal GPU denoiser (Variance-Stabilized Patch NLM + 3-Scale À-Trous BayesShrink Wavelet +
        // Luma-Guided Chroma Pyramid + Adaptive Dark-Corner Green-Cast Neutralizer). After the neural denoiser only
        // the corner-cast neutralizer runs: smoothing already-clean data again costs detail.
        return IroSotaDenoiser.shared.denoise(
            image: stacked,
            profile: IroSotaDenoiser.Profile(
                iso: measuredISO,
                frameCount: frameCount,
                isLongExposure: false,
                preservePinpointStars: false,
                strength: 1.05,
                castCorrectionOnly: usedNeuralDenoise
            )
        )
    }

    /// Blends an optional short-exposure sRGB JPEG highlight anchor (linearized via exact sRGB EOTF) into bright
    /// specular areas (`> 0.72` linear) so streetlights and neon signs keep detail instead of clipping white.
    /// H6: Matches candidate proxy mean directly to `baseAlignProxy` so -2 EV brackets align reliably handheld.
    /// B4: Streams in 256-row strips (~12 MB scratch, zero full-frame planes allocation).
    func mergeHighlightAnchor(_ highlightCI: CIImage, isTripod: Bool) {
        guard frameCount > 0, let ref = baseAlignProxy ?? baseCI else { return }
        let targetRect = CGRect(x: 0, y: 0, width: width, height: height)
        let e = highlightCI.extent
        guard e.width > 16, e.height > 16 else { return }
        let normalized = highlightCI
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(width) / e.width, y: CGFloat(height) / e.height))
            .cropped(to: targetRect)

        let aligned: CIImage
        if !isTripod {
            // H6: Thread the base anchor's exact linear/sRGB flag (`baseIsLinear`) into both brightness probing
            // and highlight-rolloff matching so -2 EV sRGB highlight anchors align reliably onto linear RAW or sRGB bases!
            let matchEV = ImagePipeline.shared.computeExposureMatchEV(
                reference: ref,
                refIsLinear: baseIsLinear,
                candidate: normalized,
                candIsLinear: false
            )
            let refHadRolloff = baseIsLinear || baseAlignEV > 0.5
            let movProxy = ImagePipeline.shared.applyAlignmentProxy(
                normalized,
                evLift: matchEV,
                isLinearInput: false,
                applyHighlightRolloff: refHadRolloff || matchEV > 0.5
            )
            guard let warped = ImagePipeline.shared.alignImageHomography(
                reference: ref,
                moving: movProxy,
                movingToWarp: normalized,
                maxCornerShiftFraction: 0.085,
                refineSubPixel: true,
                maxAcceptedMAD: 20.0,
                iso: measuredISO,
                minInlierFrac: 0.65
            ) else {
                // Never blend an unaligned highlight anchor (prevents double-image streetlight ghosting!)
                return
            }
            aligned = warped
        } else {
            aligned = normalized
        }

        // B4: Stream highlight blend directly in 256-row strips (sRGB JPEG -> exact sRGB EOTF into linear light)
        let stripH = 256
        var stripBuf = [Float](repeating: 0, count: width * stripH * 4)
        var yTop = 0
        while yTop < height {
            autoreleasepool {
                let rowCount = min(stripH, height - yTop)
                let ciMinY = height - (yTop + rowCount)
                let bandRect = CGRect(x: 0, y: ciMinY, width: width, height: rowCount)
                ciContext.render(
                    aligned,
                    toBitmap: &stripBuf,
                    rowBytes: width * 4 * MemoryLayout<Float>.stride,
                    bounds: bandRect,
                    format: .RGBAf,
                    colorSpace: srgbColorSpace
                )
                let count = width * rowCount
                let dstBase = yTop * width
                for i in 0..<count {
                    let p = i * 4
                    if stripBuf[p + 3] < 0.96 { continue }
                    let di = dstBase + i
                    let wCur = accW[di]
                    let invW = 1.0 / max(wCur, 1e-5)
                    let curY = 0.2126 * (accR[di] * invW) + 0.7152 * (accG[di] * invW) + 0.0722 * (accB[di] * invW)
                    if curY > 0.72 {
                        let hr = Self.srgbEOTF(stripBuf[p])
                        let hg = Self.srgbEOTF(stripBuf[p + 1])
                        let hb = Self.srgbEOTF(stripBuf[p + 2])
                        let hBlend = min(0.70, (curY - 0.72) / 0.28)
                        let extraW = wCur * hBlend * 1.25
                        accR[di] += hr * extraW
                        accG[di] += hg * extraW
                        accB[di] += hb * extraW
                        accW[di] = wCur + extraW
                    }
                }
                accR.adviseStripDone(startIndex: dstBase, elementCount: count)
                accG.adviseStripDone(startIndex: dstBase, elementCount: count)
                accB.adviseStripDone(startIndex: dstBase, elementCount: count)
                accW.adviseStripDone(startIndex: dstBase, elementCount: count)
            }
            yTop += stripH
        }
    }

    /// Computes a fast center-70% sharpness score on a perceptual sRGB image (using linear-safe float proxy when
    /// `isLinearInput == true`, M3) so the sharpest burst frame becomes the alignment anchor!
    static func sharpnessScore(of ciImage: CIImage, isLinearInput: Bool = false, ciContext: CIContext = ImagePipeline.shared.ciContext) -> Float {
        let e = ciImage.extent
        guard e.width > 16, e.height > 16 else { return 0 }
        let src = isLinearInput ? ImagePipeline.shared.makePerceptualAlignmentProxy(ciImage, isLinearInput: true) : ciImage
        let se = src.extent
        let sw = 240, sh = 240
        let small = src
            .transformed(by: CGAffineTransform(translationX: -se.origin.x, y: -se.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / se.width, y: CGFloat(sh) / se.height))
        var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
        ciContext.render(small, toBitmap: &rgba, rowBytes: sw * 4, bounds: CGRect(x: 0, y: 0, width: sw, height: sh), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        var sum: Float = 0
        var cnt = 0
        var y = 36
        while y < 204 {
            var x = 36
            while x < 204 {
                let p = (y * sw + x) * 4
                let g0 = Float(rgba[p + 1])
                let gx = Float(rgba[p + 5])
                let gy = Float(rgba[((y + 1) * sw + x) * 4 + 1])
                sum += abs(g0 - gx) + abs(g0 - gy)
                cnt += 1
                x += 2
            }
            y += 2
        }
        return cnt > 0 ? sum / Float(cnt) : 0
    }
}

// MARK: - Verbatim leica.apk Ambilight XML Config & 6-Mode Long Exposure Engine (ambilight_parameter.xml + AmbilightModule)

struct AmbilightSceneConfig {
    let sceneMode: Int
    let motionThreshold: Float // pp_param_0 (default 0.1)
    let maxWidth: Int          // pp_param_1
    let maxHeight: Int         // pp_param_2
    let blockSize: Int         // pp_param_3 (32, or 64 for Moving Crowd)
    let temporalBlur: Bool     // pp_param_4 (1 for Silky Water)
    let livePreviewUpdate: Bool // pp_param_5
    let gainR: Float           // pp_param_6
    let gainG: Float           // pp_param_7
    let gainB: Float           // pp_param_8
}

final class AmbilightParameterLoader {
    static let shared = AmbilightParameterLoader()
    private var configs: [Int: AmbilightSceneConfig] = [:]

    private init() {
        loadBundledXML()
    }

    func config(for mode: LongExposureMode) -> AmbilightSceneConfig {
        // Explicit mapping (C-L2): starrySky (engine 5, no XML row) shares Star Track config[3] (4012x3008, block 32),
        // NEVER min(4, 5) == 4 (Moving Crowd 2006x1504, block 64)!
        let engineIdx = (mode == .starrySky) ? 3 : mode.rawValue
        if let cfg = configs[engineIdx] { return cfg }
        // Exact apollo ambilight_parameter.xml defaults
        switch mode {
        case .neonTrails:
            return AmbilightSceneConfig(sceneMode: 0, motionThreshold: 0.1, maxWidth: 2006, maxHeight: 1504, blockSize: 32, temporalBlur: false, livePreviewUpdate: true, gainR: 1.2, gainG: 1.1, gainB: 0.9)
        case .silkyWater:
            return AmbilightSceneConfig(sceneMode: 1, motionThreshold: 0.1, maxWidth: 3008, maxHeight: 2256, blockSize: 32, temporalBlur: true, livePreviewUpdate: true, gainR: 1.1, gainG: 1.1, gainB: 0.9)
        case .lightPainting:
            return AmbilightSceneConfig(sceneMode: 2, motionThreshold: 0.1, maxWidth: 4012, maxHeight: 3008, blockSize: 32, temporalBlur: false, livePreviewUpdate: false, gainR: 1.2, gainG: 1.1, gainB: 0.9)
        case .starTrails, .starrySky:
            return AmbilightSceneConfig(sceneMode: 3, motionThreshold: 0.1, maxWidth: 4012, maxHeight: 3008, blockSize: 32, temporalBlur: false, livePreviewUpdate: false, gainR: 1.2, gainG: 1.1, gainB: 0.9)
        case .movingCrowd:
            return AmbilightSceneConfig(sceneMode: 4, motionThreshold: 0.1, maxWidth: 2006, maxHeight: 1504, blockSize: 64, temporalBlur: false, livePreviewUpdate: false, gainR: 1.2, gainG: 1.1, gainB: 0.9)
        }
    }

    private final class AmbilightXMLDelegate: NSObject, XMLParserDelegate {
        var parsed: [Int: AmbilightSceneConfig] = [:]
        private var currentSceneId: Int? = nil
        private var currentTag: String = ""
        private var currentText: String = ""
        private var values: [String: Float] = [:]

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            if elementName == "sceneMode", let rawId = attributeDict["sceneMode"], let id = Int(rawId.trimmingCharacters(in: .whitespaces)) {
                currentSceneId = id
                values.removeAll()
            } else if currentSceneId != nil && elementName.hasPrefix("pp_param_") {
                currentTag = elementName
                currentText = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if !currentTag.isEmpty {
                currentText += string
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == currentTag && !currentTag.isEmpty {
                var trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasSuffix("f") || trimmed.hasSuffix("F") {
                    trimmed.removeLast()
                }
                if let val = Float(trimmed) {
                    values[currentTag] = val
                }
                currentTag = ""
                currentText = ""
            } else if elementName == "sceneMode", let sid = currentSceneId {
                parsed[sid] = AmbilightSceneConfig(
                    sceneMode: sid,
                    motionThreshold: values["pp_param_0"] ?? 0.1,
                    maxWidth: Int(values["pp_param_1"] ?? 2006),
                    maxHeight: Int(values["pp_param_2"] ?? 1504),
                    blockSize: max(16, Int(values["pp_param_3"] ?? 32)),
                    temporalBlur: Int(values["pp_param_4"] ?? 0) != 0,
                    livePreviewUpdate: Int(values["pp_param_5"] ?? 0) != 0,
                    gainR: values["pp_param_6"] ?? 1.2,
                    gainG: values["pp_param_7"] ?? 1.1,
                    gainB: values["pp_param_8"] ?? 0.9
                )
                currentSceneId = nil
                values.removeAll()
            }
        }
    }

    private func loadBundledXML() {
        guard let url = Bundle.module.url(forResource: "ambilight_parameter", withExtension: "xml", subdirectory: "leica_engine"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        // Normalize ONLY unquoted `<sceneMode sceneMode = N>` attributes -> `<sceneMode sceneMode="N">`
        // (anchored to `<sceneMode ...>` open tag so already-quoted `sceneMode="0"` is never modified!)
        let normalized = text.replacingOccurrences(
            of: #"(<sceneMode\b[^>]*\bsceneMode\s*=\s*)(\d+)(\s*>)"#,
            with: #"$1"$2"$3"#,
            options: .regularExpression
        )
        guard let data = normalized.data(using: .utf8) else { return }
        let parser = XMLParser(data: data)
        let delegate = AmbilightXMLDelegate()
        parser.delegate = delegate
        if parser.parse(), !delegate.parsed.isEmpty {
            configs = delegate.parsed
        }
    }
}

final class LongExposureAccumulator {
    private let width: Int
    private let height: Int
    private let mode: LongExposureMode
    private let config: AmbilightSceneConfig
    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private var sumLinR: [Float]
    private var sumLinG: [Float]
    private var sumLinB: [Float]
    // Compact Float16 peak planes (lossless for [0, 1] linear sRGB peaks; peak luma computed on the fly -> 6 planes, 18 B/px!)
    private var peakLinR: [Float16]
    private var peakLinG: [Float16]
    private var peakLinB: [Float16]
    // Moving Crowd (Engine 4): compact Float16 EMA-capped static planes (weight <= 16) + per-64x64-block inlier Welford sigma (H-L2)
    private var staticSumR: [Float16]
    private var staticSumG: [Float16]
    private var staticSumB: [Float16]
    private var staticWeight: [Float16]
    private var blockRunMean: [Float]
    private var blockRunM2: [Float]
    private var blockRunCount: [Int]
    private var blockMotionSum: [Float]
    private let blockCols: Int
    private let blockRows: Int

    private var refCI: CIImage?
    private var lastTranslation: CGAffineTransform = .identity
    private var lastRegFrame: Int = -1
    private let measuredISO: Float
    private(set) var frameCount: Int = 0

    private static let srgbToLinear: [Float] = (0..<256).map { i in
        let x = Float(i) / 255.0
        return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }

    init(width: Int, height: Int, mode: LongExposureMode, iso: Float = 800, ciContext: CIContext = ImagePipeline.shared.ciContext) {
        self.mode = mode
        self.config = AmbilightParameterLoader.shared.config(for: mode)
        self.width = max(64, width)
        self.height = max(64, height)
        self.measuredISO = max(50, iso)
        self.ciContext = ciContext
        let n = self.width * self.height
        self.sumLinR = [Float](repeating: 0, count: n)
        self.sumLinG = [Float](repeating: 0, count: n)
        self.sumLinB = [Float](repeating: 0, count: n)
        // Skip peak planes for Silky Water & Moving Crowd (Silky = 3 planes / 12 B/px; Peak modes = 6 planes / 18 B/px)
        let needPeakBuffers = (mode != .silkyWater && mode != .movingCrowd)
        self.peakLinR = needPeakBuffers ? [Float16](repeating: 0, count: n) : []
        self.peakLinG = needPeakBuffers ? [Float16](repeating: 0, count: n) : []
        self.peakLinB = needPeakBuffers ? [Float16](repeating: 0, count: n) : []

        let needCrowdBuffers = (mode == .movingCrowd)
        self.staticSumR = needCrowdBuffers ? [Float16](repeating: 0, count: n) : []
        self.staticSumG = needCrowdBuffers ? [Float16](repeating: 0, count: n) : []
        self.staticSumB = needCrowdBuffers ? [Float16](repeating: 0, count: n) : []
        self.staticWeight = needCrowdBuffers ? [Float16](repeating: 0, count: n) : []
        let bs = max(16, self.config.blockSize)
        self.blockCols = (self.width + bs - 1) / bs
        self.blockRows = (self.height + bs - 1) / bs
        let numBlocks = self.blockCols * self.blockRows
        self.blockRunMean = needCrowdBuffers ? [Float](repeating: 0, count: numBlocks) : []
        self.blockRunM2 = needCrowdBuffers ? [Float](repeating: 0, count: numBlocks) : []
        self.blockRunCount = needCrowdBuffers ? [Int](repeating: 0, count: numBlocks) : []
        self.blockMotionSum = needCrowdBuffers ? [Float](repeating: 0, count: numBlocks) : []
    }

    /// Accumulates a frame in linear light following leica.apk AmbilightEngine.frameProc() semantics:
    /// - Handheld stabilization via Vision (homography for Star Trails / Starry Sky, translation for Neon/Silky/Light/Crowd).
    /// - Mode-specific accumulation: peak-hold trails, silky temporal mean, sky-masked star trails, or 64x64 block crowd motion mask!
    func addFrame(_ ciImage: CIImage, isTripod: Bool) {
        guard frameCount < 600 else { return }
        let targetRect = CGRect(x: 0, y: 0, width: width, height: height)
        let e = ciImage.extent
        guard e.width > 16, e.height > 16 else { return }

        let sx = CGFloat(width) / e.width
        let sy = CGFloat(height) / e.height
        let normalized = ciImage
            .transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: targetRect)

        var aligned = normalized
        if let ref = refCI, !isTripod {
            if mode.requiresHomography {
                // Fast 160px MAD drift check: skip redundant Vision homography when braced/near-steady
                let idMad = (lastRegFrame >= 0 && (frameCount - lastRegFrame) < 3)
                    ? ImagePipeline.shared.alignmentResidualMAD(reference: ref, candidate: normalized, evalLongEdge: 160.0)
                    : 999.0
                if idMad >= 3.5 {
                    if let warped = ImagePipeline.shared.alignImageHomography(
                        reference: ref,
                        moving: normalized,
                        maxCornerShiftFraction: 0.05,
                        refineSubPixel: false,
                        maxAcceptedMAD: 18.0,
                        regLongEdge: 512.0
                    ) {
                        aligned = warped
                    }
                    lastRegFrame = frameCount
                }
            } else {
                // Adaptive handheld translation: test cached transform with fast 160px MAD before invoking Vision!
                let cachedAligned = lastTranslation.isIdentity
                    ? normalized
                    : normalized.clampedToExtent().transformed(by: lastTranslation).cropped(to: targetRect)
                let cachedMad = (lastRegFrame >= 0 && (frameCount - lastRegFrame) < 4)
                    ? ImagePipeline.shared.alignmentResidualMAD(reference: ref, candidate: cachedAligned, evalLongEdge: 160.0)
                    : 999.0
                if cachedMad < 5.0 {
                    aligned = cachedAligned
                } else if let shift = ImagePipeline.shared.computeAlignmentTransform(
                    reference: ref,
                    moving: normalized,
                    maxShiftFraction: 0.04
                ) {
                    lastTranslation = shift
                    lastRegFrame = frameCount
                    aligned = normalized.clampedToExtent().transformed(by: shift).cropped(to: targetRect)
                }
            }
        } else if refCI == nil {
            refCI = normalized
        }

        let n = width * height
        var rgba = [UInt8](repeating: 0, count: n * 4)
        ciContext.render(
            aligned,
            toBitmap: &rgba,
            rowBytes: width * 4,
            bounds: targetRect,
            format: .RGBA8,
            colorSpace: colorSpace
        )

        let lin = Self.srgbToLinear
        let trackPeaks = (mode != .silkyWater && mode != .movingCrowd)
        let isCrowd = (mode == .movingCrowd)
        let crowdThrDN: Float = max(12.0, config.motionThreshold * 255.0) // pp_param_0 = 0.1 -> ~25.5 DN
        let bs = max(16, config.blockSize)

        let numBlocks = blockCols * blockRows
        if isCrowd && frameCount == 0 {
            var bSum = [Float](repeating: 0, count: numBlocks)
            var bCnt = [Float](repeating: 0, count: numBlocks)
            for y in 0..<height {
                let row = y * width
                let bRow = (y / bs) * blockCols
                for x in 0..<width {
                    let i = row + x
                    let p = i * 4
                    let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
                    let luma = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
                    let bIdx = bRow + (x / bs)
                    bSum[bIdx] += luma
                    bCnt[bIdx] += 1.0
                    let lr = lin[r], lg = lin[g], lb = lin[b]
                    sumLinR[i] = lr; sumLinG[i] = lg; sumLinB[i] = lb
                    staticSumR[i] = Float16(lr); staticSumG[i] = Float16(lg); staticSumB[i] = Float16(lb)
                    staticWeight[i] = Float16(1.0)
                }
            }
            for b in 0..<numBlocks {
                blockRunMean[b] = bCnt[b] > 0 ? (bSum[b] / bCnt[b]) : 0
                blockRunM2[b] = 0
                blockRunCount[b] = bCnt[b] > 0 ? 1 : 0
            }
            frameCount = 1
            return
        }

        // Precompute per-64x64-block inlier-only running sigma before classifying pixels (H-L2)
        var blockThr = [Float](repeating: crowdThrDN, count: isCrowd ? numBlocks : 0)
        var frameBlockSum = isCrowd ? [Float](repeating: 0, count: numBlocks) : []
        var frameBlockCnt = isCrowd ? [Float](repeating: 0, count: numBlocks) : []
        if isCrowd {
            for b in 0..<numBlocks {
                let cnt = blockRunCount[b]
                let sigmaBlock = (cnt >= 2) ? sqrt(max(0, blockRunM2[b] / Float(cnt - 1))) : 0
                blockThr[b] = max(crowdThrDN, 1.5 * sigmaBlock)
            }
        }

        for y in 0..<height {
            let row = y * width
            let bRow = (y / bs) * blockCols
            for x in 0..<width {
                let i = row + x
                let p = i * 4
                let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
                let lr = lin[r], lg = lin[g], lb = lin[b]

                sumLinR[i] += lr
                sumLinG[i] += lg
                sumLinB[i] += lb

                if trackPeaks {
                    let lum = 0.2126 * lr + 0.7152 * lg + 0.0722 * lb
                    let curPeakLum = 0.2126 * Float(peakLinR[i]) + 0.7152 * Float(peakLinG[i]) + 0.0722 * Float(peakLinB[i])
                    if lum > curPeakLum {
                        // Store full RGB of peak instant in compact Float16 -> preserves vivid taillight / neon / star chromaticity!
                        peakLinR[i] = Float16(lr)
                        peakLinG[i] = Float16(lg)
                        peakLinB[i] = Float16(lb)
                    }
                } else if isCrowd {
                    // H-L2: Reject movers against the clean inlier-only static mean & 64x64 block sigma!
                    // Passing movers are rejected BEFORE updating staticSum so they NEVER pollute the running mean.
                    let luma = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
                    var curSR = Float(staticSumR[i])
                    var curSG = Float(staticSumG[i])
                    var curSB = Float(staticSumB[i])
                    var curSW = Float(staticWeight[i])
                    let invSW = 1.0 / max(curSW, 1e-4)
                    let refLinY = 0.2126 * (curSR * invSW) + 0.7152 * (curSG * invSW) + 0.0722 * (curSB * invSW)
                    let refSrgb = refLinY <= 0.0031308 ? (12.92 * refLinY) : (1.055 * pow(max(0, min(1, refLinY)), 1.0 / 2.4) - 0.055)
                    let refLumaDN = max(0, min(255, refSrgb * 255.0))

                    let bIdx = bRow + (x / bs)
                    let effThr = blockThr[bIdx]
                    let diff = abs(luma - refLumaDN)

                    if diff > effThr {
                        blockMotionSum[bIdx] += 1.0
                    } else {
                        // Inlier-only Welford block feed: movers are excluded from both static mean and block sigma!
                        frameBlockSum[bIdx] += luma
                        frameBlockCnt[bIdx] += 1.0
                        let u = diff / max(1.0, effThr)
                        let w = max(0.0, 1.0 - u * u)
                        // Gentle EMA cap (>16) keeps Float16 sum well-scaled & lets static background track gradual sky/AE drift
                        if curSW > 16.0 {
                            curSR *= 0.94
                            curSG *= 0.94
                            curSB *= 0.94
                            curSW *= 0.94
                        }
                        staticSumR[i] = Float16(curSR + lr * w)
                        staticSumG[i] = Float16(curSG + lg * w)
                        staticSumB[i] = Float16(curSB + lb * w)
                        staticWeight[i] = Float16(curSW + w)
                    }
                }
            }
        }
        if isCrowd {
            for b in 0..<numBlocks {
                guard frameBlockCnt[b] > 0 else { continue }
                let bMean = frameBlockSum[b] / frameBlockCnt[b]
                let nextCnt = blockRunCount[b] + 1
                blockRunCount[b] = nextCnt
                let delta = bMean - blockRunMean[b]
                let newMean = blockRunMean[b] + delta / Float(nextCnt)
                blockRunMean[b] = newMean
                blockRunM2[b] += delta * (bMean - newMean)
            }
        }
        frameCount += 1
    }

    /// Fast downsampled preview for live viewfinder feedback while exposing (AmbilightEngine.updatePreview equivalent).
    func renderPreview(maxEdge: Int = 720) -> UIImage? {
        let step = max(1, max(width, height) / maxEdge)
        return render(stride: step)
    }

    /// Full-resolution linear-light Ambilight long exposure output + SOTA Metal GPU denoising & corner-cast neutralization.
    func renderFull() -> UIImage? {
        guard let rawImg = render(stride: 1) else { return nil }
        let isAstro = (mode == .starTrails || mode == .starrySky)
        let strength: Float = (mode == .silkyWater || mode == .movingCrowd) ? 0.90 : 1.10
        return IroSotaDenoiser.shared.denoise(
            image: rawImg,
            profile: IroSotaDenoiser.Profile(
                iso: measuredISO,
                frameCount: frameCount,
                isLongExposure: true,
                preservePinpointStars: isAstro,
                strength: strength
            )
        )
    }

    private func render(stride: Int) -> UIImage? {
        guard frameCount > 0 else { return nil }
        let outW = max(1, width / stride)
        let outH = max(1, height / stride)
        let invN = 1.0 / Float(frameCount)
        var out = [UInt8](repeating: 255, count: outW * outH * 4)

        // iPhone video frames are already accurately white-balanced by Apple's ISP; neutralize the legacy
        // Xiaomi sensor-specific green/yellow skew (G=1.1, B=0.9) so dark shadows & corners stay color-true!
        let avgGain = max(0.5, (config.gainR + config.gainG + config.gainB) / 3.0)
        let effGainR: Float = 1.0 + (config.gainR / avgGain - 1.0) * 0.12
        let effGainG: Float = 1.0
        let effGainB: Float = 1.0 + (config.gainB / avgGain - 1.0) * 0.12

        let bs = max(16, config.blockSize)
        let blockArea = Float(bs * bs * max(1, frameCount - 1))

        @inline(__always)
        func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
            let t = max(0, min(1, (x - e0) / max(1e-5, e1 - e0)))
            return t * t * (3.0 - 2.0 * t)
        }

        @inline(__always)
        func linToSrgb(_ x: Float) -> UInt8 {
            let c = max(0, min(1, x))
            let s = c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1.0 / 2.4) - 0.055
            return UInt8(max(0, min(255, Int(s * 255.0 + 0.5))))
        }

        for oy in 0..<outH {
            let sy = min(height - 1, oy * stride)
            let srcRow = sy * width
            let dstRow = oy * outW
            let bRow = (sy / bs) * blockCols
            for ox in 0..<outW {
                let sx = min(width - 1, ox * stride)
                let i = srcRow + sx

                var r = sumLinR[i] * invN
                var g = sumLinG[i] * invN
                var b = sumLinB[i] * invN

                switch mode {
                case .neonTrails:
                    // Engine 0: Traffic / Neon Trails — peak-hold RGB blended by smoothstep(0.05, 0.22, peakY - meanY)
                    let pr = Float(peakLinR[i]), pg = Float(peakLinG[i]), pb = Float(peakLinB[i])
                    let peakL = 0.2126 * pr + 0.7152 * pg + 0.0722 * pb
                    let meanL = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let w = smoothstep(0.05, 0.22, peakL - meanL)
                    r += (pr - r) * w
                    g += (pg - g) * w
                    b += (pb - b) * w

                case .silkyWater:
                    // Engine 1: Silky Water / Oil Painting — pure linear temporal mean
                    break

                case .lightPainting:
                    // Engine 2: Light Painting / Light Track — zero-decay peak-hold where peakY > meanY + 0.05
                    let pr = Float(peakLinR[i]), pg = Float(peakLinG[i]), pb = Float(peakLinB[i])
                    let peakL = 0.2126 * pr + 0.7152 * pg + 0.0722 * pb
                    let meanL = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let w = smoothstep(0.03, 0.08, peakL - meanL)
                    r += (pr - r) * w
                    g += (pg - g) * w
                    b += (pb - b) * w

                case .starTrails:
                    // Engine 3: Star Trails — sky-masked max-luma peak-hold weighted by smoothstep(0.05, 0.30, peakY)
                    let pr = Float(peakLinR[i]), pg = Float(peakLinG[i]), pb = Float(peakLinB[i])
                    let peakL = 0.2126 * pr + 0.7152 * pg + 0.0722 * pb
                    let meanL = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let deltaW = smoothstep(0.015, 0.09, peakL - meanL)
                    let skyW = smoothstep(0.04, 0.28, peakL)
                    let w = max(deltaW, skyW * smoothstep(0.01, 0.05, peakL - meanL))
                    r += (pr - r) * w
                    g += (pg - g) * w
                    b += (pb - b) * w

                case .movingCrowd:
                    // Engine 4: Moving Crowd — 64x64 block motion mask blends crisp trimmed static architecture with silky blurred crowd!
                    if !staticWeight.isEmpty && frameCount > 1 {
                        let bIdx = bRow + (sx / bs)
                        let motionFrac = blockMotionSum[bIdx] / max(1.0, blockArea)
                        let crowdBlurW = smoothstep(0.04, 0.22, motionFrac)
                        let invSW = 1.0 / max(Float(staticWeight[i]), 1e-4)
                        let sr = Float(staticSumR[i]) * invSW
                        let sg = Float(staticSumG[i]) * invSW
                        let sb = Float(staticSumB[i]) * invSW
                        r = sr + (r - sr) * crowdBlurW
                        g = sg + (g - sg) * crowdBlurW
                        b = sb + (b - sb) * crowdBlurW
                    }

                case .starrySky:
                    // Engine 5: Starry Sky / Magic Star — ultra-clean aligned mean stack + crisp pinpoint star preservation!
                    let pr = Float(peakLinR[i]), pg = Float(peakLinG[i]), pb = Float(peakLinB[i])
                    let peakL = 0.2126 * pr + 0.7152 * pg + 0.0722 * pb
                    let meanL = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let starPeak = smoothstep(0.06, 0.22, peakL - meanL) * 0.45
                    r += (pr - r) * starPeak
                    g += (pg - g) * starPeak
                    b += (pb - b) * starPeak
                }

                // Apply balanced per-mode XML RGB gains
                r *= effGainR
                g *= effGainG
                b *= effGainB

                // Soft 0.86 tanh highlight rolloff prevents harsh clipping where bright trails overlap
                let yOut = 0.2126 * r + 0.7152 * g + 0.0722 * b
                if yOut > 0.86 {
                    let yc = 0.86 + 0.14 * tanh((yOut - 0.86) / 0.14)
                    let ks = yc / max(yOut, 1e-5)
                    r *= ks; g *= ks; b *= ks
                }

                let p = (dstRow + ox) * 4
                out[p] = linToSrgb(r)
                out[p + 1] = linToSrgb(g)
                out[p + 2] = linToSrgb(b)
                out[p + 3] = 255
            }
        }

        let data = Data(out)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                width: outW, height: outH,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outW * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        return UIImage(cgImage: cg)
    }
}
