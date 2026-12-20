import Foundation
import UIKit
import CoreImage
import CoreGraphics
import Metal

// MARK: - SOTA Multi-Scale Metal GPU Denoiser (Iro SOTA Denoise)
//
// 6-Pass Single-CommandBuffer GPU Architecture (100% Float16 Tile-Memory Accelerated):
//   1. Adaptive Corner-Cast & Noise Probe (fast 256x256 Immerkær Laplacian MAD + dark-corner YCoCg bias)
//   2. Pass 1 (`iro_rgb_to_ycocg_vst`): Lossless orthogonal YCoCg transform + Radial Dark-Corner Green/Chroma Cast Neutralizer + Star/Impulse Mask
//   3. Pass 2 (`iro_nlm_luma_vst`): Threadgroup-SRAM Variance-Stabilized (Anscombe) 7x7x3x3 Patch Non-Local Means on Luma + Chroma Firefly Guard
//   4. Passes 3-5 (`iro_atrous_joint_denoise`, step = 1, 2, 4): 3-Scale À-Trous B3-Spline BayesShrink Wavelet Luma Shrinkage + Luma-Guided Joint Bilateral Chroma Pyramid (29x29 effective receptive field)
//   5. Pass 6 (`iro_ycocg_to_rgb_finish`): Inverse YCoCg + SNR-Gated Micro-Detail Restoration + Deep-Shadow Corner Reliability Roll-off

final class IroSotaDenoiser {
    static let shared = IroSotaDenoiser()

    struct Profile {
        let iso: Float
        let frameCount: Int
        let isLongExposure: Bool
        let preservePinpointStars: Bool
        let strength: Float
        /// Keep only the dark-corner cast correction and shadow roll-off; skip all smoothing and sharpening.
        /// Used after the neural night denoiser, where a second smoothing pass only erases detail.
        let castCorrectionOnly: Bool

        init(
            iso: Float,
            frameCount: Int,
            isLongExposure: Bool = false,
            preservePinpointStars: Bool = false,
            strength: Float = 1.0,
            castCorrectionOnly: Bool = false
        ) {
            self.iso = max(50, iso)
            self.frameCount = max(1, frameCount)
            self.isLongExposure = isLongExposure
            self.preservePinpointStars = preservePinpointStars
            self.strength = max(0.0, min(1.5, strength))
            self.castCorrectionOnly = castCorrectionOnly
        }
    }

    private struct Pass1Uniforms {
        var cornerBiasCg: Float
        var cornerBiasCo: Float
        var cornerGreenDamp: Float
        var starProtect: Float
        var shadowCeiling: Float
        var pad0: Float = 0
        var pad1: Float = 0
        var pad2: Float = 0
    }

    private struct NlmUniforms {
        var baseH2: Float
        var cornerBoost: Float
        var shadowBoost: Float
        var chromaImpulseThr: Float
        var starProtect: Float
        var pad0: Float = 0
        var pad1: Float = 0
        var pad2: Float = 0
    }

    private struct AtrousUniforms {
        var stepSize: Int32
        var lumaSigma: Float
        var chromaSigma: Float
        var guideLumaSigma: Float
        var cornerBoost: Float
        var shadowBoost: Float
        var greenCornerExtra: Float
        var starProtect: Float
    }

    private struct FinishUniforms {
        var detailAmount: Float
        var detailNoiseGate: Float
        var shadowDesatCeiling: Float
        var cornerDesatBoost: Float
    }

    private var pass1PSO: MTLComputePipelineState?
    private var nlmPSO: MTLComputePipelineState?
    private var atrousPSO: MTLComputePipelineState?
    private var finishPSO: MTLComputePipelineState?

    private init() {
        compileShaders()
    }

    private func compileShaders() {
        guard let dev = LeicaApkEngine.shared.device,
              let lib = try? dev.makeLibrary(source: Self.metalSource, options: nil) else { return }
        if let fn = lib.makeFunction(name: "iro_rgb_to_ycocg_vst") {
            pass1PSO = try? dev.makeComputePipelineState(function: fn)
        }
        if let fn = lib.makeFunction(name: "iro_nlm_luma_vst") {
            nlmPSO = try? dev.makeComputePipelineState(function: fn)
        }
        if let fn = lib.makeFunction(name: "iro_atrous_joint_denoise") {
            atrousPSO = try? dev.makeComputePipelineState(function: fn)
        }
        if let fn = lib.makeFunction(name: "iro_ycocg_to_rgb_finish") {
            finishPSO = try? dev.makeComputePipelineState(function: fn)
        }
    }

