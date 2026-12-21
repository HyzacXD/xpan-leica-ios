import Foundation
import Darwin
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Photos
import UniformTypeIdentifiers
import Vision
import Accelerate
import simd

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
    /// Night RAW Burst (`SoftwareRaw`): clean 16-bit linear RAW with zero local tone-mapping & minimal NR so multi-frame stacking preserves real photons!
    case nightRaw
}

/// Complete leica.apk processing pipeline routing for ALL 251 filters strictly matching porting_spec.md §3.4.
enum LeicaFilterPipeline: Equatable {
    case original
    case m9Legendary
    case m9Vibrant
    case m3Monopan
    case leicaAuthentic
    case leicaVibrant
    case leicaM9CCD
    case leicaColorV3(Int)
    case leicaColorM9Bin      // l_cls, l_cnt, l_chr, l_etn, l_brs, l_tel -> Cube + LeicaParams(M9, 0.18/0.35)
    case leicaCvBixi          // cv_bixi_common/night -> Cube + LeicaDaylight(0.45) + LeicaParams(M9, 0.25/0.55) + IpeAe(0.22)
    case leicaPreset          // leica_sepia, leica_blue, leica_90_soft -> Cube or preset fallback (no bin)
    case monochromeCube       // l_ia, bw_nat, bw_hc, eff_tbw, norm_classic_mono, norm_h400, pstyle_bw -> Cube + Madrid
    case xpanMono             // xpan_mono, xpan_trix400 -> XPanCube + M3Mono.convert
    case cameraLookCLU1       // 23 cl_* -> CLU1 tetrahedral + ToneMath.film (no M10-R bin, no doubled Madrid vignette)
    case portraitLeica        // Portrait -> Cube + LeicaParams(M9, "protrait") + Vision person mask + Madrid
    case aiSceneLeica(String) // AI Scenes -> Cube + LeicaParams(M9, mappedScene, 0.18/0.35) + Madrid
    case cubeMadrid           // Film, Cinematic, Lighting, Standard, XPan color -> Cube + Madrid (no LeicaParams bin!)
    case customUserCube       // Imported .cube -> pure user 3D LUT without unrequested shading
    case logProfile
    case hdrToneIpe
    case proPaletteDetent

    var badge: String? {
        switch self {
        case .original: return nil
        case .m9Legendary, .m9Vibrant, .leicaM9CCD: return "M9"
        case .m3Monopan, .xpanMono: return "M3"
        case .leicaAuthentic, .leicaVibrant, .leicaColorM9Bin, .leicaCvBixi, .leicaPreset: return "LEICA"
        case .monochromeCube: return "MONO"
        case .leicaColorV3: return "V3"
        case .cameraLookCLU1: return "LOOK"
        case .portraitLeica: return "PORTRAIT"
        case .aiSceneLeica: return "SCENE"
        case .cubeMadrid: return nil
        case .customUserCube: return "CUBE"
        case .logProfile: return "LOG"
        case .hdrToneIpe: return "HDR"
        case .proPaletteDetent: return "PRO"
        }
    }

    var shortDescription: String {
        switch self {
        case .original: return "Natural camera output"
        case .m9Legendary: return "Legendary M9 colors"
        case .m9Vibrant: return "Vivid M9 punch"
        case .m3Monopan: return "Classic silver-halide B&W"
        case .leicaAuthentic: return "Deep Leica contrast"
        case .leicaVibrant: return "Bright, vivid Leica color"
        case .leicaM9CCD: return "Classic M9 CCD tones"
        case .leicaColorV3: return "Adaptive Leica color"
        case .leicaColorM9Bin: return "Signature Leica look"
        case .leicaCvBixi: return "Classic Leica daylight"
        case .leicaPreset: return "Classic Leica preset"
        case .monochromeCube: return "Pure monochrome tones"
        case .xpanMono: return "Dramatic panoramic B&W"
        case .cameraLookCLU1: return "Classic camera color"
        case .portraitLeica: return "Soft portrait tones"
        case .aiSceneLeica: return "Scene-tuned color"
        case .cubeMadrid: return "Classic color grade"
        case .customUserCube: return "Custom .cube LUT"
        case .logProfile: return "Clean log conversion"
        case .hdrToneIpe: return "Expanded dynamic range"
        case .proPaletteDetent: return "Subtle tonal preset"
        }
    }

    /// Maps every filter in `catalog.json` (plus custom `.cube`) strictly per porting_spec.md §3.4.
    static func resolve(for entry: FilterEntry, isLowLight: Bool = false) -> LeicaFilterPipeline {
        let key = entry.key
        if key == "original" || entry.preset == "original" { return .original }
        if entry.customURL != nil { return .customUserCube }
        if entry.aiMode == LeicaApkEngine.modeM9Legendary { return .m9Legendary }
        if entry.aiMode == LeicaApkEngine.modeM9Vibrant { return .m9Vibrant }
        if entry.aiMode == LeicaApkEngine.modeM3Monopan { return .m3Monopan }
        if key == "leica_authentic" || entry.preset == "leica_authentic" { return .leicaAuthentic }
        if key == "leica_vibrant" || entry.preset == "leica_vibrant" { return .leicaVibrant }
        if key == "leica_m9" || entry.preset == "leica_m9" || key.hasPrefix("m9_ccd_") { return .leicaM9CCD }
        if key.hasPrefix("lv3_"), let num = Int(key.dropFirst(4)), (1...5).contains(num) {
            return .leicaColorV3(num - 1)
        }
        if key.hasPrefix("cl_") { return .cameraLookCLU1 }

        // XPan monochrome -> XPanCube + M3Mono.convert (§3.4)
        if key == "xpan_mono" || key == "xpan_trix400" || (entry.xpan?.m == true) {
            return .xpanMono
        }

        // Pure B&W LUTs -> Cube + Madrid only (never apply color m3.bin LUT after a mono cube!)
        let monoCubeKeys: Set<String> = [
            "l_ia", "bw_nat", "bw_hc", "eff_tbw", "norm_classic_mono", "norm_h400", "pstyle_bw"
        ]
        if monoCubeKeys.contains(key) {
            return .monochromeCube
        }

        // Leica l_* color display LUTs -> Cube + LeicaParams(M9, 0.18/0.35) (§3.4)
        if ["l_cls", "l_cnt", "l_chr", "l_etn", "l_brs", "l_tel"].contains(key) {
            return .leicaColorM9Bin
        }

        // Leica CV-Bixi -> Cube + LeicaDaylight(0.45) + LeicaParams(M9, 0.25/0.55) + IpeAe(0.22) (§3.4)
        if ["cv_bixi_common", "cv_bixi_night"].contains(key) {
            return .leicaCvBixi
        }

        // Leica standalone optical presets (no .bin shading per §3.4)
        if ["leica_sepia", "leica_blue", "leica_90_soft"].contains(key) {
            return .leicaPreset
        }

        // Log & Pro technical profiles
        if key.hasPrefix("log_") { return .logProfile }
        if key == "hdr_tone" { return .hdrToneIpe }
        if key.hasPrefix("n_tone_") || key.hasPrefix("n_vib_") || key.hasPrefix("n_temp_") || key.hasPrefix("n_tune_") {
            return .proPaletteDetent
        }

        // Portrait (Cube + Vision Person Mask + Madrid — no M9 bin per porting_spec.md §3.4)
        if entry.cat == "Portrait" || key.hasPrefix("pstyle_") || key.hasPrefix("pstar_") || key.hasPrefix("mk_") || key.hasPrefix("lt2_") {
            return .portraitLeica
        }

        // AI Scenes -> exact 5-class mapping inside leica_filter_param_m9_snapshot.bin per porting_spec.md §3.4:
        // plants -> plants, food -> food, sunrise_sunset -> sunrise_sunset, night -> night, human -> protrait, else common.
        if entry.cat == "AI Scenes" || key.hasPrefix("scene_") {
            let mappedScene: String
            switch key {
            case "scene_green_plants": mappedScene = "plants"
            case "scene_food":         mappedScene = "food"
            case "scene_sunrise_sunset": mappedScene = "sunrise_sunset"
            case "scene_night":        mappedScene = "night"
            case "scene_human":        mappedScene = "protrait" // Exact verbatim spelling in leica_filter_param_m9_snapshot.bin!
            default:                   mappedScene = "common"
            }
            return .aiSceneLeica(mappedScene)
        }

        // Film (21), Cinematic (20), Lighting (15), Standard (51), XPan color (11) -> Cube + Madrid ONLY (§3.4)
        return .cubeMadrid
    }
}

final class ImagePipeline {
    static let shared = ImagePipeline()

    let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let linearColorSpace = CGColorSpace(name: CGColorSpace.linearSRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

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
            // Note: lens correction resamples the demosaiced image prior to multi-frame stacking so handheld warps align cleanly.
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

        case .nightRaw:
            // SoftwareRaw Night Burst: unboosted linear sensor development (boosts, local tone-mapping, sharpening,
            // contrast, gamut mapping, and luminance NR zeroed; a tiny 0.15 chroma NR floor suppresses raw Bayer color
            // confetti on short stacks while preserving 100% linear luminance photons).
            rawFilter.isGamutMappingEnabled = false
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
                // Tiny floor (0.15) suppresses raw Bayer chroma confetti on short stacks while preserving 100% linear luminance photons
                rawFilter.colorNoiseReductionAmount = 0.15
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
            guard let out = rawFilter.outputImage else { return nil }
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
        to ungraded: CIImage,
        params: RenderParams,
        iso: Float = 100,
        isPreview: Bool = false,
        statsOverride: LunaSceneStats? = nil
    ) -> CIImage {
        // Virtual aperture (bokeh + sunstars) happens "in the lens", before any color science. No-op when off.
        var input = params.aperture.enabled
            ? ApertureEngine.shared.apply(to: ungraded, params: params.aperture, iso: iso, exposureSec: params.exposureSec, lensAperture: params.lensAperture, isPreview: isPreview)
            : ungraded
        // After the aperture, so changing the exposure never changes which spots count as lamps
        if abs(params.exposureEV) > 0.005 { input = applyExposure(params.exposureEV, to: input) }

        // Fast zero-overhead pass-through when Original with no overlays/adjustments/Authentic Lighting (except full-res night stack!)
        if !params.isNightStack && params.filterKey == "original" && params.leicaStyle == .off && !params.authenticLighting && params.palette.isNeutral && params.adjust.isZero {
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
        let unitStrength = min(1.0, scaledStrength)
        let isLowLight = (params.sceneTier == .dim || params.sceneTier == .dark || iso >= 640)
        let pipeline = LeicaFilterPipeline.resolve(for: entry, isLowLight: isLowLight)
        let metrics = LeicaApkEngine.shared.analyzeScene(
            ci,
            iso: iso,
            exposureSec: params.exposureSec,
            aperture: 1.8
        )

        // 0. Quality80 head — runs ONCE (porting_spec.md §0.12 / §1.3):
        //    Night stacks run QualityPass.finish (ChromaPass + Y-gated LowLightPass + SpatialPass.detail);
        //    other full-res high-ISO/dim captures run QualityPass.tonePrepare (ChromaPass + LowLightPass).
        if !isPreview && pipeline != .logProfile && pipeline != .customUserCube {
            if params.isNightStack {
                ci = LeicaQuality80Engine.shared.applyQualityFinish(to: ci, iso: iso, metrics: metrics, recoverDetail: true)
            } else if iso >= 360.0 || isLowLight {
                ci = LeicaQuality80Engine.shared.applyChromaAndLowLightPass(to: ci, iso: iso, metrics: metrics)
            }
        }
        // Snapshot pre-grade/pre-shoulder reference for post-night LeicaDynamicRange (exact §1.3 luminance pairing!)
        let preGradeRef = ci

        // 1. Primary Filter — strictly routed per porting_spec.md §3.4 (no unrequested over-grading!)
        var ranNightShoulder = false
        var ranPersonMask = false
        var ranLeicaStyleCore = false

        if scaledStrength > 0.002 {
            switch pipeline {
            case .original:
                break

            case .m9Legendary, .m9Vibrant, .m3Monopan:
                ranLeicaStyleCore = true
                let aiMode = entry.aiMode ?? (pipeline == .m3Monopan ? LeicaApkEngine.modeM3Monopan : (pipeline == .m9Vibrant ? LeicaApkEngine.modeM9Vibrant : LeicaApkEngine.modeM9Legendary))
                if let customEngine = customNeuralStyleEngine, customEngine.isLoaded {
                    ci = customEngine.apply(to: ci, strength: unitStrength, iso: iso, isPreview: isPreview)
                } else {
                    ci = LeicaApkEngine.shared.applyLeicaNeuralLook(
                        to: ci,
                        mode: aiMode,
                        strength: unitStrength,
                        iso: iso,
                        exposureSec: params.exposureSec,
                        aperture: 1.8,
                        zoomRatio: params.zoomRatio,
                        isPreview: isPreview,
                        applyInternalMadrid: false
                    )
                }

            case .leicaAuthentic, .leicaVibrant:
                ranLeicaStyleCore = true
                let isVib = (pipeline == .leicaVibrant)
                ci = applyAuthenticLeicaApkLook(
                    to: ci,
                    isVibrant: isVib,
                    strength: unitStrength,
                    isLowLight: isLowLight,
                    metrics: metrics,
                    iso: iso,
                    zoomRatio: params.zoomRatio,
                    isPreview: isPreview
                )

            case .leicaM9CCD:
                // Spec §3.4: leica_m9 & m9_ccd_* -> Cube(m9_ccd_*.png) (distinct from Neural M9; no extra FilmInput/B43/bin stacking)
                if let cube = LutCatalog.shared.loadCube(for: entry) ?? LutCatalog.shared.loadBundledCube(fileName: "m9_ccd_classic.png") {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }

            case .leicaColorV3(let v3Mode):
                // Spec §3.4 (H-F2): single science — SceneTransfer profile cube on full-res (PNG cube xor SceneTransfer), PNG on preview!
                if isPreview {
                    if let cube = LutCatalog.shared.loadCube(for: entry) {
                        ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                    }
                } else {
                    let refGraded = SceneColorTransferAndReferenceEngine.shared.applyAdaptiveReferenceTone(
                        to: ci,
                        metrics: metrics,
                        strength: unitStrength,
                        isPreview: false,
                        forcedProfile: v3Mode
                    )
                    ci = refGraded
                }

            case .leicaColorM9Bin:
                // Spec §3.4: l_cls, l_cnt, l_chr, l_etn, l_brs, l_tel -> Cube(l_*.png) -> LeicaParams(M9, lut 0.18, shade 0.35)
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }
                if !isPreview {
                    if let sh = LeicaParamsShadingEngine.shared.applyAdaptiveLookupAndShading(
                        to: ci,
                        profile: .m9,
                        metrics: metrics,
                        zoomRatio: params.zoomRatio,
                        sceneName: isLowLight ? "night" : "common",
                        applyShading: true,
                        lutStrength: Float(0.18 * unitStrength),
                        shadingStrength: Float(0.35 * unitStrength)
                    ) {
                        ci = sh
                    }
                }

            case .leicaCvBixi:
                // Spec §3.4: cv_bixi_common/night -> Cube -> LeicaDaylight(false) @ 0.45 -> LeicaParams(M9, 0.25/0.55) -> IpeAe(0.22)
                ranLeicaStyleCore = true
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }
                if let dl = LeicaApkEngine.shared.applyLeicaDaylight(to: ci, metrics: metrics, isVibrant: false) {
                    ci = blend(original: ci, filtered: dl, amount: 0.45 * unitStrength)
                }
                if !isPreview {
                    if let sh = LeicaParamsShadingEngine.shared.applyAdaptiveLookupAndShading(
                        to: ci,
                        profile: .m9,
                        metrics: metrics,
                        zoomRatio: params.zoomRatio,
                        sceneName: (entry.key == "cv_bixi_night" || isLowLight) ? "night" : "common",
                        applyShading: true,
                        lutStrength: Float(0.25 * unitStrength),
                        shadingStrength: Float(0.55 * unitStrength)
                    ) {
                        ci = sh
                    }
                    ci = LeicaIpeAeEngine.shared.applyIpeColorAndGamma(to: ci, metrics: metrics, zoomRatio: params.zoomRatio, strength: Float(0.22 * unitStrength))
                }

            case .leicaPreset:
                // Spec §3.4: leica_sepia, leica_blue, leica_90_soft -> Cube if present else preset fallback (no LeicaParams bin)
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                } else if let preset = entry.preset, preset != "original" {
                    ci = applyLeicaPreset(to: ci, preset: preset, strength: unitStrength, isLowLight: isLowLight, metrics: metrics, iso: iso, zoomRatio: params.zoomRatio, isPreview: isPreview)
                }

            case .monochromeCube:
                // Spec §3.4: l_ia, bw_nat, bw_hc, eff_tbw, norm_classic_mono, norm_h400, pstyle_bw -> Cube -> Madrid (no color m3.bin LUT tint!)
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }

