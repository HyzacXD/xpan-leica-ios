import Foundation
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Photos
import UniformTypeIdentifiers
import Vision
import Accelerate

// MARK: - Option B Plug-In Hook (Future CoreML Neural Lighting / Style Engine)

protocol NeuralStyleEngineProtocol: AnyObject {
    var displayName: String { get }
    var isLoaded: Bool { get }
    func apply(to image: CIImage, strength: Double, iso: Float, isPreview: Bool) -> CIImage
}

enum RawDevelopmentStyle {
    /// RAW 1x HDR+ / HQ RAW: 16-bit linear CIRAWFilter with highlight recovery, shadow latitude & gentle natural detail.
    case rawHdr
    /// Process Zero: Halide-inspired minimal Bayer RAW development (0 NR, 0 sharpening, 0 local tone-mapping).
    case processZero
}

final class ImagePipeline {
    static let shared = ImagePipeline()

    let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    /// Optional CoreML neural style plug-in (target for Option B: Vivo Authentic Lighting model).
    var customNeuralStyleEngine: NeuralStyleEngineProtocol?

    // Cached procedural XPan 3D LUTs & live Luna AI adaptive cube
    private let cacheLock = NSLock()
    private var proceduralCubeCache: [String: CubePayload] = [:]
    private var lastLunaCube: (mode: Int, cube: CubePayload)?
    private var lastLunaStatsTime: CFAbsoluteTime = 0
    private var lunaAnalyzing = false
    private let lunaStatsQueue = DispatchQueue(label: "com.xpanleica.lunastats", qos: .utility)

    private init() {
        self.ciContext = CIContext(options: [
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
            .workingFormat: CIFormat.RGBAh, // 16-bit half-float working space for true linear RAW & HDR precision!
            .useSoftwareRenderer: false
        ])
    }

    // MARK: - True 16-bit Linear CIRAWFilter Development (RAW 1x HDR+ · HQ RAW · Process Zero)

    /// Develops raw Bayer / Apple ProRAW DNG bytes directly into a 16-bit float CIImage using Apple's CIRAWFilter.
    /// Returns nil only if the data is not valid DNG or the current device cannot decode it.
    func developRawDng(
        data: Data,
        style: RawDevelopmentStyle,
        iso: Float = 100
    ) -> CIImage? {
        guard let rawFilter = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else {
            return nil
        }

        rawFilter.isDraftModeEnabled = false
        rawFilter.scaleFactor = 1.0
        rawFilter.isGamutMappingEnabled = true
        if rawFilter.isLensCorrectionSupported {
            rawFilter.isLensCorrectionEnabled = true
        }

        let isoNorm = max(0.0, min(1.0, (iso - 64.0) / 1600.0))

        switch style {
        case .processZero:
            // Halide-style Process Zero: strip away Apple's computational NR, sharpening, local tone mapping, and HDR boost.
            rawFilter.boostAmount = 0.0
            rawFilter.boostShadowAmount = 0.0
            rawFilter.shadowBias = 0.0
            rawFilter.extendedDynamicRangeAmount = 0.0
            if rawFilter.isLocalToneMapSupported {
                rawFilter.localToneMapAmount = 0.0
            }
            if rawFilter.isLuminanceNoiseReductionSupported {
                rawFilter.luminanceNoiseReductionAmount = 0.0
            }
            if rawFilter.isColorNoiseReductionSupported {
                // Tiny floor (0.10) only suppresses pure Bayer chroma confetti while leaving 100% of organic luminance grain intact.
                rawFilter.colorNoiseReductionAmount = 0.10
            }
            if rawFilter.isSharpnessSupported {
                rawFilter.sharpnessAmount = 0.0
            }
            if rawFilter.isDetailSupported {
                rawFilter.detailAmount = 0.0
            }
            if rawFilter.isContrastSupported {
                rawFilter.contrastAmount = 0.0
            }
            if rawFilter.isMoireReductionSupported {
                rawFilter.moireReductionAmount = 0.0
            }
            if rawFilter.isDespeckleSupported {
                rawFilter.despeckleAmount = 0.0
            }

            guard var out = rawFilter.outputImage else { return nil }
            // Gentle analog shoulder so linear 12-bit highlights roll off naturally instead of hard-clipping
            let curve = CIFilter.toneCurve()
            curve.inputImage = out
            curve.point0 = CGPoint(x: 0.0, y: 0.0)
            curve.point1 = CGPoint(x: 0.25, y: 0.245)
            curve.point2 = CGPoint(x: 0.50, y: 0.51)
            curve.point3 = CGPoint(x: 0.78, y: 0.79)
            curve.point4 = CGPoint(x: 1.0, y: 0.99)
            out = curve.outputImage ?? out
            return normalizeOrigin(out)

        case .rawHdr:
            // RAW 1x HDR+ / HQ RAW: leverage 12/14-bit linear sensor latitude for rich highlights & clean natural shadows.
            rawFilter.boostAmount = 0.78
            rawFilter.boostShadowAmount = 0.58
            rawFilter.shadowBias = 0.14
            rawFilter.extendedDynamicRangeAmount = 0.85
            if rawFilter.isLocalToneMapSupported {
                rawFilter.localToneMapAmount = 0.42
            }
            if rawFilter.isLuminanceNoiseReductionSupported {
                // Subtle ISO-aware NR: clean flat skies/walls without ever smearing fine texture
                rawFilter.luminanceNoiseReductionAmount = Float(min(0.32, 0.06 + Double(isoNorm) * 0.24))
            }
            if rawFilter.isColorNoiseReductionSupported {
                rawFilter.colorNoiseReductionAmount = 0.45
            }
            if rawFilter.isSharpnessSupported {
                rawFilter.sharpnessAmount = 0.24
            }
            if rawFilter.isDetailSupported {
                rawFilter.detailAmount = 0.30
            }
            if rawFilter.isContrastSupported {
                rawFilter.contrastAmount = 0.12
            }
            if rawFilter.isMoireReductionSupported {
                rawFilter.moireReductionAmount = 0.25
            }

            guard var out = rawFilter.outputImage else { return nil }
            // Subtle highlight-preserving local dynamic range polish directly in 16-bit float working space
            if let hs = CIFilter(name: "CIHighlightShadowAdjust") {
                hs.setValue(out, forKey: kCIInputImageKey)
                hs.setValue(0.18, forKey: "inputShadowAmount")
                hs.setValue(0.86, forKey: "inputHighlightAmount")
                if let res = hs.outputImage { out = res }
            }
            return normalizeOrigin(out)
        }
    }