    /// Runs the full 6-pass SOTA Metal GPU denoiser on a finalized Night Mode or Long Exposure UIImage.
    /// Executes all compute passes inside a single MTLCommandBuffer using `.private` Float16 GPU textures.
    func denoise(image: UIImage, profile: Profile) -> UIImage {
        guard profile.strength > 0.01,
              let cg = image.cgImage,
              let dev = LeicaApkEngine.shared.device,
              let queue = LeicaApkEngine.shared.commandQueue,
              let p1 = pass1PSO,
              let pNlm = nlmPSO,
              let pAtrous = atrousPSO,
              let pFin = finishPSO else {
            return image
        }

        let w = cg.width
        let h = cg.height
        guard w >= 32, h >= 32 else { return image }

        // 1. Fast 256x256 adaptive noise + dark-corner chromatic cast probe (<1.5ms CPU)
        let probe = analyzeImageProbe(cgImage: cg)

        // Calibrate noise model from BOTH measured Immerkær noise and ISO / frameCount prior
        let isoNorm = max(0.0, min(1.0, (profile.iso - 100.0) / 2400.0))
        let stackReduction = 1.0 / sqrt(Float(max(1, profile.frameCount)))
        // Long exposure uses 8-bit video frames (+ peak-hold noise amplification in dark scenes),
        // while Night Mode lifts linear RAW/sRGB shadows by up to +3 EV.
        let priorSigma: Float = profile.isLongExposure
            ? (0.014 + 0.030 * isoNorm) * max(0.42, min(1.0, stackReduction * 2.2))
            : (0.012 + 0.036 * isoNorm) * max(0.38, min(1.0, stackReduction * 1.9))
        let measuredNorm = max(0.004, min(0.085, probe.noiseSigma))
        let effSigma = max(measuredNorm * 0.85, (measuredNorm * 0.60 + priorSigma * 0.40)) * profile.strength

        // Subtle-to-strong dark-corner green cast neutralization based on measured corner Cg/Co bias
        let cornerGreenExcess = max(0.0, probe.cornerBiasCg)
        let cornerBiasCg = max(-0.045, min(0.095, probe.cornerBiasCg * 0.92))
        let cornerBiasCo = max(-0.045, min(0.045, probe.cornerBiasCo * 0.72))
        let cornerGreenDamp = min(0.88, (0.45 + 0.35 * isoNorm + cornerGreenExcess * 4.0) * min(1.2, profile.strength))

        // 2. Upload input CGImage to Metal texture & allocate `.private` GPU-only Float16 ping-pong buffers
        guard let inTex = uploadCGImageToTexture(cg, device: dev),
              let texA = makePrivateFloat16Texture(device: dev, width: w, height: h),
              let texB = makePrivateFloat16Texture(device: dev, width: w, height: h),
              let outTex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .rgba8Unorm, usage: [.shaderWrite, .shaderRead]),
              let cmdBuf = queue.makeCommandBuffer() else {
            return image
        }