            case .xpanMono:
                // Spec §3.4: xpan_mono, xpan_trix400 -> XPanCube -> M3Mono.convert
                if let xpan = entry.xpan {
                    let cube = buildXPanCube(key: entry.key, math: xpan)
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                } else if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }
                if !isPreview, let mono = LeicaApkEngine.shared.applyM3Mono(to: ci, grainScale: Float(0.45 * unitStrength)) {
                    ci = blend(original: ci, filtered: mono, amount: unitStrength)
                }

            case .cameraLookCLU1:
                // Spec §0.9 / §3.4 (C-F1 + H-F1): single-pass CLU1 tetrahedral + curves + intensify + ToneMath.film!
                // PNG cube is strictly a fallback when the bundled CLU1 file fails to load; no M10-R shading!
                if CameraLookToneEngine.shared.loadCLU1Table(for: entry.key) != nil {
                    ci = CameraLookToneEngine.shared.applyCameraLookTone(
                        to: ci,
                        filterKey: entry.key,
                        strength: unitStrength,
                        isPreview: isPreview,
                        useBundledCLU1: true
                    )
                } else {
                    if let fallbackCube = LutCatalog.shared.loadCube(for: entry) {
                        ci = applyCube(to: ci, cube: fallbackCube, strength: unitStrength)
                    }
                    ci = CameraLookToneEngine.shared.applyCameraLookTone(
                        to: ci,
                        filterKey: entry.key,
                        strength: unitStrength,
                        isPreview: isPreview,
                        useBundledCLU1: false
                    )
                }

            case .portraitLeica:
                // Spec §3.4 (C-F2): Portrait = Cube -> LeicaQuality person-masked finish -> Madrid (no M9 bin!)
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                } else if let xpan = entry.xpan {
                    let cube = buildXPanCube(key: entry.key, math: xpan)
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }
                if !isPreview {
                    ci = LeicaQuality80Engine.shared.applyPersonMaskedFinish(
                        original: originalInput,
                        graded: ci,
                        subjectLightLift: Float(0.08 * unitStrength),
                        skinProtectStrength: Float(0.32 * unitStrength),
                        isPreview: false
                    )
                    ranPersonMask = true
                }

            case .aiSceneLeica(let mappedScene):
                // Spec §3.4: Cube(scene_*.png) -> LeicaParams(M9, mappedScene, lut 0.18, shade 0.35) -> Madrid
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }
                if !isPreview {
                    if let sh = LeicaParamsShadingEngine.shared.applyAdaptiveLookupAndShading(
                        to: ci,
                        profile: .m9,
                        metrics: metrics,
                        zoomRatio: params.zoomRatio,
                        sceneName: mappedScene,
                        applyShading: true,
                        lutStrength: Float(0.18 * unitStrength),
                        shadingStrength: Float(0.35 * unitStrength)
                    ) {
                        ci = sh
                    }
                }

            case .cubeMadrid:
                // Spec §3.4 (C-F2): Film, Cinematic, Lighting, Standard, XPan color -> Cube -> Madrid ONLY (no LeicaParams bin!)
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                } else if let xpan = entry.xpan {
                    let cube = buildXPanCube(key: entry.key, math: xpan)
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }
                if !isPreview && entry.key == "hdr_flower" {
                    // Explicit per porting_spec.md §3.4 line 524: `hdr_flower: Cube -> NightShoulder(force)`
                    ci = CameraLookToneEngine.shared.applyNightHighlightsShoulder(to: ci, metrics: metrics, force: true)
                    ranNightShoulder = true
                }

            case .customUserCube:
                // Respect imported user .cube LUT cleanly with zero unrequested Leica shading!
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }

            case .logProfile:
                // Technical Log profile: pure 3D LUT without FilmInput/Daylight interference
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }

            case .hdrToneIpe:
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }
                if !isPreview {
                    ci = LeicaIpeAeEngine.shared.applyIpeColorAndGamma(to: ci, metrics: metrics, zoomRatio: params.zoomRatio, strength: Float(0.35 * unitStrength))
                }

            case .proPaletteDetent:
                // Spec §3.4 / §3.5 (H-F3): use the catalog-derived n_*.png LUT directly (no invented constants, no double stacking!).
                if let cube = LutCatalog.shared.loadCube(for: entry) {
                    ci = applyCube(to: ci, cube: cube, strength: unitStrength)
                }
            }
        }

        // 2. Global Leica Style Processing (Genuine leica.apk FilmInput + B43 + LeicaDaylight + M9.bin + IPE!)
        // Avoid double-applying if primary filter already runs a core Leica M9/Authentic/Vibrant pipeline.
        if effectiveLeicaStyle == .authentic && !ranLeicaStyleCore {
            ci = applyAuthenticLeicaApkLook(to: ci, isVibrant: false, strength: 0.90, isLowLight: isLowLight, metrics: metrics, iso: iso, zoomRatio: params.zoomRatio, isPreview: isPreview)
        } else if effectiveLeicaStyle == .vibrant && !ranLeicaStyleCore {
            ci = applyAuthenticLeicaApkLook(to: ci, isVibrant: true, strength: 0.90, isLowLight: isLowLight, metrics: metrics, iso: iso, zoomRatio: params.zoomRatio, isPreview: isPreview)
        }

        // 2B. Dedicated Authentic Lighting Pipeline (DSLR Fixed-Exposure S-Curve + Optical Depth + Vision Person Mask!)
        if params.authenticLighting {
            ci = applyAuthenticLightingPipeline(
                to: ci,
                original: originalInput,
                metrics: metrics,
                iso: iso,
                zoomRatio: params.zoomRatio,
                isPreview: isPreview,
                skipPersonMask: ranPersonMask
            )
        }

        // 2C. Single unified NightHighlights.shoulder (porting_spec.md §0.10 / §1.3 / §3.4 — C-N3 + C-F3):
        //     Runs AT MOST ONCE across Authentic, Authentic Lighting, Night Stack, and all non-Log dark scenes!
        if !isPreview && !ranNightShoulder && pipeline != .logProfile && pipeline != .customUserCube && (pipeline != .original || params.isNightStack) {
            ci = CameraLookToneEngine.shared.applyNightHighlightsShoulder(to: ci, metrics: metrics)
            ranNightShoulder = true
        }

        // 2D. Single unified LeicaDynamicRange for Night Stacks (porting_spec.md §1.3 — paired against pre-shoulder reference!)
        if !isPreview && params.isNightStack && pipeline != .logProfile {
            ci = LeicaQuality80Engine.shared.applyLeicaDynamicRange(graded: ci, reference: preGradeRef, strength: 0.85)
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

        // 4. Manual Pro Color Adjustments — exact leica.apk PaletteValues.pixel Metal kernel (porting_spec.md §3.5)!
        if abs(effectiveAdjust.contrast) > 0.5 || abs(effectiveAdjust.saturation) > 0.5 ||
           abs(effectiveAdjust.temperature) > 0.5 || abs(effectiveAdjust.tint) > 0.5 {
            ci = LeicaQuality80Engine.shared.applyPaletteValues(
                to: ci,
                saturation: Float(effectiveAdjust.saturation),
                contrast: Float(effectiveAdjust.contrast),
                temperature: Float(effectiveAdjust.temperature),
                tint: Float(effectiveAdjust.tint)
            )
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
        // CameraLook cl_* already renders its exact ToneMath.film vignette (C-F1: never double with catalog Madrid vignette!)
        let catalogVig: Double = (pipeline == .cameraLookCLU1) ? 0.0 : (entry.defaultVignette * min(1.0, scaledStrength) * 1.4)
        // Take max() once so Neural + Global Style + Authentic Lighting NEVER stack Madrid twice!
        let baseVig: Double = max(max(neuralVig, catalogVig), max(styleVig, authLightVig))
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
        isPreview: Bool,
        skipPersonMask: Bool = false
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
                profile: .m9,
                metrics: metrics,
                zoomRatio: zoomRatio,
                sceneName: "common",
                applyShading: true,
                lutStrength: 0.14,
                shadingStrength: 0.45
            ) {
                ci = sh
            }
            // Note: NightHighlights.shoulder runs once in stage 2C of applyGrading (C-F3).
        }

        // 3. Vision Person-Masked DSLR Separation (never double-apply if portrait pipeline already masked!)
        if !skipPersonMask {
            ci = LeicaQuality80Engine.shared.applyPersonMaskedFinish(
                original: original,
                graded: ci,
                subjectLightLift: 0.03,
                skinProtectStrength: 0.28,
                isPreview: isPreview
            )
        }
        return ci
    }

    // MARK: - Authentic leica.apk Pipeline (Full-Res: FilmInput + B43Tone + LeicaDaylight + M9.bin + IPE + NightShoulder; Preview: Fast cv_bixi + Daylight)

    private func applyAuthenticLeicaApkLook(
        to ci: CIImage,
        isVibrant: Bool,
        strength: Double,
        isLowLight: Bool,
        metrics: LeicaSceneMetrics,
        iso: Float = 100,
        zoomRatio: Float,
        isPreview: Bool
    ) -> CIImage {
        var out = ci
        if isPreview {
            // Fast 60fps preview proxy: cv_bixi_* LUT + exact LeicaDaylight + optional PreviewLmLook(3)
            let baseLutName = isLowLight ? "cv_bixi_night.png" : "cv_bixi_common.png"
            if let cvCube = LutCatalog.shared.loadBundledCube(fileName: baseLutName) {
                out = applyCube(to: out, cube: cvCube, strength: isVibrant ? strength * 0.55 : strength)
            }
            if let dl = LeicaApkEngine.shared.applyLeicaDaylight(to: out, metrics: metrics, isVibrant: isVibrant) {
                out = blend(original: out, filtered: dl, amount: isVibrant ? strength * 0.55 : strength * 0.45)
            }
            if isVibrant, let pv = LeicaApkEngine.shared.applyPreviewLmLook(to: out, mode: 3, strength: Float(strength * 0.35)) {
                out = pv
            }
            return out
        }

        // Full-res Authentic / Vibrant per porting_spec.md §3.4 (replaces PNG primary with full leica.apk engine!)
        if let pre = LeicaApkEngine.shared.applyFilmInput(to: out, metrics: metrics, iso: iso, mono: false) {
            out = blend(original: out, filtered: pre, amount: strength * 0.85)
        }
        if let b43 = LeicaApkEngine.shared.b43Cube {
            out = applyCube(to: out, cube: b43, strength: strength * (isVibrant ? 0.65 : 0.85))
        }
        if let dl = LeicaApkEngine.shared.applyLeicaDaylight(to: out, metrics: metrics, isVibrant: isVibrant) {
            out = blend(original: out, filtered: dl, amount: strength * (isVibrant ? 0.85 : 0.78))
        }
        if let sh = LeicaParamsShadingEngine.shared.applyAdaptiveLookupAndShading(
            to: out,
            profile: .m9,
            metrics: metrics,
            zoomRatio: zoomRatio,
            sceneName: isLowLight ? "night" : "common",
            applyShading: true,
            lutStrength: Float((isVibrant ? 0.18 : 0.25) * strength),
            shadingStrength: Float((isVibrant ? 0.35 : 0.55) * strength)
        ) {
            out = sh
        }
        out = LeicaIpeAeEngine.shared.applyIpeColorAndGamma(to: out, metrics: metrics, zoomRatio: zoomRatio, strength: Float(0.22 * strength))
        // Note: NightHighlights.shoulder runs once in stage 2C of applyGrading (C-F3).
        return out
    }

    /// True photographic stops. The working space is gamma-encoded, so the gain is applied between explicit conversions.
    private func applyExposure(_ ev: Double, to ci: CIImage) -> CIImage {
        let gain = CIFilter.exposureAdjust()
        gain.inputImage = ci.applyingFilter("CISRGBToneCurveToLinear")
        gain.ev = Float(ev)
        guard let out = gain.outputImage else { return ci }
        return out.applyingFilter("CILinearToSRGBToneCurve").cropped(to: ci.extent)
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
        if let f = exif.fNumber, f > 0 { effectiveParams.lensAperture = f }
        effectiveParams.aperture.metricDepth = exif.metricDepth
        effectiveParams.aperture.depthZoom = exif.depthZoom
        if exif.focusMirrored { effectiveParams.aperture = effectiveParams.aperture.mirroredFocus() }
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
        // Always orient the crop along the LONG edge of the captured frame (including XPan 65:24):
        // - Landscape capture (width > height): XPan 65:24 uses the full sensor width (e.g. 4032x1488)
        // - Portrait capture (height > width): XPan 24:65 uses the full sensor height (e.g. 1488x4032),
        //   matching the 90°-rotated long-edge viewfinder 1:1.
        // - 1:1 is always square.
        let target: CGFloat
        if body == .ratio11 {
            target = 1.0
        } else {
            target = r.height > r.width ? (1.0 / ratio) : ratio
        }
        var cw = r.width
        var ch = cw / target
        if ch > r.height {
            ch = r.height
            cw = ch * target
        }
        // L5: Clamp rounded crop dimensions and origin strictly within source bounds so rounding never exceeds `r` by 0.5px.
        let rx = r.origin.x.rounded(.down)
        let ry = r.origin.y.rounded(.down)
        let maxW = max(1.0, r.width.rounded(.down))
        let maxH = max(1.0, r.height.rounded(.down))
        let cropW = min(maxW, max(1.0, cw.rounded()))
        let cropH = min(maxH, max(1.0, ch.rounded()))
        let cropX = min(rx + maxW - cropW, max(rx, (r.origin.x + (r.width - cropW) / 2.0).rounded()))
        let cropY = min(ry + maxH - cropH, max(ry, (r.origin.y + (r.height - cropH) / 2.0).rounded()))
        let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        return ci.cropped(to: cropRect).transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
    }

    // MARK: - Double Exposure Linear Blend (DoubleExp.kt, GAIN = 1.3)

    func blendDoubleExposure(first: UIImage, second: UIImage) -> UIImage? {
        // M10: Normalize both inputs to upright `.up` orientation and aspect-fill into a common canvas
        // so differing orientations or slightly different sensor aspects never stretch or misalign.
        func uprightCG(_ img: UIImage) -> CGImage? {
            if img.imageOrientation == .up, let cg = img.cgImage { return cg }
            let sz = CGSize(width: max(1, img.size.width.rounded()), height: max(1, img.size.height.rounded()))
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            return UIGraphicsImageRenderer(size: sz, format: fmt).image { _ in
                img.draw(in: CGRect(origin: .zero, size: sz))
            }.cgImage
        }
        guard let cg1 = uprightCG(first), let cg2 = uprightCG(second) else { return nil }
        let w1 = CGFloat(cg1.width), h1 = CGFloat(cg1.height)
        let w2 = CGFloat(cg2.width), h2 = CGFloat(cg2.height)
        let scaleDown = min(1.0, min(max(w2, h2) / max(1, max(w1, h1)), min(w2, h2) / max(1, min(w1, h1))))
        let w = max(1, Int((w1 * scaleDown).rounded()))
        let h = max(1, Int((h1 * scaleDown).rounded()))
        let n = w * h
        var b1 = [UInt8](repeating: 0, count: n * 4)
        var b2 = [UInt8](repeating: 0, count: n * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bi = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let c1 = CGContext(data: &b1, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: bi),
              let c2 = CGContext(data: &b2, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: bi) else { return nil }
        c1.interpolationQuality = .high
        c2.interpolationQuality = .high
        func aspectFillRect(srcW: CGFloat, srcH: CGFloat, dstW: CGFloat, dstH: CGFloat) -> CGRect {
            let sc = max(dstW / max(1, srcW), dstH / max(1, srcH))
            let dw = srcW * sc
            let dh = srcH * sc
            return CGRect(x: (dstW - dw) * 0.5, y: (dstH - dh) * 0.5, width: dw, height: dh)
        }
        let dw = CGFloat(w), dh = CGFloat(h)
        c1.draw(cg1, in: aspectFillRect(srcW: w1, srcH: h1, dstW: dw, dstH: dh))
        c2.draw(cg2, in: aspectFillRect(srcW: w2, srcH: h2, dstW: dw, dstH: dh))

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

    // MARK: - Photometrically-Verified Homographic & Sub-Pixel Registration (Shared by HQ, HQ RAW, Ultra Pixel, Night, LongExp)

    /// Probes mean perceptual luma on a compact 32x32 float32 sample without 8-bit clipping of HDR linear RAW >1.0.
    func probeMeanPerceptualLuma(_ ci: CIImage, isLinearInput: Bool) -> Float {
        let out = normalizeOrigin(ci)
        let ext = out.extent
        guard ext.width > 16, ext.height > 16 else { return 0.30 }
        let small = out.transformed(by: CGAffineTransform(scaleX: 32.0 / ext.width, y: 32.0 / ext.height))
        var buf = [Float](repeating: 0, count: 32 * 32 * 4)
        let renderCS = isLinearInput ? linearColorSpace : srgbColorSpace
        ciContext.render(
            small,
            toBitmap: &buf,
            rowBytes: 32 * 4 * MemoryLayout<Float>.stride,
            bounds: CGRect(x: 0, y: 0, width: 32, height: 32),
            format: .RGBAf,
            colorSpace: renderCS
        )
        var sumY: Double = 0
        var cnt = 0
        for i in 0..<(32 * 32) {
            let p = i * 4
            if buf[p + 3] < 0.96 { continue }
            if isLinearInput {
                let linY = max(0.0, 0.2126 * Double(buf[p]) + 0.7152 * Double(buf[p + 1]) + 0.0722 * Double(buf[p + 2]))
                // Cap extreme specular lamps at 2.0 so a single streetlight doesn't mask a dark night scene
                sumY += sqrt(min(2.0, linY))
            } else {
                let y = max(0.0, 0.299 * Double(buf[p]) + 0.587 * Double(buf[p + 1]) + 0.114 * Double(buf[p + 2]))
                sumY += min(1.5, y)
            }
            cnt += 1
        }
        return Float(sumY / Double(max(1, cnt)))
    }

    /// Computes a SINGLE shared EV lift from the reference frame (H2) so reference and candidate frames receive
    /// IDENTICAL photometric gain before Vision homography & MAD comparison.
    func computeAlignmentProxyEV(for ci: CIImage, isLinearInput: Bool) -> Float {
        let meanY = probeMeanPerceptualLuma(ci, isLinearInput: isLinearInput)
        guard meanY < 0.24 else { return 0.0 }
        let perceptualRatio = max(1.0, 0.30 / max(Double(meanY), 0.02))
        let linearGain = pow(perceptualRatio, 2.2)
        return Float(min(3.5, max(0.0, log2(linearGain))))
    }

    /// Computes the EV adjustment needed to match `candidate`'s perceptual brightness to `reference` (used for -2 EV
    /// highlight-anchor registration in `LunaNightAccumulator.mergeHighlightAnchor`, H6).
    func computeExposureMatchEV(reference: CIImage, refIsLinear: Bool, candidate: CIImage, candIsLinear: Bool) -> Float {
        let refY = probeMeanPerceptualLuma(reference, isLinearInput: refIsLinear)
        let candY = probeMeanPerceptualLuma(candidate, isLinearInput: candIsLinear)
        let ratio = max(0.25, min(6.0, Double(refY) / max(Double(candY), 0.015)))
        let linearGain = pow(ratio, 2.2)
        return Float(max(-2.5, min(4.0, log2(linearGain))))
    }

    /// Applies a fixed `evLift` to build a registration proxy. When `isLinearInput == true` (or heavy EV lift is applied),
    /// applies a smooth highlight rolloff so bright linear HDR >1.0 edges remain visible in Vision's 8-bit space instead
    /// of hard-clipping white (H2). Optional `applyHighlightRolloff` lets callers match a reference proxy's rolloff (H6).
    func applyAlignmentProxy(_ ci: CIImage, evLift: Float, isLinearInput: Bool, applyHighlightRolloff: Bool? = nil) -> CIImage {
        var out = normalizeOrigin(ci)
        let ext = out.extent
        guard ext.width > 16, ext.height > 16 else { return out }
        if abs(evLift) > 0.05 {
            let expFilter = CIFilter.exposureAdjust()
            expFilter.inputImage = out
            expFilter.ev = evLift
            if let lifted = expFilter.outputImage {
                out = lifted.cropped(to: ext)
            }
        }
        let shouldRoll = applyHighlightRolloff ?? (isLinearInput || evLift > 0.5)
        if shouldRoll, let hs = CIFilter(name: "CIHighlightShadowAdjust") {
            hs.setValue(out, forKey: kCIInputImageKey)
            hs.setValue(0.0, forKey: "inputShadowAmount")
            hs.setValue(0.55, forKey: "inputHighlightAmount")
            if let rolled = hs.outputImage {
                out = rolled.cropped(to: ext)
            }
        }
        return out
    }

    /// Single-frame convenience wrapper (used by `sharpnessScore` on individual frames).
    func makePerceptualAlignmentProxy(_ ci: CIImage, isLinearInput: Bool) -> CIImage {
        let ev = computeAlignmentProxyEV(for: ci, isLinearInput: isLinearInput)
        return applyAlignmentProxy(ci, evLift: ev, isLinearInput: isLinearInput)
    }

    /// Evaluates interior photometric error (Mean Absolute Luminance Difference) between `reference` and `candidate`
    /// on a compact 256px grid, ignoring borders & transparent out-of-frame pixels. Lower is strictly better!
    func alignmentResidualMAD(reference: CIImage, candidate: CIImage, evalLongEdge: CGFloat = 256.0) -> Float {
        alignmentRobustScore(reference: reference, candidate: candidate, evalLongEdge: evalLongEdge, inlierThreshold: 20.0).robustMAD
    }

    /// Photometric alignment metrics (H3):
    /// - `unclampedMAD`: edge-weighted unclamped error used to compare identity vs candidate warps without dilution.
    /// - `robustMAD`: outlier-clamped error so localized movers don't falsely reject a globally well-aligned burst frame.
    /// - `inlierFrac` / `edgeInlierFrac` / `edgeFrac`: global and edge-only inlier fractions to reject low-texture pans & doubled edges.
    func alignmentRobustScore(
        reference: CIImage,
        candidate: CIImage,
        evalLongEdge: CGFloat = 256.0,
        inlierThreshold: Float = 18.0
    ) -> (unclampedMAD: Float, robustMAD: Float, inlierFrac: Float, edgeInlierFrac: Float, edgeFrac: Float) {
        let refExt = reference.extent
        guard refExt.width > 32, refExt.height > 32 else { return (.greatestFiniteMagnitude, .greatestFiniteMagnitude, 0, 0, 0) }
        let sc = min(1.0, evalLongEdge / max(refExt.width, refExt.height))
        let w = max(32, Int((refExt.width * sc).rounded()))
        let h = max(32, Int((refExt.height * sc).rounded()))
        let rect = CGRect(x: 0, y: 0, width: w, height: h)

        let refS = normalizeOrigin(reference).transformed(by: CGAffineTransform(scaleX: CGFloat(w) / refExt.width, y: CGFloat(h) / refExt.height))
        let candS = candidate
            .transformed(by: CGAffineTransform(translationX: -refExt.origin.x, y: -refExt.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / refExt.width, y: CGFloat(h) / refExt.height))

        var refBuf = [UInt8](repeating: 0, count: w * h * 4)
        var candBuf = [UInt8](repeating: 0, count: w * h * 4)
        ciContext.render(refS, toBitmap: &refBuf, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: colorSpace)
        ciContext.render(candS, toBitmap: &candBuf, rowBytes: w * 4, bounds: rect, format: .RGBA8, colorSpace: colorSpace)

        // Score the central 80% (avoids warped border dropouts) with edge emphasis + unclamped/clamped separation
        let x0 = w / 10, x1 = w - w / 10
        let y0 = h / 10, y1 = h - h / 10
        var unclampedSumErr: Double = 0
        var clampedSumErr: Double = 0
        var sumW: Double = 0
        var validCnt = 0
        var inlierCnt = 0
        var edgeCnt = 0
        var edgeInlierCnt = 0
        let inlierThrD = Double(inlierThreshold)
        let edgeInlierThrD = inlierThrD * 1.15
        let clampCap = max(34.0, inlierThrD * 2.0)

        for y in y0..<y1 {
            let row = y * w
            for x in x0..<x1 {
                let p = (row + x) * 4
                if candBuf[p + 3] < 240 { continue }
                let dr = abs(Int(refBuf[p]) - Int(candBuf[p]))
                let dg = abs(Int(refBuf[p + 1]) - Int(candBuf[p + 1]))
                let db = abs(Int(refBuf[p + 2]) - Int(candBuf[p + 2]))
                let pr = (row + min(w - 1, x + 1)) * 4
                let pb = (min(h - 1, y + 1) * w + x) * 4
                let grad = abs(Int(refBuf[p + 1]) - Int(refBuf[pr + 1])) + abs(Int(refBuf[p + 1]) - Int(refBuf[pb + 1]))
                let edgeW = 1.0 + Double(min(60, grad)) * 0.05
                let rawErr = (Double(dr) + Double(dg) * 2.0 + Double(db)) * 0.25
                if rawErr <= inlierThrD { inlierCnt += 1 }
                if grad >= 16 {
                    edgeCnt += 1
                    if rawErr <= edgeInlierThrD { edgeInlierCnt += 1 }
                }
                unclampedSumErr += rawErr * edgeW
                clampedSumErr += min(rawErr, clampCap) * edgeW
                sumW += edgeW
                validCnt += 1
            }
        }
        let expected = max(1, (x1 - x0) * (y1 - y0))
        guard validCnt > expected / 2, sumW > 1.0 else {
            return (.greatestFiniteMagnitude, .greatestFiniteMagnitude, 0, 0, 0)
        }
        let inlierFrac = Float(inlierCnt) / Float(validCnt)
        let edgeFrac = Float(edgeCnt) / Float(validCnt)
        let edgeInlierFrac = edgeCnt > 0 ? (Float(edgeInlierCnt) / Float(edgeCnt)) : inlierFrac
        return (
            Float(unclampedSumErr / sumW),
            Float(clampedSumErr / sumW),
            inlierFrac,
            edgeInlierFrac,
            edgeFrac
        )
    }

    /// Computes a photometrically-verified sub-pixel translational transform mapping `moving` onto `reference`.
    func computeAlignmentTransform(
        reference: CIImage,
        moving: CIImage,
        maxShiftFraction: CGFloat = 0.06
    ) -> CGAffineTransform? {
        let refNorm = normalizeOrigin(reference)
        let movNorm = normalizeOrigin(moving)
        let refExt = refNorm.extent
        guard refExt.width > 64, refExt.height > 64 else { return .identity }

        let regScale = min(1.0, 960.0 / max(refExt.width, refExt.height))
        let refSmall = refNorm.transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))
        let movSmall = movNorm.transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))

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
            guard dx.isFinite, dy.isFinite, abs(dx) <= maxShift, abs(dy) <= maxShift else {
                return nil
            }
            // Empirically verify sign (forward vs inverted vs identity) so alignment NEVER moves the wrong way!
            let fwd = CGAffineTransform(translationX: dx, y: dy)
            let inv = CGAffineTransform(translationX: -dx, y: -dy)
            let errId = alignmentResidualMAD(reference: refNorm, candidate: movNorm)
            let errFwd = alignmentResidualMAD(reference: refNorm, candidate: movNorm.transformed(by: fwd).cropped(to: refExt))
            let errInv = alignmentResidualMAD(reference: refNorm, candidate: movNorm.transformed(by: inv).cropped(to: refExt))
            if errFwd <= errInv && errFwd <= errId * 1.01 { return fwd }
            if errInv < errFwd && errInv <= errId * 1.01 { return inv }
            return .identity
        } catch {
            return nil
        }
    }

    /// Builds a finite-extent `CIPerspectiveTransform` warp from a 3x3 homography matrix `m` in `regScale` space.
    /// IMPORTANT: Never passes `.clampedToExtent()` (infinite rect) to `CIPerspectiveTransform` — keeps out-of-frame pixels alpha=0!
    private func applyHomographyMatrix(
        _ m: simd_float3x3,
        to movNorm: CIImage,
        targetRect: CGRect,
        regScale: CGFloat,
        maxCornerShiftFraction: CGFloat
    ) -> CIImage? {
        let w = targetRect.width
        let h = targetRect.height
        let s = Float(regScale)
        let invS = Float(1.0 / regScale)

        func mapCorner(_ x: CGFloat, _ y: CGFloat) -> CGPoint? {
            let v = m * SIMD3<Float>(Float(x) * s, Float(y) * s, 1.0)
            guard abs(v.z) > 1e-4, v.x.isFinite, v.y.isFinite, v.z.isFinite else { return nil }
            return CGPoint(x: CGFloat((v.x / v.z) * invS), y: CGFloat((v.y / v.z) * invS))
        }

        guard let bl = mapCorner(0, 0),
              let br = mapCorner(w, 0),
              let tl = mapCorner(0, h),
              let tr = mapCorner(w, h) else { return nil }

        let maxDisp = max(w, h) * maxCornerShiftFraction
        guard hypot(bl.x, bl.y) <= maxDisp,
              hypot(br.x - w, br.y) <= maxDisp,
              hypot(tl.x, tl.y - h) <= maxDisp,
              hypot(tr.x - w, tr.y - h) <= maxDisp else { return nil }

        // Sanity check: keep convex, non-flipped quadrilateral
        guard br.x > bl.x + w * 0.7,
              tr.x > tl.x + w * 0.7,
              tl.y > bl.y + h * 0.7,
              tr.y > br.y + h * 0.7 else { return nil }

        let persp = CIFilter.perspectiveTransform()
        persp.inputImage = movNorm // Finite extent [0,w]x[0,h] — NEVER clampedToExtent()!
        persp.bottomLeft = bl
        persp.bottomRight = br
        persp.topLeft = tl
        persp.topRight = tr
        return persp.outputImage?.cropped(to: targetRect)
    }

    /// Evaluates full-resolution (1:1 pixel scale) interior photometric MAD on a central crop so sub-pixel shifts
    /// (`1.0 / 0.5 / 0.25 px`) are actually resolved even on 48MP (8064×6048) images!
    private func alignmentCenterCropMAD(reference: CIImage, candidate: CIImage, cropSize: CGFloat = 384.0) -> Float {
        let refExt = reference.extent
        let cw = min(cropSize, refExt.width * 0.6)
        let ch = min(cropSize, refExt.height * 0.6)
        guard cw >= 64, ch >= 64 else {
            return alignmentResidualMAD(reference: reference, candidate: candidate, evalLongEdge: 384.0)
        }
        let w = Int(cw.rounded())
        let h = Int(ch.rounded())
        let cropX = (refExt.origin.x + (refExt.width - CGFloat(w)) * 0.5).rounded()
        let cropY = (refExt.origin.y + (refExt.height - CGFloat(h)) * 0.5).rounded()
        let cropRect = CGRect(x: cropX, y: cropY, width: CGFloat(w), height: CGFloat(h))

        var refBuf = [UInt8](repeating: 0, count: w * h * 4)
        var candBuf = [UInt8](repeating: 0, count: w * h * 4)
        ciContext.render(reference, toBitmap: &refBuf, rowBytes: w * 4, bounds: cropRect, format: .RGBA8, colorSpace: colorSpace)
        ciContext.render(candidate, toBitmap: &candBuf, rowBytes: w * 4, bounds: cropRect, format: .RGBA8, colorSpace: colorSpace)

        let margin = 8
        guard w > margin * 2 + 4, h > margin * 2 + 4 else { return .greatestFiniteMagnitude }
        var sumErr: Double = 0
        var sumW: Double = 0
        var validCnt = 0
        for y in margin..<(h - margin) {
            let row = y * w
            for x in margin..<(w - margin) {
                let p = (row + x) * 4
                if candBuf[p + 3] < 245 { continue }
                let dr = abs(Int(refBuf[p]) - Int(candBuf[p]))
                let dg = abs(Int(refBuf[p + 1]) - Int(candBuf[p + 1]))
                let db = abs(Int(refBuf[p + 2]) - Int(candBuf[p + 2]))
                let pr = (row + x + 1) * 4
                let pb = ((y + 1) * w + x) * 4
                let gradR = abs(Int(refBuf[p]) - Int(refBuf[pr])) + abs(Int(refBuf[p]) - Int(refBuf[pb]))
                let gradG = abs(Int(refBuf[p + 1]) - Int(refBuf[pr + 1])) + abs(Int(refBuf[p + 1]) - Int(refBuf[pb + 1]))
                let gradB = abs(Int(refBuf[p + 2]) - Int(refBuf[pr + 2])) + abs(Int(refBuf[p + 2]) - Int(refBuf[pb + 2]))
                let grad = max(gradR, max(gradG, gradB))
                let edgeW = 1.0 + Double(min(60, grad)) * 0.08
                let err = (Double(dr) + Double(dg) * 2.0 + Double(db)) * 0.25
                sumErr += err * edgeW
                sumW += edgeW
                validCnt += 1
            }
        }
        let expected = max(1, (w - margin * 2) * (h - margin * 2))
        guard validCnt > expected / 2, sumW > 1.0 else { return .greatestFiniteMagnitude }
        return Float(sumErr / sumW)
    }

    /// Coarse-to-fine true sub-pixel 2D shift polish evaluated on a 1:1 full-res center crop (1.0 -> 0.5 -> 0.25 px).
    private func refineSubPixelShift(reference: CIImage, warped: CIImage, targetRect: CGRect) -> (dx: CGFloat, dy: CGFloat) {
        var bestDx: CGFloat = 0
        var bestDy: CGFloat = 0
        var bestErr = alignmentCenterCropMAD(reference: reference, candidate: warped)
        guard bestErr.isFinite else { return (0, 0) }

        // True native-pixel steps independent of evalScale (never inflated to multi-pixel jumps on 48MP!)
        let steps: [CGFloat] = [1.0, 0.5, 0.25]
        let dirs: [(CGFloat, CGFloat)] = [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, -1), (-1, 1), (1, 1)]
        for step in steps {
            var improved = true
            var iters = 0
            while improved && iters < 3 {
                improved = false
                iters += 1
                for (ox, oy) in dirs {
                    let tx = bestDx + ox * step
                    let ty = bestDy + oy * step
                    let cand = warped.transformed(by: CGAffineTransform(translationX: tx, y: ty)).cropped(to: targetRect)
                    let err = alignmentCenterCropMAD(reference: reference, candidate: cand)
                    if err + 0.03 < bestErr {
                        bestErr = err
                        bestDx = tx
                        bestDy = ty
                        improved = true
                    }
                }
            }
        }
        // Final polish: the minimum of a parabola through the 0.25 px neighbours lands within ~0.125 px
        func shiftedError(_ dx: CGFloat, _ dy: CGFloat) -> Double {
            Double(alignmentCenterCropMAD(reference: reference, candidate: warped.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: targetRect)))
        }
        let step: CGFloat = 0.25, at = Double(bestErr)
        let px = SuperResGeometry.parabolicOffset(before: shiftedError(bestDx - step, bestDy), at: at, after: shiftedError(bestDx + step, bestDy), step: Double(step))
        let py = SuperResGeometry.parabolicOffset(before: shiftedError(bestDx, bestDy - step), at: at, after: shiftedError(bestDx, bestDy + step), step: Double(step))
        return (bestDx + CGFloat(px), bestDy + CGFloat(py))
    }

    private enum ChosenWarp {
        case identity
        case homography(simd_float3x3) // in `regScale` space
        case translation(CGAffineTransform)
    }

    private struct FrameAlignment {
        let warp: ChosenWarp
        let shift: (dx: CGFloat, dy: CGFloat)
        let regScale: CGFloat
        let inlierFrac: Float
        /// `moving` with `warp` applied, before `shift`.
        let warped: CIImage
    }

    /// Alignment of `moving` onto `reference` as a matrix instead of a resampled picture: maps an anchor pixel (top-left
    /// origin) to its place in the moving frame, so super-resolution can read the frame's untouched native pixels.
    func computeHomographyMatrix(
        reference: CIImage,
        moving: CIImage,
        maxCornerShiftFraction: CGFloat = 0.085,
        maxAcceptedMAD: Float = 16.0,
        iso: Float = 100
    ) -> (matrix: SRMatrix, inlierFrac: Float)? {
        let ref = normalizeOrigin(reference), mov = normalizeOrigin(moving)
        guard let a = solveAlignment(reference: ref, moving: mov, maxCornerShiftFraction: maxCornerShiftFraction, refineSubPixel: true,
                                     maxAcceptedMAD: maxAcceptedMAD, regLongEdge: 1024, iso: iso, minInlierFrac: 0.72) else { return nil }
        var forward: SRMatrix
        switch a.warp {
        case .identity:
            forward = .identity
        case .translation(let t):
            forward = .translation(Double(t.tx), Double(t.ty))
        case .homography(let m):
            let c = m.columns
            let rows = SRMatrix(m: [c.0.x, c.1.x, c.2.x, c.0.y, c.1.y, c.2.y, c.0.z, c.1.z, c.2.z].map(Double.init))
            forward = .scale(1 / Double(a.regScale)) * rows * .scale(Double(a.regScale))
        }
        forward = .translation(Double(a.shift.dx), Double(a.shift.dy)) * forward
        return SuperResGeometry.anchorToMoving(movingToAnchorCI: forward, anchorHeight: Double(ref.extent.height), movingHeight: Double(mov.extent.height))
            .map { ($0, a.inlierFrac) }
    }

    /// Full 3x3 projective homography alignment (`VNHomographicImageRegistrationRequest` -> `CIPerspectiveTransform`)
    /// with empirical forward/inverse/translation photometric selection AND sub-pixel polish!
    /// Optional `movingToWarp` allows computing the warp on perceptual brightness-lifted proxies while transforming
    /// the original linear-float RAW frame verbatim.
    func alignImageHomography(
        reference: CIImage,
        moving: CIImage,
        movingToWarp: CIImage? = nil,
        maxCornerShiftFraction: CGFloat = 0.085,
        refineSubPixel: Bool = true,
        maxAcceptedMAD: Float = 16.0,
        regLongEdge: CGFloat = 1024.0,
        iso: Float = 100,
        minInlierFrac: Float = 0.72
    ) -> CIImage? {
        let refNorm = normalizeOrigin(reference)
        let movNorm = normalizeOrigin(moving)
        let warpSrc = movingToWarp.map { normalizeOrigin($0) } ?? movNorm
        let targetRect = refNorm.extent
        let w = targetRect.width
        let h = targetRect.height
        guard w > 64, h > 64 else { return warpSrc }
        // M7: Enforce matching extents across reference, moving, and movingToWarp so transforms never silently misregister.
        guard abs(movNorm.extent.width - w) <= 2.0, abs(movNorm.extent.height - h) <= 2.0 else { return nil }
        if movingToWarp != nil {
            guard abs(warpSrc.extent.width - w) <= 2.0, abs(warpSrc.extent.height - h) <= 2.0 else { return nil }
        }

        guard let a = solveAlignment(reference: refNorm, moving: movNorm, maxCornerShiftFraction: maxCornerShiftFraction, refineSubPixel: refineSubPixel,
                                     maxAcceptedMAD: maxAcceptedMAD, regLongEdge: regLongEdge, iso: iso, minInlierFrac: minInlierFrac) else { return nil }

        // Apply the verified transform to `warpSrc` (identical to `movNorm` unless proxy registration was used)
        var finalWarped: CIImage
        switch a.warp {
        case .identity:
            finalWarped = warpSrc.cropped(to: targetRect)
        case .homography(let mat):
            if movingToWarp == nil {
                finalWarped = a.warped
            } else if let wLinear = applyHomographyMatrix(mat, to: warpSrc, targetRect: targetRect, regScale: a.regScale, maxCornerShiftFraction: maxCornerShiftFraction) {
                finalWarped = wLinear
            } else {
                return nil
            }
        case .translation(let shift):
            finalWarped = warpSrc.transformed(by: shift).cropped(to: targetRect)
        }

        let (dx, dy) = a.shift
        if abs(dx) > 0.05 || abs(dy) > 0.05 {
            finalWarped = finalWarped.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: targetRect)
        }
        return finalWarped
    }

    /// Finds the best verified warp of `movNorm` onto `refNorm` (both with their origin at zero); nil when no warp is good enough.
    private func solveAlignment(
        reference refNorm: CIImage,
        moving movNorm: CIImage,
        maxCornerShiftFraction: CGFloat,
        refineSubPixel: Bool,
        maxAcceptedMAD: Float,
        regLongEdge: CGFloat,
        iso: Float,
        minInlierFrac: Float
    ) -> FrameAlignment? {
        let targetRect = refNorm.extent
        let w = targetRect.width
        let h = targetRect.height
        guard w > 64, h > 64 else { return nil }

        let isoAllowance = Float(max(1.0, min(1.85, 1.0 + max(0.0, Double(iso) - 200.0) / 2000.0)))
        let effectiveMaxMAD = maxAcceptedMAD * isoAllowance
        let inlierThr: Float = 18.0 * isoAllowance

        let regScale = min(1.0, regLongEdge / max(w, h))
        let refSmall = refNorm.transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))
        let movSmall = movNorm.transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))

        let idScore = alignmentRobustScore(reference: refNorm, candidate: movNorm, evalLongEdge: 320.0, inlierThreshold: inlierThr)
        var bestImg: CIImage = movNorm
        var bestScore = idScore
        var chosen: ChosenWarp = .identity

        let homReq = VNHomographicImageRegistrationRequest(targetedCIImage: movSmall)
        let handler = VNImageRequestHandler(ciImage: refSmall, options: [.ciContext: ciContext])
        if (try? handler.perform([homReq])) != nil,
           let obs = homReq.results?.first as? VNImageHomographicAlignmentObservation {
            let m = obs.warpTransform
            let candidates: [simd_float3x3] = [m, m.inverse]
            for mat in candidates {
                if let warped = applyHomographyMatrix(mat, to: movNorm, targetRect: targetRect, regScale: regScale, maxCornerShiftFraction: maxCornerShiftFraction) {
                    let sc = alignmentRobustScore(reference: refNorm, candidate: warped, evalLongEdge: 320.0, inlierThreshold: inlierThr)
                    // H3: Compare candidates on UNCLAMPED error so sparse high-contrast edges aren't diluted by clamping!
                    if sc.unclampedMAD < bestScore.unclampedMAD {
                        bestScore = sc
                        bestImg = warped
                        chosen = .homography(mat)
                    }
                }
            }
        }

        // Also check pure translation in case homography overfit on a low-texture scene
        if let shift = computeAlignmentTransform(reference: refNorm, moving: movNorm, maxShiftFraction: maxCornerShiftFraction) {
            let transImg = movNorm.transformed(by: shift).cropped(to: targetRect)
            let sc = alignmentRobustScore(reference: refNorm, candidate: transImg, evalLongEdge: 320.0, inlierThreshold: inlierThr)
            if sc.unclampedMAD < bestScore.unclampedMAD {
                bestScore = sc
                bestImg = transImg
                if abs(shift.tx) > 0.01 || abs(shift.ty) > 0.01 {
                    chosen = .translation(shift)
                } else {
                    chosen = .identity
                }
            }
        }

        // H3 Robust ISO-aware acceptance gate:
        // 1. Reject globally misaligned frames (exceeds MAD cap or interior inliers below floor, default 72%).
        // 2. When scene contains meaningful edges (>=3% pixels), also require >=68% edge-only inliers to block double-edge ghosts.
        // 3. If unaligned identity genuinely disagreed on unclamped MAD (>16*isoAllowance), require an actual transform
        //    that reduces unclamped MAD by >=8%.
        if !bestScore.robustMAD.isFinite || bestScore.robustMAD > effectiveMaxMAD || bestScore.inlierFrac < minInlierFrac {
            return nil
        }
        let minEdgeInliers = max(0.60, minInlierFrac - 0.04)
        if bestScore.edgeFrac >= 0.03 && bestScore.edgeInlierFrac < minEdgeInliers {
            return nil
        }
        let usedTransform: Bool
        switch chosen {
        case .identity: usedTransform = false
        case .homography, .translation: usedTransform = true
        }
        if idScore.unclampedMAD > 16.0 * isoAllowance {
            if !usedTransform || bestScore.unclampedMAD > idScore.unclampedMAD * 0.92 {
                return nil
            }
        }

        var dx: CGFloat = 0
        var dy: CGFloat = 0
        if refineSubPixel {
            let sub = refineSubPixelShift(reference: refNorm, warped: bestImg, targetRect: targetRect)
            dx = sub.dx
            dy = sub.dy
        }

        return FrameAlignment(warp: chosen, shift: (dx, dy), regScale: regScale, inlierFrac: bestScore.inlierFrac, warped: bestImg)
    }

    // MARK: - Strip-Streamed Homographic Multi-Frame HQ / HQ RAW / Ultra Pixel Super-Res Merge

    /// Aligns all burst frames onto the shutter-click anchor (Frame 0 unless severely blurred) via verified 3x3
    /// homography + sub-pixel polish, equalizes minor inter-frame brightness drift, and streams 512-row horizontal strips
    /// with 3x3 RGB patch + edge-gradient Tukey biweight anti-ghosting.
    /// Long edge of the ungraded copy kept for the Lab: 12 MP merges keep every pixel, 48 MP ones are reduced.
    static let labMasterEdge = 4096

    /// Returns both the merged `CIImage` (for full grading/framing) and an ungraded merged `UIImage` for Photo Lab!
    func mergeMultiFrameCI(
        _ frames: [CIImage],
        upscaleFactor: CGFloat = 1.0,
        iso: Float = 100,
        isLinearInput: Bool = false
    ) -> (image: CIImage, ungradedUIImage: UIImage?, alignedCount: Int)? {
        guard !frames.isEmpty else { return nil }

        // 1. Score sharpness of every burst frame, preferring Frame 0 (exact shutter-click moment!)
        //    unless Frame 0 suffered severe shutter-press blur (<78% of the sharpest frame).
        let normalizedFrames = frames.map { normalizeOrigin($0) }
        let scores: [(idx: Int, ci: CIImage, sharp: Float)] = normalizedFrames.enumerated().map { (i, ci) in
            (i, ci, LunaNightAccumulator.sharpnessScore(of: ci, isLinearInput: isLinearInput, ciContext: ciContext))
        }
        let sharpestEntry = scores.max(by: { $0.sharp < $1.sharp }) ?? scores[0]
        // M3: Drop artificial 0.2 floor so dark low-contrast frames still evaluate the 78% rule proportionally
        let bestSharp = max(sharpestEntry.sharp, 1e-4)
        let anchorEntry = (scores[0].sharp >= bestSharp * 0.78) ? scores[0] : sharpestEntry
        let others = scores
            .filter { $0.idx != anchorEntry.idx }
            .sorted { $0.sharp > $1.sharp }

        let base = anchorEntry.ci
        let baseW = base.extent.width
        let baseH = base.extent.height

        // Cap output sensibly (supports native 48MP 8064x6048, or 2x super-res from 12MP which reaches the same size)
        let maxOutEdge: CGFloat = 8064.0
        let desiredW = baseW * upscaleFactor
        let desiredH = baseH * upscaleFactor
        let capScale = min(1.0, maxOutEdge / max(1.0, max(desiredW, desiredH)))
        let effScale = upscaleFactor * capScale
        let targetW = max(64, Int((baseW * effScale).rounded()))
        let targetH = max(64, Int((baseH * effScale).rounded()))
        let targetRect = CGRect(x: 0, y: 0, width: targetW, height: targetH)

        func scaleToTarget(_ ci: CIImage) -> CIImage {
            if abs(effScale - 1.0) > 0.01 {
                let lanczos = CIFilter.lanczosScaleTransform()
                lanczos.inputImage = ci
                lanczos.scale = Float(effScale)
                lanczos.aspectRatio = 1.0
                return (lanczos.outputImage ?? ci).cropped(to: targetRect)
            }
            return ci.cropped(to: targetRect)
        }

        func makeLabUIImage(from ci: CIImage) -> UIImage? {
            let ext = ci.extent
            let maxLabEdge = CGFloat(Self.labMasterEdge)
            let sc = min(1.0, maxLabEdge / max(1.0, max(ext.width, ext.height)))
            let imgCI: CIImage
            if sc < 0.999 {
                imgCI = normalizeOrigin(ci).transformed(by: CGAffineTransform(scaleX: sc, y: sc))
            } else {
                imgCI = normalizeOrigin(ci)
            }
            guard let cg = ciContext.createCGImage(imgCI, from: imgCI.extent) else { return nil }
            return UIImage(cgImage: cg)
        }

        // B4 + M5: Derive Lab image directly from the already-materialized pre-sharpen merged `CGImage`
        // (zero extra CIContext render; identical ungraded master for both <=4096 and 48MP paths!)
        func makeDownscaledLabImage(from cg: CGImage, maxEdge: Int = ImagePipeline.labMasterEdge) -> UIImage? {
            let w = cg.width, h = cg.height
            let longEdge = max(w, h)
            if longEdge <= maxEdge {
                return UIImage(cgImage: cg)
            }
            let sc = Double(maxEdge) / Double(longEdge)
            let dw = max(1, Int((Double(w) * sc).rounded()))
            let dh = max(1, Int((Double(h) * sc).rounded()))
            let bi = CGImageAlphaInfo.premultipliedLast.rawValue
            guard let ctx = CGContext(
                data: nil, width: dw, height: dh,
                bitsPerComponent: 8, bytesPerRow: dw * 4,
                space: colorSpace, bitmapInfo: bi
            ) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: dw, height: dh))
            guard let scaledCG = ctx.makeImage() else { return nil }
            return UIImage(cgImage: scaledCG)
        }

        if others.isEmpty {
            let scaled = scaleToTarget(base)
            return (scaled, makeLabUIImage(from: scaled), 1)
        }

        // H4: Measure true linear luminance via float32 RGBAf probe (no 8-bit clipping of HDR highlights!)
        func meanLinearLuma(_ ci: CIImage) -> Float {
            let ext = ci.extent
            guard ext.width > 8, ext.height > 8 else { return 0.2 }
            let sm = normalizeOrigin(ci).transformed(by: CGAffineTransform(scaleX: 64.0 / ext.width, y: 64.0 / ext.height))
            var fBuf = [Float](repeating: 0, count: 64 * 64 * 4)
            let renderCS = isLinearInput ? linearColorSpace : srgbColorSpace
            ciContext.render(
                sm,
                toBitmap: &fBuf,
                rowBytes: 64 * 4 * MemoryLayout<Float>.stride,
                bounds: CGRect(x: 0, y: 0, width: 64, height: 64),
                format: .RGBAf,
                colorSpace: renderCS
            )
            var sum: Double = 0
            var cnt = 0
            for i in 0..<(64 * 64) {
                let p = i * 4
                if fBuf[p + 3] < 0.96 { continue }
                let r: Double, g: Double, bl: Double
                if isLinearInput {
                    r = max(0.0, Double(fBuf[p]))
                    g = max(0.0, Double(fBuf[p + 1]))
                    bl = max(0.0, Double(fBuf[p + 2]))
                } else {
                    let sr = max(0.0, Double(fBuf[p]))
                    let sg = max(0.0, Double(fBuf[p + 1]))
                    let sb = max(0.0, Double(fBuf[p + 2]))
                    r = sr <= 0.04045 ? sr / 12.92 : pow((sr + 0.055) / 1.055, 2.4)
                    g = sg <= 0.04045 ? sg / 12.92 : pow((sg + 0.055) / 1.055, 2.4)
                    bl = sb <= 0.04045 ? sb / 12.92 : pow((sb + 0.055) / 1.055, 2.4)
                }
                sum += 0.2126 * r + 0.7152 * g + 0.0722 * bl
                cnt += 1
            }
            return Float(sum / Double(max(1, cnt)))
        }

        // 2. Build lazy aligned CIImage graphs for all sharp, well-aligned frames (zero full-frame bitmap RAM!)
        var alignedTargets: [CIImage] = [scaleToTarget(base)]
        var frameSharpWeights: [Float] = [1.0]
        var frameLinGains: [Float] = [1.0]
        let baseMeanLin = meanLinearLuma(base)
        // H2: Compute proxy EV ONCE from the anchor and apply identically to both reference and candidates
        let sharedProxyEV = computeAlignmentProxyEV(for: base, isLinearInput: isLinearInput)
        let useProxy = isLinearInput || sharedProxyEV > 0.1
        let refAlignImg = useProxy ? applyAlignmentProxy(base, evLift: sharedProxyEV, isLinearInput: isLinearInput) : base

        // 2a. True 2x sub-pixel shift-and-add. Falls through to the resampling merge below when Metal cannot run it.
        if upscaleFactor >= 1.5, !isLinearInput, max(baseW, baseH) * 2 <= maxOutEdge + 2, SubPixelSuperResEngine.shared.isReady {
            var srFrames: [SubPixelSuperResEngine.Frame] = []
            for cand in others {
                guard abs(cand.ci.extent.width - baseW) <= 2, abs(cand.ci.extent.height - baseH) <= 2, cand.sharp >= bestSharp * 0.65 else { continue }
                let movAlignImg = useProxy ? applyAlignmentProxy(cand.ci, evLift: sharedProxyEV, isLinearInput: false) : cand.ci
                guard let a = computeHomographyMatrix(reference: refAlignImg, moving: movAlignImg, iso: iso) else { continue }
                var gain = max(0.84, min(1.20, baseMeanLin / max(meanLinearLuma(cand.ci), 1e-4)))
                if abs(gain - 1.0) < 0.025 { gain = 1.0 }
                let q = min(1.0, cand.sharp / bestSharp)
                srFrames.append(.init(image: cand.ci, anchorToMoving: a.matrix, gain: gain, sharpness: max(0.45, q * q)))
            }
            if !srFrames.isEmpty,
               let merged = SubPixelSuperResEngine.shared.merge2x(anchor: base, frames: srFrames, iso: iso, context: ciContext, colorSpace: colorSpace) {
                let full = CIImage(cgImage: merged.image)
                let sharpen = CIFilter.sharpenLuminance()
                sharpen.inputImage = full
                sharpen.sharpness = 0.22
                sharpen.radius = 1.3
                return ((sharpen.outputImage ?? full).cropped(to: full.extent), UIImage(cgImage: merged.lab), srFrames.count + 1)
            }
        }

        for cand in others {
            // Reject mid-burst orientation / dimension mismatches cleanly
            let candExt = cand.ci.extent
            guard abs(candExt.width - baseW) <= 2, abs(candExt.height - baseH) <= 2 else { continue }
            // Reject badly motion-blurred frames (< 65% of sharpest frame)
            if cand.sharp < bestSharp * 0.65 { continue }
            let movAlignImg = useProxy ? applyAlignmentProxy(cand.ci, evLift: sharedProxyEV, isLinearInput: isLinearInput) : cand.ci
            guard let warped = alignImageHomography(
                reference: refAlignImg,
                moving: movAlignImg,
                movingToWarp: useProxy ? cand.ci : nil,
                maxCornerShiftFraction: 0.085,
                refineSubPixel: true,
                maxAcceptedMAD: 16.0,
                iso: iso
            ) else {
                continue
            }
            let candMean = meanLinearLuma(warped)
            var gain = baseMeanLin / max(candMean, 1e-4)
            gain = max(0.84, min(1.20, gain))
            if abs(gain - 1.0) < 0.025 { gain = 1.0 }
            let q = min(1.0, cand.sharp / bestSharp)
            alignedTargets.append(scaleToTarget(warped))
            frameSharpWeights.append(max(0.45, q * q))
            frameLinGains.append(gain)
        }

        let alignedCount = alignedTargets.count
        if alignedCount == 1 {
            return (alignedTargets[0], makeLabUIImage(from: alignedTargets[0]), 1)
        }

        let toLin: [Float] = (0..<256).map { i in
            let x = Float(i) / 255.0
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }

        @inline(__always)
        func linToSrgb(_ x: Float) -> UInt8 {
            let c = max(0, min(1, x))
            let s = c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1.0 / 2.4) - 0.055
            return UInt8(max(0, min(255, Int(s * 255.0 + 0.5))))
        }

        @inline(__always)
        func linToSrgbHDR(_ x: Float) -> UInt8 {
            // C1-smooth highlight rolloff past 0.85 preserves stacked >1.0 HDR linear RAW latitude into display sRGB
            let v = max(0, x)
            let mapped = v <= 0.85 ? v : (0.85 + 0.15 * tanh((v - 0.85) / 0.15))
            return linToSrgb(mapped)
        }

        @inline(__always)
        func linToPerceptual255(_ lin: Float) -> Float {
            let v = max(0, lin)
            if v <= 0.0031308 {
                return 12.92 * v * 255.0
            } else if v <= 1.0 {
                return (1.055 * pow(v, 1.0 / 2.4) - 0.055) * 255.0
            } else {
                // Unclamped linear extension past 1.0 so bright moving highlights never clip to 255 and blind Tukey!
                return 255.0 + (v - 1.0) * 180.0
            }
        }

        // H5: Cap high-ISO threshold boost tightly (<=1.50x) and apply a sharp 1.30x Tukey cutoff
        // so moving subjects are never ghost-blended even at high ISO!
        let isoBoost = Float(max(1.0, min(1.50, sqrt(Double(max(100, iso)) / 100.0))))
        let basePatchThr: Float = (upscaleFactor > 1.1 ? 11.0 : 10.0) * isoBoost

        // 3. Stream in adaptive horizontal strips (B4: file-backed PROT_READ mmap for >64MB 48MP outputs eliminates the
        //    195MB dirty heap allocation; incremental labCtx draws each strip into a <=4096px Lab master on the fly!).
        // H4: For linear RAW (`isLinearInput == true`), render strips in float32 `.RGBAf` (`linearSRGB`) so HDR >1.0
        // linear photons are NEVER clipped before stacking or Tukey comparison!
        let outByteCount = targetW * targetH * 4
        let stripH = isLinearInput
            ? (targetW > 5500 ? 64 : 128)
            : (targetW > 5500 ? 128 : (targetW > 3500 ? 256 : 512))
        let pad = 1 // 1px halo for full 3x3 patch comparison

        let useMmapOutput = outByteCount > 64 * 1024 * 1024
        var mmapFD: Int32 = -1
        var mmapWriteFailed = false
        var heapOutPtr: UnsafeMutableRawPointer? = nil
        var labCtx: CGContext? = nil
        var labW = 0
        var labH = 0

        if useMmapOutput {
            let tempPath = FileManager.default.temporaryDirectory
                .appendingPathComponent("xpan_merge_\(UUID().uuidString).rgba").path
            let fd = open(tempPath, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            if fd >= 0 {
                // Immediately unlink so APFS auto-reclaims disk blocks on close/munmap or crash (zero orphaned temp files!)
                _ = unlink(tempPath)
                mmapFD = fd
                let longEdge = max(targetW, targetH)
                let labSc = min(1.0, Double(Self.labMasterEdge) / Double(max(1, longEdge)))
                labW = max(1, Int((Double(targetW) * labSc).rounded()))
                labH = max(1, Int((Double(targetH) * labSc).rounded()))
                let bi = CGImageAlphaInfo.premultipliedLast.rawValue
                if let ctx = CGContext(
                    data: nil, width: labW, height: labH,
                    bitsPerComponent: 8, bytesPerRow: labW * 4,
                    space: colorSpace, bitmapInfo: bi
                ) {
                    ctx.interpolationQuality = .high
                    labCtx = ctx
                }
            }
        }
        if mmapFD < 0 {
            heapOutPtr = UnsafeMutableRawPointer.allocate(byteCount: outByteCount, alignment: 16)
        }
        let heapOutBytes = heapOutPtr?.bindMemory(to: UInt8.self, capacity: outByteCount)

        func writeAllBytes(_ fd: Int32, _ ptr: UnsafeRawPointer, count total: Int) -> Bool {
            var offset = 0
            while offset < total {
                let n = write(fd, ptr.advanced(by: offset), total - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }

        var yTop = 0
        while yTop < targetH {
            if mmapWriteFailed { break }
            autoreleasepool {
                let rowCount = min(stripH, targetH - yTop)
                let srcTop = max(0, yTop - pad)
                let srcBot = min(targetH, yTop + rowCount + pad)
                let bandH = srcBot - srcTop
                // CoreImage coordinates: y = 0 is bottom of image; top-down row `srcTop..srcBot` maps to CI y = [targetH - srcBot, targetH - srcTop]
                let ciMinY = targetH - srcBot
                let bandRect = CGRect(x: 0, y: ciMinY, width: targetW, height: bandH)
                let bandPixels = targetW * bandH

                var accR = [Float](repeating: 0, count: bandPixels)
                var accG = [Float](repeating: 0, count: bandPixels)
                var accB = [Float](repeating: 0, count: bandPixels)
                var accW = [Float](repeating: 1.0, count: bandPixels)

                if isLinearInput {
                    // True unclamped float32 linear RAW strip fusion (zero >1.0 clipping — H4!)
                    var baseRGBAf = [Float](repeating: 0, count: bandPixels * 4)
                    ciContext.render(
                        alignedTargets[0],
                        toBitmap: &baseRGBAf,
                        rowBytes: targetW * 4 * MemoryLayout<Float>.stride,
                        bounds: bandRect,
                        format: .RGBAf,
                        colorSpace: linearColorSpace
                    )
                    var baseP = [Float](repeating: 0, count: bandPixels * 3)
                    for i in 0..<bandPixels {
                        let p = i * 4
                        let q = i * 3
                        let lr = max(0, baseRGBAf[p])
                        let lg = max(0, baseRGBAf[p + 1])
                        let lb = max(0, baseRGBAf[p + 2])
                        accR[i] = lr; accG[i] = lg; accB[i] = lb
                        baseP[q] = linToPerceptual255(lr)
                        baseP[q + 1] = linToPerceptual255(lg)
                        baseP[q + 2] = linToPerceptual255(lb)
                    }

                    var movRGBAf = [Float](repeating: 0, count: bandPixels * 4)
                    var movP = [Float](repeating: 0, count: bandPixels * 3)
                    for fIdx in 1..<alignedCount {
                        ciContext.render(
                            alignedTargets[fIdx],
                            toBitmap: &movRGBAf,
                            rowBytes: targetW * 4 * MemoryLayout<Float>.stride,
                            bounds: bandRect,
                            format: .RGBAf,
                            colorSpace: linearColorSpace
                        )
                        let fSharpW = frameSharpWeights[fIdx]
                        let fGain = frameLinGains[fIdx]
                        for i in 0..<bandPixels {
                            let p = i * 4
                            let q = i * 3
                            movP[q] = linToPerceptual255(max(0, movRGBAf[p]) * fGain)
                            movP[q + 1] = linToPerceptual255(max(0, movRGBAf[p + 1]) * fGain)
                            movP[q + 2] = linToPerceptual255(max(0, movRGBAf[p + 2]) * fGain)
                        }

                        for by in 0..<bandH {
                            let yPrev = max(0, by - 1) * targetW
                            let yCur = by * targetW
                            let yNext = min(bandH - 1, by + 1) * targetW
                            for bx in 0..<targetW {
                                let i = yCur + bx
                                let p = i * 4
                                if movRGBAf[p + 3] < 0.96 { continue }
                                let q = i * 3
                                let brP = baseP[q], bgP = baseP[q + 1], bbP = baseP[q + 2]
                                let mrP = movP[q], mgP = movP[q + 1], mbP = movP[q + 2]

                                var cDiff = max(abs(mrP - brP), max(abs(mgP - bgP), abs(mbP - bbP)))
                                let blr = max(0, baseRGBAf[p]), blg = max(0, baseRGBAf[p + 1]), blb = max(0, baseRGBAf[p + 2])
                                let mlr = max(0, movRGBAf[p]) * fGain, mlg = max(0, movRGBAf[p + 1]) * fGain, mlb = max(0, movRGBAf[p + 2]) * fGain
                                if blr >= 0.75 || blg >= 0.75 || blb >= 0.75 || mlr >= 0.75 || mlg >= 0.75 || mlb >= 0.75 {
                                    let linDiff = max(abs(mlr - blr), max(abs(mlg - blg), abs(mlb - blb))) * 255.0
                                    cDiff = max(cDiff, linDiff)
                                }

                                let xL = max(0, bx - 1)
                                let xR = min(targetW - 1, bx + 1)
                                let qL  = (yCur + xL) * 3
                                let qR  = (yCur + xR) * 3
                                let qU  = (yPrev + bx) * 3
                                let qD  = (yNext + bx) * 3
                                let qUL = (yPrev + xL) * 3
                                let qUR = (yPrev + xR) * 3
                                let qDL = (yNext + xL) * 3
                                let qDR = (yNext + xR) * 3

                                let patchSum: Float =
                                    abs(mrP - brP) + abs(mgP - bgP) + abs(mbP - bbP) +
                                    abs(movP[qL] - baseP[qL]) + abs(movP[qL + 1] - baseP[qL + 1]) + abs(movP[qL + 2] - baseP[qL + 2]) +
                                    abs(movP[qR] - baseP[qR]) + abs(movP[qR + 1] - baseP[qR + 1]) + abs(movP[qR + 2] - baseP[qR + 2]) +
                                    abs(movP[qU] - baseP[qU]) + abs(movP[qU + 1] - baseP[qU + 1]) + abs(movP[qU + 2] - baseP[qU + 2]) +
                                    abs(movP[qD] - baseP[qD]) + abs(movP[qD + 1] - baseP[qD + 1]) + abs(movP[qD + 2] - baseP[qD + 2]) +
                                    abs(movP[qUL] - baseP[qUL]) + abs(movP[qUL + 1] - baseP[qUL + 1]) + abs(movP[qUL + 2] - baseP[qUL + 2]) +
                                    abs(movP[qUR] - baseP[qUR]) + abs(movP[qUR + 1] - baseP[qUR + 1]) + abs(movP[qUR + 2] - baseP[qUR + 2]) +
                                    abs(movP[qDL] - baseP[qDL]) + abs(movP[qDL + 1] - baseP[qDL + 1]) + abs(movP[qDL + 2] - baseP[qDL + 2]) +
                                    abs(movP[qDR] - baseP[qDR]) + abs(movP[qDR + 1] - baseP[qDR + 1]) + abs(movP[qDR + 2] - baseP[qDR + 2])
                                let patchMean = patchSum / 27.0

                                let gradR = abs(baseP[qR] - baseP[qL]) + abs(baseP[qD] - baseP[qU])
                                let gradG = abs(baseP[qR + 1] - baseP[qL + 1]) + abs(baseP[qD + 1] - baseP[qU + 1])
                                let gradB = abs(baseP[qR + 2] - baseP[qL + 2]) + abs(baseP[qD + 2] - baseP[qU + 2])
                                let grad = min(510.0, max(gradR, max(gradG, gradB)))
                                let edgeTighten: Float = 1.0 / (1.0 + grad / 36.0)
                                let luma = min(255.0, 0.299 * brP + 0.587 * bgP + 0.114 * bbP)
                                let thr = max(5.0, basePatchThr * sqrt(1.0 + luma / 255.0) * (0.45 + 0.55 * edgeTighten))

                                let effDiff = max(patchMean, cDiff * 0.78)
                                let u = effDiff / (thr * 1.30)
                                if u < 1.0 {
                                    let t = 1.0 - u * u
                                    let wt = t * t * fSharpW
                                    accR[i] += mlr * wt
                                    accG[i] += mlg * wt
                                    accB[i] += mlb * wt
                                    accW[i] += wt
                                }
                            }
                        }
                    }
                } else {
                    // Lean 8-bit sRGB JPEG strip fusion (source JPEGs are bounded [0,1]; keeps 48MP Ultra Pixel RAM low!)
                    var baseRGBA = [UInt8](repeating: 0, count: bandPixels * 4)
                    ciContext.render(alignedTargets[0], toBitmap: &baseRGBA, rowBytes: targetW * 4, bounds: bandRect, format: .RGBA8, colorSpace: colorSpace)
                    for i in 0..<bandPixels {
                        let p = i * 4
                        accR[i] = toLin[Int(baseRGBA[p])]
                        accG[i] = toLin[Int(baseRGBA[p + 1])]
                        accB[i] = toLin[Int(baseRGBA[p + 2])]
                    }

                    var movRGBA = [UInt8](repeating: 0, count: bandPixels * 4)
                    for fIdx in 1..<alignedCount {
                        ciContext.render(alignedTargets[fIdx], toBitmap: &movRGBA, rowBytes: targetW * 4, bounds: bandRect, format: .RGBA8, colorSpace: colorSpace)
                        let fSharpW = frameSharpWeights[fIdx]
                        let fGain = frameLinGains[fIdx]
                        let movEq: [Float] = (0..<256).map { linToPerceptual255(toLin[$0] * fGain) }

                        for by in 0..<bandH {
                            let yPrev = max(0, by - 1) * targetW
                            let yCur = by * targetW
                            let yNext = min(bandH - 1, by + 1) * targetW
                            for bx in 0..<targetW {
                                let i = yCur + bx
                                let p = i * 4
                                // Reject out-of-frame warped border pixels cleanly (alpha < 250)
                                if movRGBA[p + 3] < 250 { continue }

                                let br = Int(baseRGBA[p]), bg = Int(baseRGBA[p + 1]), bb = Int(baseRGBA[p + 2])
                                let mrRaw = Int(movRGBA[p]), mgRaw = Int(movRGBA[p + 1]), mbRaw = Int(movRGBA[p + 2])
                                let mr = movEq[mrRaw], mg = movEq[mgRaw], mb = movEq[mbRaw]

                                // Center pixel max-RGB delta in exact gain-matched sRGB + linear-highlight delta (H4)
                                var cDiff = max(abs(mr - Float(br)), max(abs(mg - Float(bg)), abs(mb - Float(bb))))
                                if br >= 225 || bg >= 225 || bb >= 225 || mrRaw >= 225 || mgRaw >= 225 || mbRaw >= 225 {
                                    let linDiff = max(
                                        abs(toLin[mrRaw] * fGain - toLin[br]),
                                        max(abs(toLin[mgRaw] * fGain - toLin[bg]), abs(toLin[mbRaw] * fGain - toLin[bb]))
                                    ) * 255.0
                                    cDiff = max(cDiff, linDiff)
                                }

                                // Full 3x3 (9-tap incl. diagonals) RGB patch difference catches diagonal & sub-pixel ghosting!
                                let xL = max(0, bx - 1)
                                let xR = min(targetW - 1, bx + 1)
                                let pL  = (yCur + xL) * 4
                                let pR  = (yCur + xR) * 4
                                let pU  = (yPrev + bx) * 4
                                let pD  = (yNext + bx) * 4
                                let pUL = (yPrev + xL) * 4
                                let pUR = (yPrev + xR) * 4
                                let pDL = (yNext + xL) * 4
                                let pDR = (yNext + xR) * 4

                                let patchSum: Float =
                                    abs(mr - Float(br)) + abs(mg - Float(bg)) + abs(mb - Float(bb)) +
                                    abs(movEq[Int(movRGBA[pL])] - Float(baseRGBA[pL])) + abs(movEq[Int(movRGBA[pL + 1])] - Float(baseRGBA[pL + 1])) + abs(movEq[Int(movRGBA[pL + 2])] - Float(baseRGBA[pL + 2])) +
                                    abs(movEq[Int(movRGBA[pR])] - Float(baseRGBA[pR])) + abs(movEq[Int(movRGBA[pR + 1])] - Float(baseRGBA[pR + 1])) + abs(movEq[Int(movRGBA[pR + 2])] - Float(baseRGBA[pR + 2])) +
                                    abs(movEq[Int(movRGBA[pU])] - Float(baseRGBA[pU])) + abs(movEq[Int(movRGBA[pU + 1])] - Float(baseRGBA[pU + 1])) + abs(movEq[Int(movRGBA[pU + 2])] - Float(baseRGBA[pU + 2])) +
                                    abs(movEq[Int(movRGBA[pD])] - Float(baseRGBA[pD])) + abs(movEq[Int(movRGBA[pD + 1])] - Float(baseRGBA[pD + 1])) + abs(movEq[Int(movRGBA[pD + 2])] - Float(baseRGBA[pD + 2])) +
                                    abs(movEq[Int(movRGBA[pUL])] - Float(baseRGBA[pUL])) + abs(movEq[Int(movRGBA[pUL + 1])] - Float(baseRGBA[pUL + 1])) + abs(movEq[Int(movRGBA[pUL + 2])] - Float(baseRGBA[pUL + 2])) +
                                    abs(movEq[Int(movRGBA[pUR])] - Float(baseRGBA[pUR])) + abs(movEq[Int(movRGBA[pUR + 1])] - Float(baseRGBA[pUR + 1])) + abs(movEq[Int(movRGBA[pUR + 2])] - Float(baseRGBA[pUR + 2])) +
                                    abs(movEq[Int(movRGBA[pDL])] - Float(baseRGBA[pDL])) + abs(movEq[Int(movRGBA[pDL + 1])] - Float(baseRGBA[pDL + 1])) + abs(movEq[Int(movRGBA[pDL + 2])] - Float(baseRGBA[pDL + 2])) +
                                    abs(movEq[Int(movRGBA[pDR])] - Float(baseRGBA[pDR])) + abs(movEq[Int(movRGBA[pDR + 1])] - Float(baseRGBA[pDR + 1])) + abs(movEq[Int(movRGBA[pDR + 2])] - Float(baseRGBA[pDR + 2]))
                                let patchMean = patchSum / 27.0

                                // Full-RGB local edge gradient (catches pure R/B neon & signage edges as well as green!)
                                let gradR = abs(Int(baseRGBA[pR]) - Int(baseRGBA[pL])) + abs(Int(baseRGBA[pD]) - Int(baseRGBA[pU]))
                                let gradG = abs(Int(baseRGBA[pR + 1]) - Int(baseRGBA[pL + 1])) + abs(Int(baseRGBA[pD + 1]) - Int(baseRGBA[pU + 1]))
                                let gradB = abs(Int(baseRGBA[pR + 2]) - Int(baseRGBA[pL + 2])) + abs(Int(baseRGBA[pD + 2]) - Int(baseRGBA[pU + 2]))
                                let grad = Float(max(gradR, max(gradG, gradB)))
                                let edgeTighten: Float = 1.0 / (1.0 + grad / 36.0)
                                let luma = 0.299 * Float(br) + 0.587 * Float(bg) + 0.114 * Float(bb)
                                let thr = max(5.0, basePatchThr * sqrt(1.0 + luma / 255.0) * (0.45 + 0.55 * edgeTighten))

                                // H5: Sharp Tukey biweight cutoff (hard 0 past 1.30*thr!)
                                let effDiff = max(patchMean, cDiff * 0.78)
                                let u = effDiff / (thr * 1.30)
                                if u < 1.0 {
                                    let t = 1.0 - u * u
                                    let wt = t * t * fSharpW
                                    accR[i] += toLin[mrRaw] * fGain * wt
                                    accG[i] += toLin[mgRaw] * fGain * wt
                                    accB[i] += toLin[mbRaw] * fGain * wt
                                    accW[i] += wt
                                }
                            }
                        }
                    }
                }

                // Write valid rows (skipping top/bottom overlap padding)
                let validStart = yTop - srcTop
                if mmapFD >= 0 {
                    // B4: Stream 4.1MB strip to unlinked temp file + hand off zero-copy to CGDataProvider for labCtx
                    // (eliminates both the 195MB dirty heap buffer AND the 4MB per-strip Data copy!).
                    let stripByteCount = targetW * rowCount * 4
                    let stripRawPtr = UnsafeMutableRawPointer.allocate(byteCount: stripByteCount, alignment: 16)
                    let stripOut = stripRawPtr.bindMemory(to: UInt8.self, capacity: stripByteCount)
                    for r in 0..<rowCount {
                        let srcRow = (validStart + r) * targetW
                        let dstRow = r * targetW
                        if isLinearInput {
                            for x in 0..<targetW {
                                let si = srcRow + x
                                let invW = 1.0 / max(accW[si], 1e-5)
                                let dp = (dstRow + x) * 4
                                stripOut[dp] = linToSrgbHDR(accR[si] * invW)
                                stripOut[dp + 1] = linToSrgbHDR(accG[si] * invW)
                                stripOut[dp + 2] = linToSrgbHDR(accB[si] * invW)
                                stripOut[dp + 3] = 255
                            }
                        } else {
                            for x in 0..<targetW {
                                let si = srcRow + x
                                let invW = 1.0 / max(accW[si], 1e-5)
                                let dp = (dstRow + x) * 4
                                stripOut[dp] = linToSrgb(accR[si] * invW)
                                stripOut[dp + 1] = linToSrgb(accG[si] * invW)
                                stripOut[dp + 2] = linToSrgb(accB[si] * invW)
                                stripOut[dp + 3] = 255
                            }
                        }
                    }
                    if !writeAllBytes(mmapFD, stripRawPtr, count: stripByteCount) {
                        stripRawPtr.deallocate()
                        mmapWriteFailed = true
                    } else if let ctx = labCtx,
                              let sp = CGDataProvider(
                                dataInfo: stripRawPtr,
                                data: stripRawPtr,
                                size: stripByteCount,
                                releaseData: { info, _, _ in info?.deallocate() }
                              ) {
                        if let stripCG = CGImage(
                            width: targetW, height: rowCount,
                            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: targetW * 4,
                            space: colorSpace,
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                            provider: sp, decode: nil, shouldInterpolate: true, intent: .defaultIntent
                        ) {
                            let dstY0 = Int((Double(targetH - (yTop + rowCount)) * Double(labH) / Double(targetH)).rounded())
                            let dstY1 = Int((Double(targetH - yTop) * Double(labH) / Double(targetH)).rounded())
                            ctx.draw(stripCG, in: CGRect(x: 0, y: CGFloat(dstY0), width: CGFloat(labW), height: CGFloat(max(1, dstY1 - dstY0))))
                        }
                    } else {
                        stripRawPtr.deallocate()
                    }
                } else if let outBytes = heapOutBytes {
                    for r in 0..<rowCount {
                        let srcRow = (validStart + r) * targetW
                        let dstRow = (yTop + r) * targetW
                        if isLinearInput {
                            for x in 0..<targetW {
                                let si = srcRow + x
                                let invW = 1.0 / max(accW[si], 1e-5)
                                let dp = (dstRow + x) * 4
                                outBytes[dp] = linToSrgbHDR(accR[si] * invW)
                                outBytes[dp + 1] = linToSrgbHDR(accG[si] * invW)
                                outBytes[dp + 2] = linToSrgbHDR(accB[si] * invW)
                                outBytes[dp + 3] = 255
                            }
                        } else {
                            for x in 0..<targetW {
                                let si = srcRow + x
                                let invW = 1.0 / max(accW[si], 1e-5)
                                let dp = (dstRow + x) * 4
                                outBytes[dp] = linToSrgb(accR[si] * invW)
                                outBytes[dp + 1] = linToSrgb(accG[si] * invW)
                                outBytes[dp + 2] = linToSrgb(accB[si] * invW)
                                outBytes[dp + 3] = 255
                            }
                        }
                    }
                }
            }
            yTop += stripH
        }

        // B4: Release aligned lazy CIImage graphs immediately before wrapping output CGImage & building Lab master
        alignedTargets.removeAll()

        let provider: CGDataProvider?
        if mmapFD >= 0 {
            if mmapWriteFailed {
                _ = close(mmapFD)
                return (base, makeLabUIImage(from: base), 1)
            }
            // Map clean read-only file-backed pages (evictable by iOS VM — NOT dirty Jetsam RAM!) and close fd
            let mapped = mmap(nil, outByteCount, PROT_READ, MAP_SHARED, mmapFD, 0)
            _ = close(mmapFD)
            guard let mappedPtr = mapped, mappedPtr != MAP_FAILED else {
                return (base, makeLabUIImage(from: base), 1)
            }
            provider = CGDataProvider(
                dataInfo: nil,
                data: mappedPtr,
                size: outByteCount,
                releaseData: { _, data, size in
                    _ = munmap(UnsafeMutableRawPointer(mutating: data), size)
                }
            )
            if provider == nil {
                _ = munmap(mappedPtr, outByteCount)
                return (base, makeLabUIImage(from: base), 1)
            }
        } else if let rawPtr = heapOutPtr {
            provider = CGDataProvider(
                dataInfo: rawPtr,
                data: rawPtr,
                size: outByteCount,
                releaseData: { info, _, _ in info?.deallocate() }
            )
            if provider == nil {
                rawPtr.deallocate()
                return (base, makeLabUIImage(from: base), 1)
            }
        } else {
            return (base, makeLabUIImage(from: base), 1)
        }

        guard let dataProvider = provider,
              let cg = CGImage(
                width: targetW, height: targetH,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: targetW * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: dataProvider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            return (base, makeLabUIImage(from: base), 1)
        }

        // B4 + M5: Ungraded Lab master (incremental `labCtx` on 48MP mmap; independent CGContext downscale above
        // `labMasterEdge`, so `lastCapturedFull` never pins a buffer larger than an ordinary 12MP photo)
        let labImage: UIImage
        if let ctx = labCtx, let labCG = ctx.makeImage() {
            labImage = UIImage(cgImage: labCG)
        } else if max(targetW, targetH) <= Self.labMasterEdge {
            labImage = UIImage(cgImage: cg)
        } else {
            labImage = makeDownscaledLabImage(from: cg, maxEdge: Self.labMasterEdge) ?? UIImage(cgImage: cg)
        }
        labCtx = nil

        var mergedCI = CIImage(cgImage: cg)
        // Subtle crisp detail reconstruction without halo overshoot
        let sh = CIFilter.sharpenLuminance()
        sh.inputImage = mergedCI
        sh.sharpness = upscaleFactor > 1.15 ? 0.34 : 0.18
        sh.radius = upscaleFactor > 1.15 ? 1.3 : 1.0
        mergedCI = (sh.outputImage ?? mergedCI).cropped(to: targetRect)

        return (mergedCI, labImage, alignedCount)
    }

    /// EXIF of a capture for a re-encoded upright copy: no stale size, rotation or HDR gain map tags.
    static func uprightMetadata(from exif: ExifMetadata) -> [String: Any] {
        var meta = exif.rawProperties
        for k in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth, kCGImagePropertyColorModel, kCGImagePropertyProfileName] { meta[k] = nil }
        meta[kCGImagePropertyOrientation] = 1
        if var apple = meta[kCGImagePropertyMakerAppleDictionary] as? [CFString: Any] {
            apple["33" as CFString] = nil
            apple["48" as CFString] = nil
            meta[kCGImagePropertyMakerAppleDictionary] = apple
        }
        if var tiff = meta[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            meta[kCGImagePropertyTIFFDictionary] = tiff
        }
        return Dictionary(uniqueKeysWithValues: meta.map { ($0.key as String, $0.value) })
    }

    /// Adds an untouched DNG file to the Photos library.
    func saveDngToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "XPanLeica", code: 13, userInfo: [NSLocalizedDescriptionKey: "Photos library permission denied"])
        }
        try await PHPhotoLibrary.shared().performChanges {
            let opts = PHAssetResourceCreationOptions()
            opts.uniformTypeIdentifier = "com.adobe.raw-image"
            opts.originalFilename = "XPAN_\(UUID().uuidString.prefix(8)).dng"
            PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: opts)
        }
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
        // Normalize orientation to `.up` before writing kCGImagePropertyOrientation = 1 (Item 7 safety)
        let uprightImage: UIImage
        if image.imageOrientation == .up {
            uprightImage = image
        } else {
            let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
            uprightImage = UIGraphicsImageRenderer(size: image.size, format: fmt).image { _ in
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
        }
        guard let cg = uprightImage.cgImage else {
            throw NSError(domain: "XPanLeica", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid image"])
        }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "XPanLeica", code: 11, userInfo: [NSLocalizedDescriptionKey: "JPEG encoder error"])
        }

        var meta = exif.rawProperties
        // Remove stale Apple MakerNote HDR headroom / gainmap tags when re-encoding an upright-rotated or graded JPEG.
        // Attaching the raw landscape sensor HDR GainMap onto an upright-decoded (orientation=1) portrait JPEG causes
        // iOS Photos EDR to render a 90°-rotated translucent ghost overlay on top of the image!
        meta[kCGImagePropertyOrientation] = 1
        meta[kCGImageDestinationLossyCompressionQuality] = 0.97
        if var makerApple = meta[kCGImagePropertyMakerAppleDictionary] as? [CFString: Any] {
            // Strip Apple HDR gainmap headroom keys (33 & 48) so Photos doesn't expect a missing/rotated gainmap
            makerApple.removeValue(forKey: "33" as CFString)
            makerApple.removeValue(forKey: "48" as CFString)
            meta[kCGImagePropertyMakerAppleDictionary] = makerApple
        }
        var tiff = (meta[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFSoftware] = "Auri (\(filterName))"
        tiff[kCGImagePropertyTIFFOrientation] = 1
        meta[kCGImagePropertyTIFFDictionary] = tiff

        CGImageDestinationAddImage(dest, cg, meta as CFDictionary)
        // Only attach the original HDR gainmap if it is strictly orientation=1 AND exact matching aspect ratio!
        // Since decodeUpright physically rotates sensor-landscape photos to portrait orientation=1, never attach
        // a rotated or cropped auxiliary gainmap.
        if allowGainmap,
           let gainmapAux = exif.hdrGainmapAuxiliary,
           let origOrient = exif.rawProperties[kCGImagePropertyOrientation] as? Int,
           origOrient == 1,
           let desc = gainmapAux[kCGImageAuxiliaryDataInfoDataDescription as AnyHashable] as? [AnyHashable: Any],
           let gmW = (desc["Width"] as? NSNumber)?.doubleValue,
           let gmH = (desc["Height"] as? NSNumber)?.doubleValue,
           gmW > 0, gmH > 0 {
            let imgAspect = Double(cg.width) / Double(max(1, cg.height))
            let gmAspect = gmW / gmH
            if abs(imgAspect - gmAspect) < 0.02 {
                CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeHDRGainMap, gainmapAux as CFDictionary)
            }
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

        // M9: Pair DNG as .alternatePhoto ONLY when original capture and DNG orientations match AND oriented pixel
        // dimensions match (within ±4px rounding tolerance, snapped exact before encoding; genuinely mismatched
        // resolutions fail fast to dual-asset save without degrading JPEG resolution or risking assetsd rejection).
        // For non-1 orientations (Portrait 6, Upside-Down 8, Landscape Right 3), re-orient the paired JPEG back to
        // raw sensor layout via inverse(dngOrient) and write matching EXIF/TIFF orientation = dngOrient!
        let origOrient = (exif.rawProperties[kCGImagePropertyOrientation] as? Int) ?? 1
        let pairSpec: (orient: Int, dngW: Int, dngH: Int)? = {
            guard canPairRaw,
                  let src = CGImageSourceCreateWithData(dng as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let dw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
                  let dh = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
                  dw > 0, dh > 0 else { return nil }
            let dngOrient = (props[kCGImagePropertyOrientation] as? Int) ?? 1
            guard origOrient == dngOrient else { return nil }
            let dngW = Int(dw.rounded())
            let dngH = Int(dh.rounded())
            let orientedDngW = (5...8).contains(dngOrient) ? dngH : dngW
            let orientedDngH = (5...8).contains(dngOrient) ? dngW : dngH
            // Require matching oriented dimensions (<=4px rounding tolerance) so PhotoKit assetsd receives exact parity!
            guard abs(cg.width - orientedDngW) <= 4, abs(cg.height - orientedDngH) <= 4 else { return nil }
            return (dngOrient, dngW, dngH)
        }()

        // M9: Explicit exhaustive EXIF 1..8 -> inverse CGImagePropertyOrientation mapping (no raw-value passthrough!)
        func inverseExifOrientation(_ exifOrient: Int) -> CGImagePropertyOrientation {
            switch exifOrient {
            case 1: return .up            // Identity
            case 2: return .upMirrored    // Flip horizontal (self-inverse)
            case 3: return .down          // Rotate 180° (self-inverse)
            case 4: return .downMirrored  // Flip vertical (self-inverse)
            case 5: return .leftMirrored  // Transpose (self-inverse)
            case 6: return .left          // Inverse of 90° CW (.right) is 90° CCW (.left)
            case 7: return .rightMirrored // Transverse (self-inverse)
            case 8: return .right         // Inverse of 90° CCW (.left) is 90° CW (.right)
            default: return .up
            }
        }

        if let spec = pairSpec {
            let pairedJpegData: Data? = {
                if spec.orient == 1 && cg.width == spec.dngW && cg.height == spec.dngH {
                    return jpegData
                }
                let inv = inverseExifOrientation(spec.orient)
                var unrotatedCI = normalizeOrigin(CIImage(cgImage: cg).oriented(inv))
                let ext = unrotatedCI.extent
                if Int(ext.width.rounded()) != spec.dngW || Int(ext.height.rounded()) != spec.dngH {
                    let sx = CGFloat(spec.dngW) / max(1.0, ext.width)
                    let sy = CGFloat(spec.dngH) / max(1.0, ext.height)
                    unrotatedCI = unrotatedCI
                        .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                        .cropped(to: CGRect(x: 0, y: 0, width: spec.dngW, height: spec.dngH))
                }
                let targetRect = CGRect(x: 0, y: 0, width: spec.dngW, height: spec.dngH)
                guard let unrotatedCG = ciContext.createCGImage(unrotatedCI, from: targetRect) else { return nil }
                let pairedOut = NSMutableData()
                guard let pDest = CGImageDestinationCreateWithData(pairedOut, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
                var pMeta = meta
                pMeta[kCGImagePropertyOrientation] = spec.orient
                var pTiff = (pMeta[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
                pTiff[kCGImagePropertyTIFFOrientation] = spec.orient
                pMeta[kCGImagePropertyTIFFDictionary] = pTiff
                CGImageDestinationAddImage(pDest, unrotatedCG, pMeta as CFDictionary)
                guard CGImageDestinationFinalize(pDest) else { return nil }
                return pairedOut as Data
            }()
            if let pairedJpeg = pairedJpegData {
                do {
                    try dng.write(to: tempDngURL, options: .atomic)
                    try await PHPhotoLibrary.shared().performChanges {
                        let req = PHAssetCreationRequest.forAsset()
                        let jpgOpts = PHAssetResourceCreationOptions()
                        jpgOpts.uniformTypeIdentifier = UTType.jpeg.identifier
                        jpgOpts.originalFilename = "XPAN_\(fileStamp).jpg"
                        req.addResource(with: .photo, data: pairedJpeg, options: jpgOpts)

                        let rawOpts = PHAssetResourceCreationOptions()
                        rawOpts.uniformTypeIdentifier = "com.adobe.raw-image"
                        rawOpts.originalFilename = "XPAN_\(fileStamp).dng"
                        rawOpts.shouldMoveFile = true
                        req.addResource(with: .alternatePhoto, fileURL: tempDngURL, options: rawOpts)
                    }
                    return jpegData
                } catch {
                    // Paired RAW+JPEG rejected by assetsd -> fall back cleanly to upright JPEG + standalone DNG assets.
                    try? FileManager.default.removeItem(at: tempDngURL)
                }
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
        let protectHighlights = m.hk ?? false

        @inline(__always)
        func curve(_ v: Float, _ gain: Float) -> Float {
            var x = max(0, min(1, v * gain))
            let s = x * x * (3.0 - 2.0 * x)
            if protectHighlights && a > 0 && x > 0.72 {
                let u = max(0, min(1, (x - 0.72) / 0.28))
                let hiKeep = 1.0 - 0.55 * u * u
                x = x + (s - x) * (a * hiKeep)
            } else {
                x = x * (1.0 - a) + s * a
            }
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
        iso: Float = 100,
        zoomRatio: Float = 1.0,
        isPreview: Bool = false
    ) -> CIImage {
        let t = Float(max(0, min(1, strength)))
        func mix(_ v: Float) -> Float { 1.0 + (v - 1.0) * t }
        var out = ci
        switch preset {
        case "leica_authentic":
            return applyAuthenticLeicaApkLook(to: ci, isVibrant: false, strength: strength, isLowLight: isLowLight, metrics: metrics, iso: iso, zoomRatio: zoomRatio, isPreview: isPreview)
        case "leica_vibrant":
            return applyAuthenticLeicaApkLook(to: ci, isVibrant: true, strength: strength, isLowLight: isLowLight, metrics: metrics, iso: iso, zoomRatio: zoomRatio, isPreview: isPreview)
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