    private func normalizeOrigin(_ ci: CIImage) -> CIImage {
        let e = ci.extent
        if abs(e.origin.x) < 0.01 && abs(e.origin.y) < 0.01 { return ci }
        return ci.transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y))
    }

    // MARK: - Live & Full-Res CoreImage Chain

    /// Builds a CoreImage graph for either 60fps viewfinder preview (`isPreview == true`) or full-resolution export.
    func applyGrading(
        to input: CIImage,
        params: RenderParams,
        iso: Float = 100,
        isPreview: Bool = false,
        statsOverride: LunaSceneStats? = nil
    ) -> CIImage {
        // Fast zero-overhead pass-through when Original with no overlays/adjustments/Authentic Lighting
        if params.filterKey == "original" && params.leicaStyle == .off && !params.authenticLighting && params.palette.isNeutral && params.adjust.isZero {
            return input
        }

        var ci = input
        let extent = ci.extent
        let originalInput = input

        // Resolve saved user preset if active
        var effectiveKey = params.filterKey
        var effectiveStrength = params.filterStrength
        var effectiveLeicaStyle = params.leicaStyle
        var effectivePalette = params.palette
        var effectiveAdjust = params.adjust

        let rawEntry = LutCatalog.shared.byKey(effectiveKey)
        if let sp = rawEntry.savedPreset {
            effectiveKey = sp.baseFilterKey
            effectiveStrength = sp.filterStrength * params.filterStrength
            if effectiveLeicaStyle == .off {
                effectiveLeicaStyle = LeicaGlobalStyle(rawValue: sp.leicaStyle) ?? .off
            }
            if effectivePalette.isNeutral { effectivePalette = sp.palette }
            if effectiveAdjust.isZero { effectiveAdjust = sp.adjust }
        }

        let entry = LutCatalog.shared.byKey(effectiveKey)
        let scaledStrength = max(0, min(1.8, effectiveStrength * effectivePalette.colorCharacter))
        let isLowLight = (params.sceneTier == .dim || params.sceneTier == .dark || iso >= 640)
        let metrics = LeicaApkEngine.shared.analyzeScene(
            ci,
            iso: iso,
            exposureSec: params.exposureSec,
            aperture: 1.8
        )

        // 0. High-ISO Quality80 ChromaPass & LowLightPass (full captures only, runs before grading so color stays clean!)
        if !isPreview && (iso >= 400.0 || isLowLight) {
            ci = LeicaQuality80Engine.shared.applyChromaAndLowLightPass(to: ci, iso: iso, metrics: metrics)
        }

        // 1. Primary Filter (Genuine leica.apk Neural M9/M3 Engine, CameraLook CLU1 + ToneMath.film, 3D LUT, XPan, or Leica Preset)
        if scaledStrength > 0.002 {
            if let aiMode = entry.aiMode, aiMode != 0 {
                if let customEngine = customNeuralStyleEngine, customEngine.isLoaded {
                    ci = customEngine.apply(to: ci, strength: min(1.0, scaledStrength), iso: iso, isPreview: isPreview)
                } else {
                    ci = LeicaApkEngine.shared.applyLeicaNeuralLook(
                        to: ci,
                        mode: aiMode,
                        strength: min(1.0, scaledStrength),
                        iso: iso,
                        exposureSec: params.exposureSec,
                        aperture: 1.8,
                        zoomRatio: params.zoomRatio,
                        isPreview: isPreview,
                        applyInternalMadrid: false // Composed ONCE cleanly at Stage 5 (zero double-apply!)
                    )
                }
            } else if let cube = LutCatalog.shared.loadCube(for: entry) {
                ci = applyCube(to: ci, cube: cube, strength: min(1.0, scaledStrength))
                // Exact ToneCatalog + ToneMath.film (grain/vignette/clarity/curves) + NightHighlights.shoulder for all 23 cl_* looks!
                if entry.key.hasPrefix("cl_") {
                    ci = CameraLookToneEngine.shared.applyCameraLookTone(
                        to: ci,
                        filterKey: entry.key,
                        strength: min(1.0, scaledStrength),
                        isPreview: isPreview
                    )
                    if !isPreview {
                        ci = CameraLookToneEngine.shared.applyNightHighlightsShoulder(to: ci, metrics: metrics)
                    }
                }
            } else if let xpan = entry.xpan {
                let cube = buildXPanCube(key: entry.key, math: xpan)
                ci = applyCube(to: ci, cube: cube, strength: min(1.0, scaledStrength))
            } else if let preset = entry.preset, preset != "original" {
                ci = applyLeicaPreset(to: ci, preset: preset, strength: min(1.0, scaledStrength), isLowLight: isLowLight, metrics: metrics, zoomRatio: params.zoomRatio, isPreview: isPreview)
            }
        }

        // 2. Global Leica Style Processing (Genuine leica.apk 3D LUT + LeicaDaylight + StockShading + IPE!)
        // Avoid double-applying if user already picked Leica Authentic / Vibrant / M9 Neural as primary filter.
        let alreadyLeicaNeural = (entry.aiMode ?? 0) != 0
        if effectiveLeicaStyle == .authentic && entry.preset != "leica_authentic" && !alreadyLeicaNeural {
            ci = applyAuthenticLeicaApkLook(to: ci, isVibrant: false, strength: 0.90, isLowLight: isLowLight, metrics: metrics, zoomRatio: params.zoomRatio, isPreview: isPreview)
        } else if effectiveLeicaStyle == .vibrant && entry.preset != "leica_vibrant" && !alreadyLeicaNeural {
            ci = applyAuthenticLeicaApkLook(to: ci, isVibrant: true, strength: 0.90, isLowLight: isLowLight, metrics: metrics, zoomRatio: params.zoomRatio, isPreview: isPreview)
        }

        // 2B. Dedicated Authentic Lighting Pipeline (Genuine leica.apk Dimensional Light + SceneColorTransfer LCT1 + Vision Person Mask!)
        if params.authenticLighting {
            ci = applyAuthenticLightingPipeline(
                to: ci,
                original: originalInput,
                metrics: metrics,
                iso: iso,
                zoomRatio: params.zoomRatio,
                isPreview: isPreview
            )
        }

        // 3. 2D Tone × Color Palette (exact Palette.kt gamma + vibrance)
        if !effectivePalette.isNeutral {
            let toneNorm = effectivePalette.tone / 100.0
            let colorNorm = effectivePalette.color / 100.0
            if abs(toneNorm) > 0.005 {
                let gamma = CIFilter.gammaAdjust()
                gamma.inputImage = ci
                gamma.power = Float(pow(2.0, -0.5 * toneNorm))
                ci = gamma.outputImage ?? ci
            }
            if abs(colorNorm) > 0.005 {
                let vib = CIFilter.vibrance()
                vib.inputImage = ci
                vib.amount = Float(colorNorm * 0.65)
                ci = vib.outputImage ?? ci
            }
        }

        // 4. Manual Color Adjustments (Contrast, Temp, Tint, Saturation)
        if abs(effectiveAdjust.contrast) > 0.5 || abs(effectiveAdjust.saturation) > 0.5 {
            let cc = CIFilter.colorControls()
            cc.inputImage = ci
            cc.contrast = Float(max(0.6, min(1.5, 1.0 + (effectiveAdjust.contrast / 100.0) * 0.35)))
            cc.saturation = Float(max(0.0, min(2.0, 1.0 + (effectiveAdjust.saturation / 100.0) * 0.60)))
            ci = cc.outputImage ?? ci
        }
        if abs(effectiveAdjust.temperature) > 0.5 || abs(effectiveAdjust.tint) > 0.5 {
            let tt = CIFilter.temperatureAndTint()
            tt.inputImage = ci
            tt.neutral = CIVector(x: 6500, y: 0)
            tt.targetNeutral = CIVector(
                x: CGFloat(6500.0 - (effectiveAdjust.temperature / 100.0) * 2000.0),
                y: CGFloat((effectiveAdjust.tint / 100.0) * 80.0)
            )
            ci = tt.outputImage ?? ci
        }

        // 5. FilmFx & Single Unified Verbatim MadridShader Density Finish (frag_madrid.c — NEVER double-applied!)
        let effHalo = min(1.0, entry.defaultHalo * min(1.0, scaledStrength) + effectiveAdjust.halationBoost / 100.0)
        let effSoftGlow = min(1.0, entry.defaultSoftGlow * min(1.0, scaledStrength))

        let neuralVig: Double = {
            switch entry.aiMode {
            case LeicaApkEngine.modeM9Legendary: return 0.72 * min(1.0, scaledStrength)
            case LeicaApkEngine.modeM9Vibrant:   return 0.42 * min(1.0, scaledStrength)
            case LeicaApkEngine.modeM3Monopan:   return 0.72 * min(1.0, scaledStrength)
            default: return 0.0
            }
        }()
        let styleVig: Double = effectiveLeicaStyle == .authentic ? 0.62 : (effectiveLeicaStyle == .vibrant ? 0.24 : 0.0)
        let authLightVig: Double = 0.0 // DslrAuthenticLightingEngine already performs linear-light cosine^4 optical falloff!
        // Take max() once so Neural + Global Style + Authentic Lighting NEVER stack Madrid twice!
        let baseVig: Double = max(max(neuralVig, entry.defaultVignette * min(1.0, scaledStrength) * 1.4), max(styleVig, authLightVig))
        let effVig = min(1.0, baseVig + effectiveAdjust.vignetteBoost / 100.0)

        let neuralGrain: Double = {
            switch entry.aiMode {
            case LeicaApkEngine.modeM9Legendary, LeicaApkEngine.modeM9Vibrant: return 0.26 * min(1.0, scaledStrength)
            case LeicaApkEngine.modeM3Monopan: return 0.0 // M3Mono already renders authentic bilinear silver-halide grain!
            default: return 0.0
            }
        }()
        // CameraLook cl_* already renders its exact ToneMath.film 3-band grain
        let baseGrain = entry.key.hasPrefix("cl_") ? 0.0 : max(neuralGrain, entry.defaultGrain * min(1.0, scaledStrength))
        let effGrain = min(1.0, baseGrain + effectiveAdjust.grainBoost / 100.0)

        if !isPreview {
            // Full dual-radius colored Halation (FilmFx.kt)
            if effHalo > 0.01 {
                ci = applyHalation(to: ci, strength: effHalo, rgb: entry.haloColor, extent: extent)
            }
            // Soft Glow (Leica Summilux Bloom)
            if effSoftGlow > 0.01 {
                let bloom = CIFilter.bloom()
                bloom.inputImage = ci
                bloom.intensity = Float(effSoftGlow * 0.65)
                bloom.radius = Float(max(extent.width, extent.height) * 0.014)
                ci = (bloom.outputImage ?? ci).cropped(to: extent)
            }
            // Luminance Sharpen
            let baseSharp = Double(entry.xpan?.sh ?? 0)
            let totalSharp = min(1.0, baseSharp + effectiveAdjust.sharpness / 100.0)
            if totalSharp > 0.01 {
                let sh = CIFilter.sharpenLuminance()
                sh.inputImage = ci
                sh.sharpness = Float(totalSharp * 1.1)
                ci = (sh.outputImage ?? ci).cropped(to: extent)
            }
        }

        // Single unified MadridShader density vignette + 6-tap hash grain
        let madridNoise: Float = isPreview ? 0.0 : Float(effGrain * 0.16)
        if effVig > 0.01 || madridNoise > 0.002 {
            if let madrid = LeicaApkEngine.shared.applyMadridFinish(
                to: ci,
                vignetteStrength: Float(effVig),
                noiseDensity: madridNoise
            ) {
                ci = madrid.cropped(to: extent)
            }
        }

        return ci.cropped(to: extent)
    }

        // MARK: - Authentic Lighting Pipeline (True DSLR Fixed-Exposure De-HDR S-Curve + Optical Depth + Vision Subject Separation)

    private func applyAuthenticLightingPipeline(
        to input: CIImage,
        original: CIImage,
        metrics: LeicaSceneMetrics,
        iso: Float,
        zoomRatio: Float,
        isPreview: Bool
    ) -> CIImage {
        // 1. Primary DSLR Fixed-Exposure De-HDR S-Curve + Linear Cosine^4 Optical Falloff (identical on preview & capture!)
        var ci = DslrAuthenticLightingEngine.shared.applyDslrAuthenticLighting(
            to: input,
            metrics: metrics,
            strength: 1.0
        )

        // 2. Subtle optical shading & micro-contrast from leica.apk .bin (NO HDR shadow lifting!)
        if !isPreview {
            if let sh = LeicaParamsShadingEngine.shared.applyAdaptiveLookupAndShading(
                to: ci,
                useM3: false,
                metrics: metrics,
                zoomRatio: zoomRatio,
                sceneName: "common",
                applyShading: true,
                lutStrength: 0.14,
                shadingStrength: 0.45
            ) {
                ci = sh
            }
            // Protect specular bulbs in dark scenes without lifting shadows
            ci = CameraLookToneEngine.shared.applyNightHighlightsShoulder(to: ci, metrics: metrics)
        }

        // 3. Vision Person-Masked DSLR Separation: protect natural subject skin while letting background fall off ~0.35 stops!
        ci = LeicaQuality80Engine.shared.applyPersonMaskedFinish(
            original: original,
            graded: ci,
            subjectLightLift: 0.03,
            skinProtectStrength: 0.28,
            isPreview: isPreview
        )
        return ci
    }

    // MARK: - Authentic leica.apk 3D LUT + Daylight + StockShading + IPE Color Science

    private func applyAuthenticLeicaApkLook(
        to ci: CIImage,
        isVibrant: Bool,
        strength: Double,
        isLowLight: Bool,
        metrics: LeicaSceneMetrics,
        zoomRatio: Float,
        isPreview: Bool
    ) -> CIImage {
        let baseLutName = isLowLight ? "cv_bixi_night.png" : "cv_bixi_common.png"
        var out = ci
        if let cvCube = LutCatalog.shared.loadBundledCube(fileName: baseLutName) {
            out = applyCube(to: out, cube: cvCube, strength: isVibrant ? strength * 0.55 : strength)
        }
        if let dl = LeicaApkEngine.shared.applyLeicaDaylight(to: out, metrics: metrics, isVibrant: isVibrant) {
            out = blend(original: out, filtered: dl, amount: isVibrant ? strength * 0.55 : strength * 0.45)
        }
        if !isPreview {
            if let sh = LeicaParamsShadingEngine.shared.applyAdaptiveLookupAndShading(
                to: out,
                useM3: false,
                metrics: metrics,
                zoomRatio: zoomRatio,
                sceneName: isLowLight ? "night" : "common",
                applyShading: true,
                lutStrength: isVibrant ? 0.18 : 0.25,
                shadingStrength: isVibrant ? 0.35 : 0.55
            ) {
                out = sh
            }
            out = LeicaIpeAeEngine.shared.applyIpeColorAndGamma(to: out, metrics: metrics, zoomRatio: zoomRatio, strength: 0.22)
            out = CameraLookToneEngine.shared.applyNightHighlightsShoulder(to: out, metrics: metrics)
        } else if isVibrant {
            if let pv = LeicaApkEngine.shared.applyPreviewLmLook(to: out, mode: 3, strength: Float(strength * 0.35)) {
                out = pv
            }
        }
        return out
    }

    // MARK: - Full-Resolution Render & Export

    /// Renders directly from a 16-bit CIImage (used by CIRAWFilter paths to keep full linear precision!).
    func renderFullCI(
        ciImage: CIImage,
        params: RenderParams,
        exif: ExifMetadata,
        applyCrop: Bool = true,
        applyFrame: Bool = true
    ) -> UIImage? {
        var ci = normalizeOrigin(ciImage)

        // 1. Optional Aspect Crop
        if applyCrop {
            ci = cropToBody(ci, body: params.body)
        }

        // 2. Color Grading + Leica Neural M9/M3 + Authentic Lighting + CameraLook + StockShading + IPE + Madrid
        let entry = LutCatalog.shared.byKey(params.filterKey)
        var effectiveParams = params
        if let expTime = exif.exposureTime, expTime > 0 {
            effectiveParams.exposureSec = expTime
        }
        ci = applyGrading(to: ci, params: effectiveParams, iso: Float(exif.iso ?? 100), isPreview: false, statsOverride: nil)

        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return nil }
        var outImage = UIImage(cgImage: cg)

        // 4. Optional corner badge
        if params.showLunaBadge {
            outImage = FrameRenderer.shared.drawLunaCornerBadge(on: outImage, text: params.lunaBadgeText)
        }

        // 5. Optional Leica / XPan Frame Watermark
        if applyFrame && params.frameStyle != .none {
            outImage = FrameRenderer.shared.applyFrame(
                to: outImage,
                style: params.frameStyle,
                exif: exif,
                filterName: entry.name,
                customDeviceName: params.customDeviceName,
                customSubtitle: params.customSubtitle,
                masterLensName: params.masterLensName
            )
        }
        return outImage
    }

    func renderFull(
        image: UIImage,
        params: RenderParams,
        exif: ExifMetadata,
        applyCrop: Bool = true,
        applyFrame: Bool = true
    ) -> UIImage? {
        guard let ci = CIImage(image: image) else { return nil }
        return renderFullCI(ciImage: ci, params: params, exif: exif, applyCrop: applyCrop, applyFrame: applyFrame)
    }

    func cropToBody(_ ci: CIImage, body: CaptureBody) -> CIImage {
        let r = ci.extent
        let ratio = body.aspectRatio
        // In portrait photos: XPAN 65:24 is always horizontal panoramic; 1:1 is square; others orient naturally
        let target: CGFloat
        if body == .xpan || body == .ratio11 {
            target = ratio
        } else {
            target = r.height > r.width ? (1.0 / ratio) : ratio
        }
        var cw = r.width
        var ch = cw / target
        if ch > r.height {
            ch = r.height
            cw = ch * target
        }
        let cropRect = CGRect(
            x: r.origin.x + (r.width - cw) / 2.0,
            y: r.origin.y + (r.height - ch) / 2.0,
            width: cw.rounded(),
            height: ch.rounded()
        )
        return ci.cropped(to: cropRect).transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
    }

    // MARK: - Double Exposure Linear Blend (DoubleExp.kt, GAIN = 1.3)

    func blendDoubleExposure(first: UIImage, second: UIImage) -> UIImage? {
        guard let cg1 = first.cgImage, let cg2 = second.cgImage else { return nil }
        let w = min(cg1.width, cg2.width)
        let h = min(cg1.height, cg2.height)
        let n = w * h
        var b1 = [UInt8](repeating: 0, count: n * 4)
        var b2 = [UInt8](repeating: 0, count: n * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bi = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let c1 = CGContext(data: &b1, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: bi),
              let c2 = CGContext(data: &b2, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: bi) else { return nil }
        c1.draw(cg1, in: CGRect(x: 0, y: 0, width: w, height: h))
        c2.draw(cg2, in: CGRect(x: 0, y: 0, width: w, height: h))

        let toLin: [Float] = (0..<256).map { pow(Float($0) / 255.0, 2.2) }
        var out = [UInt8](repeating: 255, count: n * 4)
        for i in 0..<n {
            let p = i * 4
            for ch in 0..<3 {
                let lin = (toLin[Int(b1[p + ch])] + toLin[Int(b2[p + ch])]) * 0.5 * 1.3
                let srgb = pow(max(0, min(1, lin)), 1.0 / 2.2)
                out[p + ch] = UInt8(max(0, min(255, Int(srgb * 255.0 + 0.5))))
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: cs, bitmapInfo: CGBitmapInfo(rawValue: bi), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Vision Sub-Pixel Registration Helper (Shared by HQ, HQ RAW, Ultra Pixel, Night, LongExp)

    /// Computes a sub-pixel alignment transform mapping `moving` onto `reference` using Apple Vision.
    /// Returns nil if shift is excessive (outlier frame) or registration fails.
    func computeAlignmentTransform(
        reference: CIImage,
        moving: CIImage,
        maxShiftFraction: CGFloat = 0.06
    ) -> CGAffineTransform? {
        let refExt = reference.extent
        guard refExt.width > 64, refExt.height > 64 else { return .identity }

        // Downscale to <= 640px for ultra-fast (~8ms) Vision registration
        let regScale = min(1.0, 640.0 / max(refExt.width, refExt.height))
        let refSmall = normalizeOrigin(reference).transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))
        let movSmall = normalizeOrigin(moving).transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))

        let request = VNTranslationalImageRegistrationRequest(targetedCIImage: movSmall)
        let handler = VNImageRequestHandler(ciImage: refSmall, options: [.ciContext: ciContext])
        do {
            try handler.perform([request])
            guard let obs = request.results?.first as? VNImageTranslationAlignmentObservation else {
                return nil
            }
            let t = obs.alignmentTransform
            let dx = t.tx / regScale
            let dy = t.ty / regScale
            let maxShift = max(refExt.width, refExt.height) * maxShiftFraction
            if abs(dx) > maxShift || abs(dy) > maxShift {
                return nil
            }
            return CGAffineTransform(translationX: dx, y: dy)
        } catch {
            return nil
        }
    }

    /// Full 3x3 projective homography alignment (`VNHomographicImageRegistrationRequest` -> `CIPerspectiveTransform`)
    /// handling handheld X/Y shift, wrist roll, pitch, and yaw so corners stay razor-sharp during Night stacking!
    /// Falls back cleanly to translational alignment if homography fails or is degenerate.
    func alignImageHomography(
        reference: CIImage,
        moving: CIImage,
        maxCornerShiftFraction: CGFloat = 0.075
    ) -> CIImage? {
        let refNorm = normalizeOrigin(reference)
        let movNorm = normalizeOrigin(moving)
        let targetRect = refNorm.extent
        let w = targetRect.width
        let h = targetRect.height
        guard w > 64, h > 64 else { return movNorm }

        let regScale = min(1.0, 640.0 / max(w, h))
        let refSmall = refNorm.transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))
        let movSmall = movNorm.transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))

        let homReq = VNHomographicImageRegistrationRequest(targetedCIImage: movSmall)
        let handler = VNImageRequestHandler(ciImage: refSmall, options: [.ciContext: ciContext])
        if (try? handler.perform([homReq])) != nil,
           let obs = homReq.results?.first as? VNImageHomographicAlignmentObservation {
            let m = obs.warpTransform // column-major simd_float3x3 mapping moving -> reference in small-image coordinates
            let invS = Float(1.0 / regScale)
            let s = Float(regScale)

            // Map the 4 corners of `moving` into `reference` space using full 3x3 projective warp
            func mapCorner(_ x: CGFloat, _ y: CGFloat) -> CGPoint? {
                let sx = Float(x) * s
                let sy = Float(y) * s
                let v = m * SIMD3<Float>(sx, sy, 1.0)
                guard abs(v.z) > 1e-4, v.x.isFinite, v.y.isFinite, v.z.isFinite else { return nil }
                return CGPoint(x: CGFloat((v.x / v.z) * invS), y: CGFloat((v.y / v.z) * invS))
            }

            if let bl = mapCorner(0, 0),
               let br = mapCorner(w, 0),
               let tl = mapCorner(0, h),
               let tr = mapCorner(w, h) {
                let maxDisp = max(w, h) * maxCornerShiftFraction
                let cornersOk =
                    hypot(bl.x - 0, bl.y - 0) <= maxDisp &&
                    hypot(br.x - w, br.y - 0) <= maxDisp &&
                    hypot(tl.x - 0, tl.y - h) <= maxDisp &&
                    hypot(tr.x - w, tr.y - h) <= maxDisp

                if cornersOk {
                    let persp = CIFilter.perspectiveTransform()
                    persp.inputImage = movNorm.clampedToExtent()
                    persp.bottomLeft = bl
                    persp.bottomRight = br
                    persp.topLeft = tl
                    persp.topRight = tr
                    if let warped = persp.outputImage?.cropped(to: targetRect) {
                        return warped
                    }
                }
            }
        }

        // Graceful fallback to sub-pixel translational registration
        if let shift = computeAlignmentTransform(reference: refNorm, moving: movNorm, maxShiftFraction: maxCornerShiftFraction) {
            return movNorm.clampedToExtent().transformed(by: shift).cropped(to: targetRect)
        }
        return nil
    }

    // MARK: - Vision-Aligned Multi-Frame HQ / HQ RAW / Ultra Pixel Super-Res Merge

    /// Aligns all burst frames onto frame 0 via Apple Vision, rejects ghosted/moving pixels in linear space,
    /// and fuses into a clean noise-reduced HQ / HQ RAW image or 2x shift-and-add Ultra Pixel super-res output!
    func mergeMultiFrameCI(
        _ frames: [CIImage],
        upscaleFactor: CGFloat = 1.0,
        iso: Float = 100
    ) -> (image: CIImage, alignedCount: Int)? {
        guard let rawBase = frames.first else { return nil }
        let base = normalizeOrigin(rawBase)
        let baseW = base.extent.width
        let baseH = base.extent.height

        // Cap output sensibly (supports native 48MP 8064x6048 or 2x super-res from 12MP -> ~6400x4800)
        let maxOutEdge: CGFloat = upscaleFactor > 1.05 ? 6400.0 : 8064.0
        let desiredW = baseW * upscaleFactor
        let desiredH = baseH * upscaleFactor
        let capScale = min(1.0, maxOutEdge / max(1.0, max(desiredW, desiredH)))
        let effScale = upscaleFactor * capScale
        let targetW = max(64, Int((baseW * effScale).rounded()))
        let targetH = max(64, Int((baseH * effScale).rounded()))
        let targetRect = CGRect(x: 0, y: 0, width: targetW, height: targetH)

        if frames.count == 1 {
            var single = base
            if abs(effScale - 1.0) > 0.01 {
                let lanczos = CIFilter.lanczosScaleTransform()
                lanczos.inputImage = single
                lanczos.scale = Float(effScale)
                lanczos.aspectRatio = 1.0
                single = (lanczos.outputImage ?? single).cropped(to: targetRect)
            }
            return (single, 1)
        }

        // Render base into linear-float accumulator buffers for exact robust anti-ghosting merge
        let n = targetW * targetH
        var accR = [Float](repeating: 0, count: n)
        var accG = [Float](repeating: 0, count: n)
        var accB = [Float](repeating: 0, count: n)
        var accW = [Float](repeating: 0, count: n)
        var baseLuma = [Float](repeating: 0, count: n)

        func renderToRGBA8(_ ci: CIImage) -> [UInt8]? {
            var buf = [UInt8](repeating: 0, count: n * 4)
            ciContext.render(
                ci,
                toBitmap: &buf,
                rowBytes: targetW * 4,
                bounds: targetRect,
                format: .RGBA8,
                colorSpace: colorSpace
            )
            return buf
        }

        let toLin: [Float] = (0..<256).map { i in
            let x = Float(i) / 255.0
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }

        // Helper: scale CIImage cleanly to target grid with sub-pixel translation preserved!
        func warpToTarget(_ ci: CIImage, shift: CGAffineTransform) -> CIImage {
            // Apply alignment shift in source coordinates, then Lanczos upscale to target grid
            // so sub-pixel shifts (e.g. +0.4px) actually sample distinct sub-pixel phases on the 2x grid!
            let shifted = normalizeOrigin(ci)
                .clampedToExtent()
                .transformed(by: shift)
            if abs(effScale - 1.0) > 0.01 {
                let lanczos = CIFilter.lanczosScaleTransform()
                lanczos.inputImage = shifted
                lanczos.scale = Float(effScale)
                lanczos.aspectRatio = 1.0
                return (lanczos.outputImage ?? shifted).cropped(to: targetRect)
            }
            return shifted.cropped(to: targetRect)
        }

        guard let baseRGBA = renderToRGBA8(warpToTarget(base, shift: .identity)) else {
            return (base, 1)
        }

        for i in 0..<n {
            let p = i * 4
            let r = Int(baseRGBA[p]), g = Int(baseRGBA[p + 1]), b = Int(baseRGBA[p + 2])
            baseLuma[i] = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
            accR[i] = toLin[r]
            accG[i] = toLin[g]
            accB[i] = toLin[b]
            accW[i] = 1.0
        }

        // ISO-adaptive anti-ghosting threshold (higher ISO allows more noise tolerance while still rejecting moving subjects)
        let isoBoost = Float(max(1.0, min(2.4, sqrt(Double(max(100, iso)) / 100.0))))
        let baseThr: Float = (upscaleFactor > 1.1 ? 22.0 : 18.0) * isoBoost
        var alignedCount = 1

        for idx in 1..<frames.count {
            let mov = normalizeOrigin(frames[idx])
            guard let shift = computeAlignmentTransform(reference: base, moving: mov) else {
                continue // Reject blurred / wildly shaken frame
            }
            let warped = warpToTarget(mov, shift: shift)
            guard let rgba = renderToRGBA8(warped) else { continue }

            for i in 0..<n {
                let p = i * 4
                let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
                let l = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
                let thr = max(baseThr, baseThr * sqrt(1.0 + baseLuma[i] / 48.0))
                let diff = abs(l - baseLuma[i]) / thr
                let d2 = diff * diff
                // Smooth Cauchy/tukey-like weight: static pixels get weight ~1.0, moving objects drop rapidly to 0!
                let wt = 1.0 / (1.0 + d2 * d2)
                accR[i] += toLin[r] * wt
                accG[i] += toLin[g] * wt
                accB[i] += toLin[b] * wt
                accW[i] += wt
            }
            alignedCount += 1
        }

        // Encode linear merged floats back to sRGB 8-bit CGImage -> CIImage
        @inline(__always)
        func linToSrgb(_ x: Float) -> UInt8 {
            let c = max(0, min(1, x))
            let s = c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1.0 / 2.4) - 0.055
            return UInt8(max(0, min(255, Int(s * 255.0 + 0.5))))
        }

        var outBytes = [UInt8](repeating: 255, count: n * 4)
        for i in 0..<n {
            let invW = 1.0 / max(accW[i], 1e-5)
            let p = i * 4
            outBytes[p] = linToSrgb(accR[i] * invW)
            outBytes[p + 1] = linToSrgb(accG[i] * invW)
            outBytes[p + 2] = linToSrgb(accB[i] * invW)
            outBytes[p + 3] = 255
        }

        guard let provider = CGDataProvider(data: Data(outBytes) as CFData),
              let cg = CGImage(
                width: targetW, height: targetH,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: targetW * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            return (base, alignedCount)
        }

        var mergedCI = CIImage(cgImage: cg)
        // Subtle anti-halo micro-detail reconstruction (stronger for Ultra Pixel 2x super-res)
        let sh = CIFilter.sharpenLuminance()
        sh.inputImage = mergedCI
        sh.sharpness = upscaleFactor > 1.15 ? 0.42 : 0.22
        sh.radius = upscaleFactor > 1.15 ? 1.5 : 1.2
        mergedCI = (sh.outputImage ?? mergedCI).cropped(to: targetRect)

        return (mergedCI, alignedCount)
    }

    // MARK: - XPan Panorama Multi-Frame Stitcher (65:24)

    func stitchPanorama(_ frames: [UIImage]) -> UIImage? {
        guard !frames.isEmpty else { return nil }
        if frames.count == 1 {
            guard let ci = CIImage(image: frames[0]) else { return frames[0] }
            let cropped = cropToBody(ci, body: .xpan)
            if let cg = ciContext.createCGImage(cropped, from: cropped.extent) { return UIImage(cgImage: cg) }
            return frames[0]
        }

        let h = min(1800, frames[0].size.height)
        let scaled: [UIImage] = frames.map { img in
            let s = h / max(1, img.size.height)
            let sz = CGSize(width: (img.size.width * s).rounded(), height: h.rounded())
            let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
            return UIGraphicsImageRenderer(size: sz, format: fmt).image { _ in
                img.draw(in: CGRect(origin: .zero, size: sz))
            }
        }
        let tileW = scaled[0].size.width
        let overlap = tileW * 0.28
        let totalW = tileW + CGFloat(scaled.count - 1) * (tileW - overlap)
        let canvasSize = CGSize(width: totalW.rounded(), height: h.rounded())
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1

        let stitched = UIGraphicsImageRenderer(size: canvasSize, format: fmt).image { rc in
            for (idx, img) in scaled.enumerated() {
                let x = CGFloat(idx) * (tileW - overlap)
                if idx == 0 {
                    img.draw(in: CGRect(x: x, y: 0, width: img.size.width, height: h))
                } else {
                    rc.cgContext.saveGState()
                    let rect = CGRect(x: x, y: 0, width: img.size.width, height: h)
                    let strips = 24
                    let stripW = overlap / CGFloat(strips)
                    for s in 0..<strips {
                        let alpha = CGFloat(s + 1) / CGFloat(strips)
                        let sx = x + CGFloat(s) * stripW
                        let clip = CGRect(x: sx, y: 0, width: stripW + 1, height: h)
                        rc.cgContext.saveGState()
                        rc.cgContext.clip(to: clip)
                        img.draw(in: rect, blendMode: .normal, alpha: alpha)
                        rc.cgContext.restoreGState()
                    }
                    rc.cgContext.clip(to: CGRect(x: x + overlap, y: 0, width: img.size.width - overlap, height: h))
                    img.draw(in: rect)
                    rc.cgContext.restoreGState()
                }
            }
        }

        guard let ci = CIImage(image: stitched) else { return stitched }
        let xpanCI = cropToBody(ci, body: .xpan)
        guard let cg = ciContext.createCGImage(xpanCI, from: xpanCI.extent) else { return stitched }
        return UIImage(cgImage: cg)
    }

    // MARK: - Save to Photos Library (EXIF, Gainmap & Bulletproof DNG Support)

    func saveToPhotos(
        image: UIImage,
        exif: ExifMetadata,
        filterName: String,
        rawDngData: Data? = nil,
        allowGainmap: Bool = false,
        canPairRaw: Bool = false
    ) async throws -> Data {
        guard let cg = image.cgImage else {
            throw NSError(domain: "XPanLeica", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid image"])
        }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "XPanLeica", code: 11, userInfo: [NSLocalizedDescriptionKey: "JPEG encoder error"])
        }

        var meta = exif.rawProperties
        meta[kCGImagePropertyOrientation] = 1
        meta[kCGImageDestinationLossyCompressionQuality] = 0.97
        var tiff = (meta[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFSoftware] = "XPan Leica (\(filterName))"
        tiff[kCGImagePropertyTIFFOrientation] = 1
        meta[kCGImagePropertyTIFFDictionary] = tiff

        CGImageDestinationAddImage(dest, cg, meta as CFDictionary)
        // Only attach the original HDR gainmap when dimensions/aspect match the uncropped ISP frame
        if allowGainmap, let gainmapAux = exif.hdrGainmapAuxiliary {
            CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeHDRGainMap, gainmapAux as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "XPanLeica", code: 12, userInfo: [NSLocalizedDescriptionKey: "JPEG finalize error"])
        }

        let jpegData = outData as Data
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "XPanLeica", code: 13, userInfo: [NSLocalizedDescriptionKey: "Photos library permission denied"])
        }

        let fileStamp = UUID().uuidString.prefix(8)

        guard let dng = rawDngData, !dng.isEmpty else {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                let opts = PHAssetResourceCreationOptions()
                opts.uniformTypeIdentifier = UTType.jpeg.identifier
                opts.originalFilename = "XPAN_\(fileStamp).jpg"
                req.addResource(with: .photo, data: jpegData, options: opts)
            }
            return jpegData
        }

        // Apple PhotoKit requires RAW DNG resources to be supplied via a .dng fileURL (passing raw Data to .alternatePhoto
        // throws PHPhotosErrorDomain 3300/3302!). Also avoid pairing when XPan crop or a frame changed dimensions.
        let tempDir = FileManager.default.temporaryDirectory
        let tempDngURL = tempDir.appendingPathComponent("XPAN_\(UUID().uuidString).dng")
        defer {
            try? FileManager.default.removeItem(at: tempDngURL)
        }

        if canPairRaw {
            do {
                try dng.write(to: tempDngURL, options: .atomic)
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    let jpgOpts = PHAssetResourceCreationOptions()
                    jpgOpts.uniformTypeIdentifier = UTType.jpeg.identifier
                    jpgOpts.originalFilename = "XPAN_\(fileStamp).jpg"
                    req.addResource(with: .photo, data: jpegData, options: jpgOpts)

                    let rawOpts = PHAssetResourceCreationOptions()
                    rawOpts.uniformTypeIdentifier = "com.adobe.raw-image"
                    rawOpts.originalFilename = "XPAN_\(fileStamp).dng"
                    rawOpts.shouldMoveFile = true
                    req.addResource(with: .alternatePhoto, fileURL: tempDngURL, options: rawOpts)
                }
                return jpegData
            } catch {
                // Paired RAW+JPEG rejected by assetsd (e.g. dimension/metadata mismatch) -> fall back to separate JPEG + DNG assets.
                try? FileManager.default.removeItem(at: tempDngURL)
            }
        }

        // Guaranteed dual-asset save: developed JPEG first, then untouched DNG as a standalone RAW asset via fileURL.
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            let jpgOpts = PHAssetResourceCreationOptions()
            jpgOpts.uniformTypeIdentifier = UTType.jpeg.identifier
            jpgOpts.originalFilename = "XPAN_\(fileStamp).jpg"
            req.addResource(with: .photo, data: jpegData, options: jpgOpts)
        }

        do {
            try dng.write(to: tempDngURL, options: .atomic)
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                let rawOpts = PHAssetResourceCreationOptions()
                rawOpts.uniformTypeIdentifier = "com.adobe.raw-image"
                rawOpts.originalFilename = "XPAN_\(fileStamp).dng"
                rawOpts.shouldMoveFile = true
                req.addResource(with: .photo, fileURL: tempDngURL, options: rawOpts)
            }
        } catch {
            // JPEG is already safely saved; ignore rare standalone DNG rejections rather than failing the capture.
        }

        return jpegData
    }

    func extractExif(from data: Data) -> ExifMetadata {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return ExifMetadata()
        }
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let isos = exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int]
        let gainmapAux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) as? [AnyHashable: Any]
        return ExifMetadata(
            rawProperties: props,
            hdrGainmapAuxiliary: gainmapAux,
            make: tiff?[kCGImagePropertyTIFFMake] as? String,
            model: tiff?[kCGImagePropertyTIFFModel] as? String,
            lensModel: exif?[kCGImagePropertyExifLensModel] as? String,
            focal35: exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int,
            fNumber: exif?[kCGImagePropertyExifFNumber] as? Double,
            exposureTime: exif?[kCGImagePropertyExifExposureTime] as? Double,
            iso: isos?.first,
            dateTime: (exif?[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
        )
    }

    func decodeUpright(from data: Data, maxEdge: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if maxEdge < Int.max {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxEdge,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        } else {
            guard let ui = UIImage(data: data) else { return nil }
            if ui.imageOrientation == .up { return ui }
            let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
            return UIGraphicsImageRenderer(size: ui.size, format: fmt).image { _ in
                ui.draw(in: CGRect(origin: .zero, size: ui.size))
            }
        }
    }

    func renderThumbnail(baseImage: UIImage, entry: FilterEntry) -> UIImage? {
        guard let ci = CIImage(image: baseImage) else { return nil }
        var p = RenderParams()
        p.filterKey = entry.key
        let graded = applyGrading(to: ci, params: p, isPreview: true)
        guard let cg = ciContext.createCGImage(graded, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Internal Filter Builders

    private func applyLunaAi(to ci: CIImage, mode: Int, strength: Double, iso: Float, isPreview: Bool, statsOverride: LunaSceneStats?) -> CIImage {
        let cube: CubePayload?
        if let stats = statsOverride {
            cube = LunaAiEngine.shared.buildAdaptiveCube(mode: mode, stats: stats)
        } else if isPreview {
            // Non-blocking preview: use cached adaptive 17^3 cube immediately & refresh stats lazily (every 0.9s) on utility queue
            let now = CFAbsoluteTimeGetCurrent()
            cacheLock.lock()
            let cached = lastLunaCube
            let age = now - lastLunaStatsTime
            let busy = lunaAnalyzing
            if cached == nil || cached?.mode != mode {
                if let initial = LunaAiEngine.shared.buildAdaptiveCube(mode: mode, stats: LunaSceneStats()) {
                    lastLunaCube = (mode, initial)
                }
            }
            let currentCube = lastLunaCube?.cube
            let shouldRefresh = !busy && age >= 0.90
            if shouldRefresh {
                lunaAnalyzing = true
                lastLunaStatsTime = now
            }
            cacheLock.unlock()

            if shouldRefresh {
                let smallExtent = CGRect(x: 0, y: 0, width: 64, height: 64)
                let sx = 64.0 / max(1, ci.extent.width)
                let sy = 64.0 / max(1, ci.extent.height)
                let scaled = ci.transformed(
                    by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y)
                        .concatenating(CGAffineTransform(scaleX: sx, y: sy))
                )
                lunaStatsQueue.async { [weak self] in
                    guard let self = self else { return }
                    let stats: LunaSceneStats
                    if let cg = self.ciContext.createCGImage(scaled, from: smallExtent) {
                        stats = LunaAiEngine.shared.analyze(cgImage: cg, iso: iso)
                    } else {
                        stats = LunaSceneStats()
                    }
                    let built = LunaAiEngine.shared.buildAdaptiveCube(mode: mode, stats: stats)
                    self.cacheLock.lock()
                    if let b = built { self.lastLunaCube = (mode, b) }
                    self.lunaAnalyzing = false
                    self.cacheLock.unlock()
                }
            }
            cube = currentCube
        } else {
            cube = LunaAiEngine.shared.buildAdaptiveCube(mode: mode, stats: LunaSceneStats())
        }

        guard let c = cube else { return ci }
        return applyCube(to: ci, cube: c, strength: min(1.0, strength))
    }

    private func applyCube(to ci: CIImage, cube: CubePayload, strength: Double) -> CIImage {
        let f = CIFilter.colorCubeWithColorSpace()
        f.inputImage = ci
        f.cubeDimension = Float(cube.dimension)
        f.cubeData = cube.data
        f.colorSpace = colorSpace
        guard let graded = f.outputImage else { return ci }
        return blend(original: ci, filtered: graded, amount: strength)
    }

    /// Compiles exact XPanFilterMath (S-curve contrast, black lift, channel gains, temp/tint, saturation/mono,
    /// and quadratic shadow/highlight split-toning from Filters.kt) into a 17^3 GPU ColorCube.
    private func buildXPanCube(key: String, math m: XPanFilterMath) -> CubePayload {
        cacheLock.lock()
        if let existing = proceduralCubeCache[key] {
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()

        let contrast = m.c ?? 1.0
        let lift = m.l ?? 0.0
        let sat = m.s ?? 1.0
        let temp = m.t ?? 0.0
        let tint = m.i ?? 0.0
        let er = (m.r ?? 1.0) * (1.0 + 0.14 * temp) * (1.0 + 0.05 * tint)
        let eg = (m.g ?? 1.0) * (1.0 - 0.10 * tint)
        let eb = (m.b ?? 1.0) * (1.0 - 0.14 * temp) * (1.0 + 0.05 * tint)
        let mono = m.m ?? false
        let sr = (m.sr ?? 0) / 255.0, sg = (m.sg ?? 0) / 255.0, sb = (m.sb ?? 0) / 255.0
        let hr = (m.hr ?? 0) / 255.0, hg = (m.hg ?? 0) / 255.0, hb = (m.hb ?? 0) / 255.0
        let a = max(-1.0, min(1.0, (contrast - 1.0) * 2.5))

        @inline(__always)
        func curve(_ v: Float, _ gain: Float) -> Float {
            var x = max(0, min(1, v * gain))
            let s = x * x * (3.0 - 2.0 * x)
            x = x * (1.0 - a) + s * a
            return max(0, min(1, lift + x * (1.0 - lift)))
        }

        let dim = 17
        var floats = [Float](repeating: 1.0, count: dim * dim * dim * 4)
        var dst = 0
        let inv: Float = 1.0 / 16.0
        for bi in 0..<dim {
            let b0 = Float(bi) * inv
            for gi in 0..<dim {
                let g0 = Float(gi) * inv
                for ri in 0..<dim {
                    let r0 = Float(ri) * inv
                    var rr = curve(r0, er)
                    var gg = curve(g0, eg)
                    var bb = curve(b0, eb)
                    let l = 0.2113 * rr + 0.7148 * gg + 0.0742 * bb
                    if mono {
                        rr = l; gg = l; bb = l
                    } else if abs(sat - 1.0) > 0.001 {
                        rr = max(0, min(1, l + (rr - l) * sat))
                        gg = max(0, min(1, l + (gg - l) * sat))
                        bb = max(0, min(1, l + (bb - l) * sat))
                    }
                    let ws = (1.0 - l) * (1.0 - l)
                    let wh = l * l
                    rr = max(0, min(1, rr + ws * sr + wh * hr))
                    gg = max(0, min(1, gg + ws * sg + wh * hg))
                    bb = max(0, min(1, bb + ws * sb + wh * hb))
                    floats[dst] = rr
                    floats[dst + 1] = gg
                    floats[dst + 2] = bb
                    floats[dst + 3] = 1.0
                    dst += 4
                }
            }
        }

        let payload = CubePayload(dimension: dim, data: floats.withUnsafeBufferPointer { Data(buffer: $0) })
        cacheLock.lock()
        proceduralCubeCache[key] = payload
        cacheLock.unlock()
        return payload
    }

    private func applyLeicaPreset(
        to ci: CIImage,
        preset: String,
        strength: Double,
        isLowLight: Bool = false,
        metrics: LeicaSceneMetrics = LeicaSceneMetrics(),
        zoomRatio: Float = 1.0,
        isPreview: Bool = false
    ) -> CIImage {
        let t = Float(max(0, min(1, strength)))
        func mix(_ v: Float) -> Float { 1.0 + (v - 1.0) * t }
        var out = ci
        switch preset {
        case "leica_authentic":
            return applyAuthenticLeicaApkLook(to: ci, isVibrant: false, strength: strength, isLowLight: isLowLight, metrics: metrics, zoomRatio: zoomRatio, isPreview: isPreview)
        case "leica_vibrant":
            return applyAuthenticLeicaApkLook(to: ci, isVibrant: true, strength: strength, isLowLight: isLowLight, metrics: metrics, zoomRatio: zoomRatio, isPreview: isPreview)
        case "leica_sepia":
            let sep = CIFilter.sepiaTone()
            sep.inputImage = out; sep.intensity = 0.78 * t
            out = sep.outputImage ?? out
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.16)
            out = cc.outputImage ?? out
        case "leica_blue":
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.16); cc.saturation = mix(0.28)
            out = cc.outputImage ?? out
            let tt = CIFilter.temperatureAndTint()
            tt.inputImage = out; tt.neutral = CIVector(x: 6500, y: 0); tt.targetNeutral = CIVector(x: CGFloat(6500 + 2800 * t), y: 0)
            out = tt.outputImage ?? out
        case "leica_m9":
            if let m9 = LutCatalog.shared.loadBundledCube(fileName: "m9_ccd_classic.png") {
                return applyCube(to: out, cube: m9, strength: strength)
            }
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.26); cc.saturation = mix(1.32)
            out = cc.outputImage ?? out
        case "leica_90_soft":
            let cc = CIFilter.colorControls()
            cc.inputImage = out; cc.contrast = mix(1.02); cc.saturation = mix(0.92); cc.brightness = 0.02 * t
            out = cc.outputImage ?? out
        default:
            break
        }
        return out
    }

    /// Dual-radius colored highlight halation (FilmFx.kt) composited with Screen blend mode.
    private func applyHalation(to ci: CIImage, strength: Double, rgb: (Float, Float, Float), extent: CGRect) -> CIImage {
        let thresh = CIFilter.colorMatrix()
        thresh.inputImage = ci
        let gain: CGFloat = 2.8
        let bias: CGFloat = -1.85
        thresh.rVector = CIVector(x: gain * CGFloat(rgb.0), y: 0, z: 0, w: 0)
        thresh.gVector = CIVector(x: 0, y: gain * CGFloat(rgb.1), z: 0, w: 0)
        thresh.bVector = CIVector(x: 0, y: 0, z: gain * CGFloat(rgb.2), w: 0)
        thresh.biasVector = CIVector(x: bias * CGFloat(rgb.0), y: bias * CGFloat(rgb.1), z: bias * CGFloat(rgb.2), w: 0)
        guard let hi = thresh.outputImage?.cropped(to: extent) else { return ci }

        let baseRadius = Float(max(4.0, max(extent.width, extent.height) * 0.012))
        let blurNear = CIFilter.gaussianBlur()
        blurNear.inputImage = hi.clampedToExtent()
        blurNear.radius = baseRadius
        let blurFar = CIFilter.gaussianBlur()
        blurFar.inputImage = hi.clampedToExtent()
        blurFar.radius = baseRadius * 2.8

        guard let nearImg = blurNear.outputImage?.cropped(to: extent),
              let farImg = blurFar.outputImage?.cropped(to: extent) else { return ci }

        let add = CIFilter.additionCompositing()
        add.inputImage = nearImg
        add.backgroundImage = farImg
        guard let combinedGlow = add.outputImage?.cropped(to: extent) else { return ci }

        let scaleMat = CIFilter.colorMatrix()
        scaleMat.inputImage = combinedGlow
        let s = CGFloat(min(1.0, strength) * 0.55)
        scaleMat.rVector = CIVector(x: s, y: 0, z: 0, w: 0)
        scaleMat.gVector = CIVector(x: 0, y: s, z: 0, w: 0)
        scaleMat.bVector = CIVector(x: 0, y: 0, z: s, w: 0)
        guard let scaledGlow = scaleMat.outputImage?.cropped(to: extent) else { return ci }

        let screen = CIFilter.screenBlendMode()
        screen.inputImage = scaledGlow
        screen.backgroundImage = ci
        return (screen.outputImage ?? ci).cropped(to: extent)
    }

    private func applyFilmGrain(to ci: CIImage, strength: Double, extent: CGRect) -> CIImage {
        guard let noise = CIFilter.randomGenerator().outputImage?.cropped(to: extent) else { return ci }
        let mono = CIFilter.colorControls()
        mono.inputImage = noise
        mono.saturation = 0
        mono.contrast = 1.18
        guard let gImg = mono.outputImage else { return ci }

        let alpha = CIFilter.colorMatrix()
        alpha.inputImage = gImg
        alpha.aVector = CIVector(x: 0, y: 0, z: 0, w: CGFloat(strength * 0.16))
        guard let faded = alpha.outputImage else { return ci }

        let blend = CIFilter.softLightBlendMode()
        blend.inputImage = faded
        blend.backgroundImage = ci
        return (blend.outputImage ?? ci).cropped(to: extent)
    }

    private func blend(original: CIImage, filtered: CIImage, amount: Double) -> CIImage {
        if amount >= 0.998 { return filtered }
        if amount <= 0.002 { return original }
        let dissolve = CIFilter.dissolveTransition()
        dissolve.inputImage = original
        dissolve.targetImage = filtered
        dissolve.time = Float(amount)
        return dissolve.outputImage ?? filtered
    }
}