        let tg16 = MTLSize(width: 16, height: 16, depth: 1)
        let gridGroups = MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1)
        let starFlag: Float = profile.preservePinpointStars ? 1.0 : 0.0

        // Pass 1: RGB -> YCoCg + Corner Green-Cast Neutralization + Star/Impulse Mask -> texA
        if let enc = cmdBuf.makeComputeCommandEncoder() {
            var u1 = Pass1Uniforms(
                cornerBiasCg: cornerBiasCg,
                cornerBiasCo: cornerBiasCo,
                cornerGreenDamp: cornerGreenDamp,
                starProtect: starFlag,
                shadowCeiling: profile.isLongExposure ? 0.30 : 0.34
            )
            enc.setComputePipelineState(p1)
            enc.setTexture(inTex, index: 0)
            enc.setTexture(texA, index: 1)
            enc.setBytes(&u1, length: MemoryLayout<Pass1Uniforms>.stride, index: 0)
            enc.dispatchThreadgroups(gridGroups, threadsPerThreadgroup: tg16)
            enc.endEncoding()
        }

        // Pass 2: Threadgroup-SRAM Variance-Stabilized 7x7x3x3 Patch NLM (texA -> texB)
        if !profile.castCorrectionOnly, let enc = cmdBuf.makeComputeCommandEncoder() {
            // In sqrt(Y + 0.012) space, variance is nearly uniform across tones.
            // Tune h so flat noisy walls/skies smooth cleanly while 3x3 patches preserve crisp edges & textures.
            let hVal = max(0.016, min(0.095, effSigma * 1.45))
            var uNlm = NlmUniforms(
                baseH2: hVal * hVal,
                cornerBoost: 1.30,
                shadowBoost: 0.95,
                chromaImpulseThr: max(0.035, min(0.14, effSigma * 2.4)),
                starProtect: starFlag
            )
            enc.setComputePipelineState(pNlm)
            enc.setTexture(texA, index: 0)
            enc.setTexture(texB, index: 1)
            enc.setBytes(&uNlm, length: MemoryLayout<NlmUniforms>.stride, index: 0)
            // IMPORTANT: dispatchThreadgroups guarantees full 16x16 cooperative tile loading + barrier safety!
            enc.dispatchThreadgroups(gridGroups, threadsPerThreadgroup: tg16)
            enc.endEncoding()
        }

        // Passes 3, 4, 5: 3-Scale À-Trous BayesShrink Wavelet Luma + Luma-Guided Joint Bilateral Chroma Pyramid
        // Effective receptive field: 5px (step 1) -> 13px (step 2) -> 29px (step 4)
        let scales: [(step: Int32, lumaMul: Float, chromaMul: Float, guideMul: Float, greenExtra: Float)] = [
            (1, 0.78, 2.35, 1.55, 0.15),
            (2, 0.62, 3.10, 1.85, 0.35),
            (4, 0.44, 3.90, 2.15, 0.65)
        ]

        // Cast correction alone reads Pass 1 output (texA) directly
        var srcTex: MTLTexture = profile.castCorrectionOnly ? texA : texB
        var dstTex: MTLTexture = profile.castCorrectionOnly ? texB : texA
        for s in scales where !profile.castCorrectionOnly {
            if let enc = cmdBuf.makeComputeCommandEncoder() {
                var uA = AtrousUniforms(
                    stepSize: s.step,
                    lumaSigma: max(0.006, min(0.065, effSigma * s.lumaMul)),
                    chromaSigma: max(0.025, min(0.24, effSigma * s.chromaMul)),
                    guideLumaSigma: max(0.018, min(0.11, effSigma * s.guideMul)),
                    cornerBoost: 1.45,
                    shadowBoost: 1.25,
                    greenCornerExtra: s.greenExtra * cornerGreenDamp,
                    starProtect: starFlag
                )
                enc.setComputePipelineState(pAtrous)
                enc.setTexture(srcTex, index: 0)
                enc.setTexture(dstTex, index: 1)
                enc.setBytes(&uA, length: MemoryLayout<AtrousUniforms>.stride, index: 0)
                enc.dispatchThreadgroups(gridGroups, threadsPerThreadgroup: tg16)
                enc.endEncoding()
            }
            swap(&srcTex, &dstTex)
        }
        // After 3 swaps (B->A, A->B, B->A), `srcTex` holds the final denoised YCoCg result (`texA`)!

        // Pass 6: Inverse YCoCg + SNR-Gated Micro-Detail Restoration + Deep-Shadow Corner Desat Roll-off -> outTex
        if let enc = cmdBuf.makeComputeCommandEncoder() {
            var uFin = FinishUniforms(
                detailAmount: profile.castCorrectionOnly ? 0 : (profile.preservePinpointStars ? 0.14 : 0.24),
                detailNoiseGate: max(0.012, min(0.06, effSigma * 1.35)),
                shadowDesatCeiling: profile.isLongExposure ? 0.085 : 0.105,
                cornerDesatBoost: min(0.14, 0.055 + cornerGreenExcess * 1.4)
            )
            enc.setComputePipelineState(pFin)
            enc.setTexture(srcTex, index: 0)
            enc.setTexture(outTex, index: 1)
            enc.setBytes(&uFin, length: MemoryLayout<FinishUniforms>.stride, index: 0)
            enc.dispatchThreadgroups(gridGroups, threadsPerThreadgroup: tg16)
            enc.endEncoding()
        }

        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return readbackTextureToUIImage(outTex, orientation: image.imageOrientation, scale: image.scale) ?? image
    }

    // MARK: - Fast 256x256 Adaptive Noise & Dark-Corner Green-Cast Probe

    private struct ProbeResult {
        let noiseSigma: Float
        let cornerBiasCg: Float
        let cornerBiasCo: Float
    }

    private func analyzeImageProbe(cgImage: CGImage) -> ProbeResult {
        let pw = 256, ph = 256
        var rgba = [UInt8](repeating: 0, count: pw * ph * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: pw,
            height: ph,
            bitsPerComponent: 8,
            bytesPerRow: pw * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return ProbeResult(noiseSigma: 0.020, cornerBiasCg: 0.0, cornerBiasCo: 0.0)
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pw, height: ph))

        var yPlane = [Float](repeating: 0, count: pw * ph)
        var cornerSumCg: Double = 0
        var cornerSumCo: Double = 0
        var cornerCnt = 0
        var centerSumCg: Double = 0
        var centerSumCo: Double = 0
        var centerCnt = 0

        let inv255: Float = 1.0 / 255.0
        for py in 0..<ph {
            let dy = (Float(py) + 0.5) / Float(ph) * 2.0 - 1.0
            let row = py * pw
            for px in 0..<pw {
                let dx = (Float(px) + 0.5) / Float(pw) * 2.0 - 1.0
                let i = row + px
                let p = i * 4
                let r = Float(rgba[p]) * inv255
                let g = Float(rgba[p + 1]) * inv255
                let b = Float(rgba[p + 2]) * inv255

                let co = 0.5 * (r - b)
                let t = b + co
                let cg = 0.5 * (g - t)
                let y = t + cg
                yPlane[i] = y

                let rad2 = (dx * dx + dy * dy) * 0.5
                // Sample neutral-ish dark shadows in outer corners (excluding saturated real colors)
                if y > 0.008 && y < 0.28 && abs(co) < 0.14 && abs(cg) < 0.14 {
                    if rad2 > 0.42 {
                        cornerSumCg += Double(cg)
                        cornerSumCo += Double(co)
                        cornerCnt += 1
                    } else if rad2 < 0.22 {
                        centerSumCg += Double(cg)
                        centerSumCo += Double(co)
                        centerCnt += 1
                    }
                }
            }
        }

        // Immerkær 3x3 Laplacian noise sigma estimator on [0, 1] luma
        var lapSum: Double = 0
        var lapCnt = 0
        var y = 1
        while y < ph - 1 {
            var x = 1
            while x < pw - 1 {
                let i = y * pw + x
                let v = yPlane[i - pw - 1] - 2 * yPlane[i - pw] + yPlane[i - pw + 1]
                      - 2 * yPlane[i - 1] + 4 * yPlane[i] - 2 * yPlane[i + 1]
                      + yPlane[i + pw - 1] - 2 * yPlane[i + pw] + yPlane[i + pw + 1]
                let a = abs(v)
                if a < 0.35 {
                    lapSum += Double(a)
                    lapCnt += 1
                }
                x += 2
            }
            y += 2
        }
        let sigma: Float = lapCnt > 0
            ? Float(sqrt(Double.pi / 2.0) * lapSum / (6.0 * Double(lapCnt)))
            : 0.020

        // Differential dark-corner cast: compare outer dark corners against neutral & center darks
        var biasCg: Float = 0
        var biasCo: Float = 0
        if cornerCnt >= 80 {
            let meanCornerCg = Float(cornerSumCg / Double(cornerCnt))
            let meanCornerCo = Float(cornerSumCo / Double(cornerCnt))
            let refCg: Float = centerCnt >= 40 ? Float(centerSumCg / Double(centerCnt)) : 0.0
            let refCo: Float = centerCnt >= 40 ? Float(centerSumCo / Double(centerCnt)) : 0.0
            // Pull toward neutral AND cancel corner-vs-center differential drift (especially positive green Cg!)
            let diffCg = meanCornerCg - refCg * 0.45
            let diffCo = meanCornerCo - refCo * 0.55
            biasCg = meanCornerCg > 0.002 ? max(meanCornerCg, diffCg) : diffCg * 0.6
            biasCo = diffCo * 0.7
        }

        return ProbeResult(noiseSigma: sigma, cornerBiasCg: biasCg, cornerBiasCo: biasCo)
    }

    // MARK: - Metal Texture Upload / Readback

    private func makePrivateFloat16Texture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    private func uploadCGImageToTexture(_ cg: CGImage, device: MTLDevice) -> MTLTexture? {
        let w = cg.width
        let h = cg.height
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: h * bytesPerRow)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        guard let tex = LeicaApkEngine.shared.makeTexture(width: w, height: h, format: .rgba8Unorm, usage: [.shaderRead]) else {
            return nil
        }
        rgba.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow
                )
            }
        }
        return tex
    }

    private func readbackTextureToUIImage(_ tex: MTLTexture, orientation: UIImage.Orientation, scale: CGFloat) -> UIImage? {
        let w = tex.width
        let h = tex.height
        let bytesPerRow = w * 4
        let totalBytes = h * bytesPerRow
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 16)
        tex.getBytes(rawPtr, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)

        guard let provider = CGDataProvider(
            dataInfo: rawPtr,
            data: rawPtr,
            size: totalBytes,
            releaseData: { info, _, _ in info?.deallocate() }
        ) else {
            rawPtr.deallocate()
            return nil
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let cg = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }
        return UIImage(cgImage: cg, scale: scale, orientation: orientation)
    }

    // MARK: - Metal Shading Language Kernels

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Pass1Uniforms {
        float cornerBiasCg;
        float cornerBiasCo;
        float cornerGreenDamp;
        float starProtect;
        float shadowCeiling;
        float pad0;
        float pad1;
        float pad2;
    };

    struct NlmUniforms {
        float baseH2;
        float cornerBoost;
        float shadowBoost;
        float chromaImpulseThr;
        float starProtect;
        float pad0;
        float pad1;
        float pad2;
    };

    struct AtrousUniforms {
        int   stepSize;
        float lumaSigma;
        float chromaSigma;
        float guideLumaSigma;
        float cornerBoost;
        float shadowBoost;
        float greenCornerExtra;
        float starProtect;
    };

    struct FinishUniforms {
        float detailAmount;
        float detailNoiseGate;
        float shadowDesatCeiling;
        float cornerDesatBoost;
    };

    inline float3 rgb_to_ycocg(float3 c) {
        float Co = 0.5f * (c.r - c.b);
        float t  = c.b + Co;
        float Cg = 0.5f * (c.g - t);
        float Y  = t + Cg;
        return float3(Y, Co, Cg);
    }

    inline float3 ycocg_to_rgb(float3 ycc) {
        float t = ycc.x - ycc.z;
        float g = ycc.x + ycc.z;
        float b = t - ycc.y;
        float r = t + ycc.y;
        return float3(r, g, b);
    }

    inline float radial_corner_mask(uint2 gid, uint W, uint H) {
        float2 uv = (float2(gid) + 0.5f) / float2(float(W), float(H));
        float2 d = (uv - 0.5f) * 2.0f;
        float rad2 = clamp(dot(d, d) * 0.5f, 0.0f, 1.0f);
        return smoothstep(0.20f, 0.92f, rad2);
    }

    // PASS 1: Lossless YCoCg + Radial Dark-Corner Green/Chroma Cast Neutralization + Pinpoint Star Mask
    kernel void iro_rgb_to_ycocg_vst(
        texture2d<float, access::read>  inTex  [[texture(0)]],
        texture2d<half,  access::write> outTex [[texture(1)]],
        constant Pass1Uniforms &u              [[buffer(0)]],
        uint2 gid                              [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        float3 rgb = inTex.read(gid).rgb;
        float3 ycc = rgb_to_ycocg(rgb);
        float Y  = ycc.x;
        float Co = ycc.y;
        float Cg = ycc.z;

        float corner = radial_corner_mask(gid, W, H);
        float shadowW = 1.0f - smoothstep(0.02f, u.shadowCeiling, Y);
        float chromaMag = hypot(Co, Cg);
        // Protect genuinely saturated subjects (e.g. bright green neon/foliage), target low-SNR casts
        float lowSatGuard = 1.0f - smoothstep(0.09f, 0.22f, chromaMag);
        float castMask = corner * shadowW * lowSatGuard;

        // 1. Subtract measured radial dark-corner chromatic cast
        Cg -= u.cornerBiasCg * castMask;
        Co -= u.cornerBiasCo * castMask;

        // 2. Targeted suppression of residual positive green Cg cast in dark vignette corners
        if (Cg > 0.0f) {
            float deepShadow = 1.0f - smoothstep(0.01f, u.shadowCeiling * 0.72f, Y);
            float greenSuppress = corner * deepShadow * u.cornerGreenDamp * lowSatGuard;
            Cg *= (1.0f - 0.85f * clamp(greenSuppress, 0.0f, 1.0f));
        }

        // 3. Optional pinpoint star protection mask (for Star Trails & Starry Sky)
        float protect = 0.0f;
        if (u.starProtect > 0.5f && Y > 0.10f) {
            float ringSum = 0.0f;
            int2 c = int2(gid);
            int2 maxC = int2(int(W) - 1, int(H) - 1);
            ringSum += rgb_to_ycocg(inTex.read(uint2(clamp(c + int2(-2,  0), int2(0), maxC))).rgb).x;
            ringSum += rgb_to_ycocg(inTex.read(uint2(clamp(c + int2( 2,  0), int2(0), maxC))).rgb).x;
            ringSum += rgb_to_ycocg(inTex.read(uint2(clamp(c + int2( 0, -2), int2(0), maxC))).rgb).x;
            ringSum += rgb_to_ycocg(inTex.read(uint2(clamp(c + int2( 0,  2), int2(0), maxC))).rgb).x;
            float ringMean = ringSum * 0.25f;
            // Pinpoint star: bright local peak standing cleanly above dark night sky
            if (ringMean < 0.22f && (Y - ringMean) > 0.08f) {
                protect = smoothstep(0.08f, 0.20f, Y - ringMean);
            }
        }

        outTex.write(half4(half(Y), half(Co), half(Cg), half(protect)), gid);
    }

    // PASS 2: Threadgroup-SRAM Variance-Stabilized (Anscombe) 7x7x3x3 Patch Non-Local Means on Luma + Chroma Firefly Guard
    kernel void iro_nlm_luma_vst(
        texture2d<half, access::read>  inTex  [[texture(0)]],
        texture2d<half, access::write> outTex [[texture(1)]],
        constant NlmUniforms &u               [[buffer(0)]],
        uint2 gid                             [[thread_position_in_grid]],
        uint2 tid                             [[thread_position_in_threadgroup]],
        uint2 tgid                            [[threadgroup_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();

        // Cooperative 24x24 tile load into ultra-fast on-chip threadgroup SRAM (16 + 2*(3+1) = 24)
        threadgroup half tileU[24][24];
        uint flatTid = tid.y * 16u + tid.x;
        int2 tgOrigin = int2(tgid) * 16 - int2(4, 4);
        int2 maxC = int2(int(W) - 1, int(H) - 1);

        for (uint idx = flatTid; idx < 576u; idx += 256u) {
            int ly = int(idx / 24u);
            int lx = int(idx % 24u);
            int2 coord = clamp(tgOrigin + int2(lx, ly), int2(0), maxC);
            float yVal = float(inTex.read(uint2(coord)).x);
            tileU[ly][lx] = half(sqrt(max(yVal, 0.0f) + 0.012f));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (gid.x >= W || gid.y >= H) return;

        half4 centerPx = inTex.read(gid);
        float cY = float(centerPx.x);
        float cCo = float(centerPx.y);
        float cCg = float(centerPx.z);
        float protect = float(centerPx.w);

        int cx = int(tid.x) + 4;
        int cy = int(tid.y) + 4;
        float centerU = float(tileU[cy][cx]);

        float corner = radial_corner_mask(gid, W, H);
        float shadowW = 1.0f - smoothstep(0.03f, 0.34f, cY);
        float h2 = u.baseH2 * (1.0f + u.cornerBoost * corner) * (1.0f + u.shadowBoost * shadowW);
        float invPatchH2 = 1.0f / max(9.0f * h2, 1e-6f);

        float sumU = 0.0f;
        float sumW = 0.0f;
        float maxW = 0.0f;

        // 7x7 search window comparing 3x3 patches entirely inside on-chip threadgroup memory!
        for (int dy = -3; dy <= 3; ++dy) {
            for (int dx = -3; dx <= 3; ++dx) {
                if (dx == 0 && dy == 0) continue;
                int ny = cy + dy;
                int nx = cx + dx;

                float dist2 = 0.0f;
                for (int py = -1; py <= 1; ++py) {
                    float d0 = float(tileU[cy + py][cx - 1]) - float(tileU[ny + py][nx - 1]);
                    float d1 = float(tileU[cy + py][cx    ]) - float(tileU[ny + py][nx    ]);
                    float d2 = float(tileU[cy + py][cx + 1]) - float(tileU[ny + py][nx + 1]);
                    dist2 += d0 * d0 + d1 * d1 + d2 * d2;
                }
                // Slight spatial prior favors closer matches when noise is high
                float spat = float(dx * dx + dy * dy) * 0.025f;
                float w = exp(-(dist2 * invPatchH2 + spat));
                maxW = max(maxW, w);
                sumU += float(tileU[ny][nx]) * w;
                sumW += w;
            }
        }

        // Classic SOTA NLM center-weight clamp kills single-pixel fireflies/hot pixels cleanly
        float wCenter = max(maxW, 0.14f);
        float cleanU = (sumU + centerU * wCenter) / max(sumW + wCenter, 1e-5f);
        float cleanY = max(0.0f, cleanU * cleanU - 0.012f);

        // Preserve pinpoint stars if star protection is active
        cleanY = mix(cleanY, cY, protect);

        // Fast 4-neighbor chroma impulse firefly guard (removes isolated single-pixel color spikes before pyramid!)
        int2 cCoord = int2(gid);
        half4 nL = inTex.read(uint2(clamp(cCoord + int2(-1,  0), int2(0), maxC)));
        half4 nR = inTex.read(uint2(clamp(cCoord + int2( 1,  0), int2(0), maxC)));
        half4 nU = inTex.read(uint2(clamp(cCoord + int2( 0, -1), int2(0), maxC)));
        half4 nD = inTex.read(uint2(clamp(cCoord + int2( 0,  1), int2(0), maxC)));
        float meanCo = 0.25f * (float(nL.y) + float(nR.y) + float(nU.y) + float(nD.y));
        float meanCg = 0.25f * (float(nL.z) + float(nR.z) + float(nU.z) + float(nD.z));
        float chromaJump = hypot(cCo - meanCo, cCg - meanCg);
        float impW = smoothstep(u.chromaImpulseThr, u.chromaImpulseThr * 2.2f, chromaJump) * (1.0f - protect);
        float outCo = mix(cCo, meanCo, impW * 0.85f);
        float outCg = mix(cCg, meanCg, impW * 0.85f);

        outTex.write(half4(half(cleanY), half(outCo), half(outCg), half(protect)), gid);
    }

    // PASSES 3, 4, 5: 3-Scale À-Trous BayesShrink Wavelet Luma + Luma-Guided Joint Bilateral Chroma Pyramid
    kernel void iro_atrous_joint_denoise(
        texture2d<half, access::read>  inTex  [[texture(0)]],
        texture2d<half, access::write> outTex [[texture(1)]],
        constant AtrousUniforms &u            [[buffer(0)]],
        uint2 gid                             [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        const float k1d[5] = { 0.0625f, 0.25f, 0.375f, 0.25f, 0.0625f };
        int2 cCoord = int2(gid);
        int2 maxC = int2(int(W) - 1, int(H) - 1);

        half4 cPx = inTex.read(gid);
        float cY = float(cPx.x);
        float cCo = float(cPx.y);
        float cCg = float(cPx.z);
        float protect = float(cPx.w);

        float corner = radial_corner_mask(gid, W, H);
        float shadowW = 1.0f - smoothstep(0.02f, 0.35f, cY);

        // Adaptive per-pixel noise sigmas (corners & shadows get deeper multi-scale scrubbing!)
        float sigY = u.lumaSigma * (1.0f + u.cornerBoost * 0.75f * corner) * (1.0f + u.shadowBoost * 0.65f * shadowW);
        float sigGuide = u.guideLumaSigma * (1.0f + 0.65f * corner) * (1.0f + 0.50f * shadowW);
        float sigC = u.chromaSigma * (1.0f + u.cornerBoost * corner) * (1.0f + u.shadowBoost * shadowW);

        float inv2SigY2 = 1.0f / max(2.0f * (sigY * 2.2f) * (sigY * 2.2f), 1e-6f);
        float inv2Guide2 = 1.0f / max(2.0f * sigGuide * sigGuide, 1e-6f);
        float inv2SigC2 = 1.0f / max(2.0f * sigC * sigC, 1e-6f);

        float sumY = 0.0f;
        float sumY2 = 0.0f;
        float wSumY = 0.0f;

        float sumCo = 0.0f;
        float sumCg = 0.0f;
        float wSumC = 0.0f;

        int step = u.stepSize;
        for (int ky = -2; ky <= 2; ++ky) {
            float wy = k1d[ky + 2];
            int sy = clamp(cCoord.y + ky * step, 0, maxC.y);
            for (int kx = -2; kx <= 2; ++kx) {
                float wSpat = wy * k1d[kx + 2];
                int sx = clamp(cCoord.x + kx * step, 0, maxC.x);
                half4 nPx = inTex.read(uint2(sx, sy));
                float nY = float(nPx.x);
                float nCo = float(nPx.y);
                float nCg = float(nPx.z);

                float dY = nY - cY;
                float dY2 = dY * dY;

                // Edge-aware local luma mean & variance for BayesShrink wavelet shrinkage
                float wLuma = wSpat * exp(-dY2 * inv2SigY2);
                sumY  += nY * wLuma;
                sumY2 += nY * nY * wLuma;
                wSumY += wLuma;

                // Luma-Guided Joint Bilateral weight for Chroma (zero color bleed across crisp Y edges!)
                float dCo = nCo - cCo;
                float dCg = nCg - cCg;
                float dC2 = dCo * dCo + dCg * dCg;
                float wChroma = wSpat * exp(-dY2 * inv2Guide2 - dC2 * inv2SigC2);
                sumCo += nCo * wChroma;
                sumCg += nCg * wChroma;
                wSumC += wChroma;
            }
        }

        // BayesShrink optimal wavelet soft-thresholding on Luma detail band
        float invWY = 1.0f / max(wSumY, 1e-5f);
        float muY = sumY * invWY;
        float varY = max(0.0f, sumY2 * invWY - muY * muY);
        float noiseVar = sigY * sigY;
        float sigSignal = sqrt(max(0.0f, varY - noiseVar));
        float bayesT = min(sigY * 2.4f, noiseVar / max(sigSignal, 1e-4f));

        float detailY = cY - muY;
        float shrunkDetail = copysign(max(0.0f, abs(detailY) - bayesT), detailY);
        float outY = mix(muY + shrunkDetail, cY, protect);

        float invWC = 1.0f / max(wSumC, 1e-5f);
        float outCo = sumCo * invWC;
        float outCg = sumCg * invWC;

        // Coarse-scale low-frequency greenish corner cloud suppression
        if (u.greenCornerExtra > 0.01f && outCg > 0.0f) {
            float deepDark = 1.0f - smoothstep(0.01f, 0.18f, outY);
            float damp = clamp(corner * deepDark * u.greenCornerExtra, 0.0f, 0.70f);
            outCg *= (1.0f - damp);
        }

        outTex.write(half4(half(clamp(outY, 0.0f, 1.0f)), half(outCo), half(outCg), half(protect)), gid);
    }

    // PASS 6: Inverse YCoCg + SNR-Gated Micro-Detail Restoration + Deep-Shadow Corner Reliability Roll-off
    kernel void iro_ycocg_to_rgb_finish(
        texture2d<half,  access::read>  inTex  [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant FinishUniforms &u             [[buffer(0)]],
        uint2 gid                              [[thread_position_in_grid]]
    ) {
        uint W = outTex.get_width();
        uint H = outTex.get_height();
        if (gid.x >= W || gid.y >= H) return;

        int2 c = int2(gid);
        int2 maxC = int2(int(W) - 1, int(H) - 1);

        half4 px = inTex.read(gid);
        float Y  = float(px.x);
        float Co = float(px.y);
        float Cg = float(px.z);

        // SNR-Gated Micro-Detail Restoration: only boosts clean high-SNR edges, never flat shadows!
        if (u.detailAmount > 0.005f && Y > 0.05f) {
            float yL = float(inTex.read(uint2(clamp(c + int2(-1,  0), int2(0), maxC))).x);
            float yR = float(inTex.read(uint2(clamp(c + int2( 1,  0), int2(0), maxC))).x);
            float yU = float(inTex.read(uint2(clamp(c + int2( 0, -1), int2(0), maxC))).x);
            float yD = float(inTex.read(uint2(clamp(c + int2( 0,  1), int2(0), maxC))).x);
            float blurY = 0.25f * (yL + yR + yU + yD);
            float hp = Y - blurY;
            float contrast = abs(hp);
            float snrGate = smoothstep(u.detailNoiseGate, u.detailNoiseGate * 3.2f, contrast);
            float lumaGate = smoothstep(0.05f, 0.24f, Y) * (1.0f - smoothstep(0.86f, 0.98f, Y));
            Y = clamp(Y + hp * (u.detailAmount * snrGate * lumaGate), 0.0f, 1.0f);
        }

        // Sub-noise-floor shadow chroma reliability roll-off (stronger in vignette corners -> velvety neutral blacks!)
        float corner = radial_corner_mask(gid, W, H);
        float desatCeil = u.shadowDesatCeiling + u.cornerDesatBoost * corner;
        float chromaRel = smoothstep(0.008f, max(0.03f, desatCeil), Y);
        // Preserve vibrant neon lights even on dark backgrounds by checking chroma energy
        float cMag = hypot(Co, Cg);
        float neonProtect = smoothstep(0.11f, 0.24f, cMag);
        float effChromaW = max(chromaRel, neonProtect);
        Co *= effChromaW;
        Cg *= effChromaW;

        float3 rgb = clamp(ycocg_to_rgb(float3(Y, Co, Cg)), 0.0f, 1.0f);
        outTex.write(float4(rgb, 1.0f), gid);
    }
    """
}
