import Foundation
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
        case .cameraLookCLU1: return "CLU1"
        case .portraitLeica: return "PORTRAIT"
        case .aiSceneLeica: return "SCENE"
        case .cubeMadrid: return nil
        case .customUserCube: return "CUBE"
        case .logProfile: return "LOG"
        case .hdrToneIpe: return "IPE"
        case .proPaletteDetent: return "PRO"
        }
    }

    var shortDescription: String {
        switch self {
        case .original: return "Unprocessed sensor output"
        case .m9Legendary: return "M9 Legendary · FilmInput + m9_distill + B43 + LCT1 + StockShading"
        case .m9Vibrant: return "M9 Vibrant · m9_distill + B43 + LeicaDaylight + StockShading"
        case .m3Monopan: return "M3 Monopan · FilmInput + m3.bin + Silver-Halide S-Curve & Grain"
        case .leicaAuthentic: return "Leica Authentic · FilmInput + B43 + LeicaDaylight + M9.bin + IPE"
        case .leicaVibrant: return "Leica Vibrant · FilmInput + B43 + Vibrant Daylight + M9.bin + IPE"
        case .leicaM9CCD: return "Leica M9 CCD · Classic CCD 3D LUT + Madrid Finish"
        case .leicaColorV3(let m): return "Leica Color V3 (Mode \(m)) · LCT1 SceneTransfer Profile"
        case .leicaColorM9Bin: return "Leica Signature · 3D LUT + M9.bin Optical Shading"
        case .leicaCvBixi: return "Leica CV-Style · LUT + LeicaDaylight + M9.bin + IPE"
        case .leicaPreset: return "Leica Signature · Classic Optical Color Preset"
        case .monochromeCube: return "Leica Monochrome · Pure B&W LUT + Madrid Finish"
        case .xpanMono: return "XPan Monochrome · Procedural Film Cube + M3 Silver-Halide Grain"
        case .cameraLookCLU1: return "CameraLook · Exact CLU1 Tetrahedral LUT + ToneMath.film"
        case .portraitLeica: return "Leica Portrait · 3D LUT + Vision Skin Protection + Madrid"
        case .aiSceneLeica(let sc): return "Leica AI Scene (\(sc)) · 3D LUT + M9 Scene-Adaptive Bin"
        case .cubeMadrid: return "3D LUT + Madrid Density Finish"
        case .customUserCube: return "Imported .cube 3D LUT"
        case .logProfile: return "Technical Log Profile · Pure 3D LUT Transform"
        case .hdrToneIpe: return "Leica IPE HDR · 3D LUT + Metadata-Routed gamma152 + cc15"
        case .proPaletteDetent: return "Leica Pro Palette · Catalog Detent LUT"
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

        case .nightRaw:
            // SoftwareRaw Night Burst: strictly linear unboosted sensor development (all boosts, local tone-mapping,
            // sharpening, contrast, gamut mapping, and all NR zeroed) so multi-frame float stacking averages real photons!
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
                rawFilter.colorNoiseReductionAmount = 0.0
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
        to input: CIImage,
        params: RenderParams,
        iso: Float = 100,
        isPreview: Bool = false,
        statsOverride: LunaSceneStats? = nil
    ) -> CIImage {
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

    // MARK: - Photometrically-Verified Homographic & Sub-Pixel Registration (Shared by HQ, HQ RAW, Ultra Pixel, Night, LongExp)

    /// Evaluates interior photometric error (Mean Absolute Luminance Difference) between `reference` and `candidate`
    /// on a compact 256px grid, ignoring borders & transparent out-of-frame pixels. Lower is strictly better!
    func alignmentResidualMAD(reference: CIImage, candidate: CIImage, evalLongEdge: CGFloat = 256.0) -> Float {
        let refExt = reference.extent
        guard refExt.width > 32, refExt.height > 32 else { return .greatestFiniteMagnitude }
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

        // Score the central 80% (avoids warped border dropouts) with edge emphasis
        let x0 = w / 10, x1 = w - w / 10
        let y0 = h / 10, y1 = h - h / 10
        var sumErr: Double = 0
        var sumW: Double = 0
        var validCnt = 0
        for y in y0..<y1 {
            let row = y * w
            for x in x0..<x1 {
                let p = (row + x) * 4
                if candBuf[p + 3] < 240 { continue }
                let dr = abs(Int(refBuf[p]) - Int(candBuf[p]))
                let dg = abs(Int(refBuf[p + 1]) - Int(candBuf[p + 1]))
                let db = abs(Int(refBuf[p + 2]) - Int(candBuf[p + 2]))
                // Emphasize high-gradient edge pixels so edge double-vision is heavily penalized!
                let pr = (row + min(w - 1, x + 1)) * 4
                let pb = (min(h - 1, y + 1) * w + x) * 4
                let grad = abs(Int(refBuf[p + 1]) - Int(refBuf[pr + 1])) + abs(Int(refBuf[p + 1]) - Int(refBuf[pb + 1]))
                let edgeW = 1.0 + Double(min(60, grad)) * 0.06
                let err = (Double(dr) + Double(dg) * 2.0 + Double(db)) * 0.25
                sumErr += err * edgeW
                sumW += edgeW
                validCnt += 1
            }
        }
        let expected = max(1, (x1 - x0) * (y1 - y0))
        guard validCnt > expected / 2, sumW > 1.0 else { return .greatestFiniteMagnitude }
        return Float(sumErr / sumW)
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
    private func refineSubPixelShift(reference: CIImage, warped: CIImage, targetRect: CGRect) -> CIImage {
        var bestDx: CGFloat = 0
        var bestDy: CGFloat = 0
        var bestErr = alignmentCenterCropMAD(reference: reference, candidate: warped)
        guard bestErr.isFinite else { return warped }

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
        if abs(bestDx) > 0.05 || abs(bestDy) > 0.05 {
            return warped.transformed(by: CGAffineTransform(translationX: bestDx, y: bestDy)).cropped(to: targetRect)
        }
        return warped
    }

    /// Full 3x3 projective homography alignment (`VNHomographicImageRegistrationRequest` -> `CIPerspectiveTransform`)
    /// with empirical forward/inverse/translation photometric selection AND sub-pixel polish!
    /// Handles handheld X/Y shift, wrist roll, pitch, and yaw with zero double-edge ghosting.
    func alignImageHomography(
        reference: CIImage,
        moving: CIImage,
        maxCornerShiftFraction: CGFloat = 0.075,
        refineSubPixel: Bool = true,
        maxAcceptedMAD: Float = 15.0,
        regLongEdge: CGFloat = 1024.0
    ) -> CIImage? {
        let refNorm = normalizeOrigin(reference)
        let movNorm = normalizeOrigin(moving)
        let targetRect = refNorm.extent
        let w = targetRect.width
        let h = targetRect.height
        guard w > 64, h > 64 else { return movNorm }

        let regScale = min(1.0, regLongEdge / max(w, h))
        let refSmall = refNorm.transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))
        let movSmall = movNorm.transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))

        let idErr = alignmentResidualMAD(reference: refNorm, candidate: movNorm, evalLongEdge: 320.0)
        var bestImg: CIImage = movNorm
        var bestErr: Float = idErr
        var usedTransform = false

        let homReq = VNHomographicImageRegistrationRequest(targetedCIImage: movSmall)
        let handler = VNImageRequestHandler(ciImage: refSmall, options: [.ciContext: ciContext])
        if (try? handler.perform([homReq])) != nil,
           let obs = homReq.results?.first as? VNImageHomographicAlignmentObservation {
            let m = obs.warpTransform
            let candidates: [simd_float3x3] = [m, m.inverse]
            for mat in candidates {
                if let warped = applyHomographyMatrix(mat, to: movNorm, targetRect: targetRect, regScale: regScale, maxCornerShiftFraction: maxCornerShiftFraction) {
                    let err = alignmentResidualMAD(reference: refNorm, candidate: warped, evalLongEdge: 320.0)
                    if err < bestErr {
                        bestErr = err
                        bestImg = warped
                        usedTransform = true
                    }
                }
            }
        }

        // Also check pure translation in case homography overfit on a low-texture scene
        if let shift = computeAlignmentTransform(reference: refNorm, moving: movNorm, maxShiftFraction: maxCornerShiftFraction) {
            let transImg = movNorm.transformed(by: shift).cropped(to: targetRect)
            let transErr = alignmentResidualMAD(reference: refNorm, candidate: transImg, evalLongEdge: 320.0)
            if transErr < bestErr {
                bestErr = transErr
                bestImg = transImg
                usedTransform = (abs(shift.tx) > 0.01 || abs(shift.ty) > 0.01)
            }
        }

        // Strict H-A2 acceptance gate:
        // 1. Hard absolute MAD cap (default 15.0 for HQ/UP, 18.0 for high-ISO Night) — never blend unaligned frames!
        // 2. Above 10 MAD: reject identity outright, and require transformed frames to beat identity by >=10%.
        if !bestErr.isFinite || bestErr > maxAcceptedMAD {
            return nil
        }
        if bestErr > 10.0 {
            if !usedTransform || bestErr > idErr * 0.90 {
                return nil
            }
        }

        if refineSubPixel {
            bestImg = refineSubPixelShift(reference: refNorm, warped: bestImg, targetRect: targetRect)
        }
        return bestImg
    }

    // MARK: - Strip-Streamed Homographic Multi-Frame HQ / HQ RAW / Ultra Pixel Super-Res Merge

    /// Aligns all burst frames onto the SHARPEST anchor via full 3x3 photometrically-verified homography + sub-pixel polish,
    /// streams 512-row horizontal strips (low RAM even at 48MP!) with 3x3 RGB patch + edge-gradient anti-ghosting,
    /// eliminating edge ghosting halos and 48MP Jetsam OOM crashes!
    func mergeMultiFrameCI(
        _ frames: [CIImage],
        upscaleFactor: CGFloat = 1.0,
        iso: Float = 100
    ) -> (image: CIImage, alignedCount: Int)? {
        guard !frames.isEmpty else { return nil }

        // 1. Pick the SHARPEST frame as the reference anchor (shutter-press frame 0 is often the shakiest!)
        let normalizedFrames = frames.map { normalizeOrigin($0) }
        var scored: [(idx: Int, ci: CIImage, sharp: Float)] = normalizedFrames.enumerated().map { (i, ci) in
            (i, ci, LunaNightAccumulator.sharpnessScore(of: ci, ciContext: ciContext))
        }
        scored.sort { $0.sharp > $1.sharp }

        let base = scored[0].ci
        let bestSharp = max(scored[0].sharp, 0.2)
        let baseW = base.extent.width
        let baseH = base.extent.height

        // Cap output sensibly (supports native 48MP 8064x6048 or 1.8x super-res from 12MP -> ~6400x4800)
        let maxOutEdge: CGFloat = upscaleFactor > 1.05 ? 6400.0 : 8064.0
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

        if scored.count == 1 {
            return (scaleToTarget(base), 1)
        }

        // 2. Build lazy aligned CIImage graphs for all sharp, well-aligned frames (zero full-frame bitmap RAM!)
        var alignedTargets: [CIImage] = [scaleToTarget(base)]
        for k in 1..<scored.count {
            // Reject mid-burst orientation / dimension mismatches cleanly
            let candExt = scored[k].ci.extent
            guard abs(candExt.width - baseW) <= 2, abs(candExt.height - baseH) <= 2 else { continue }
            // Reject motion-blurred frames (< 72% of sharpest anchor)
            if scored[k].sharp < bestSharp * 0.72 { continue }
            guard let warped = alignImageHomography(
                reference: base,
                moving: scored[k].ci,
                maxCornerShiftFraction: 0.065,
                refineSubPixel: true
            ) else {
                continue
            }
            alignedTargets.append(scaleToTarget(warped))
        }

        let alignedCount = alignedTargets.count
        if alignedCount == 1 {
            return (alignedTargets[0], 1)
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

        // ISO-adaptive tight RGB patch threshold (strict on edges so zero double-edge ghosting ever survives!)
        let isoBoost = Float(max(1.0, min(2.0, sqrt(Double(max(100, iso)) / 100.0))))
        let basePatchThr: Float = (upscaleFactor > 1.1 ? 11.5 : 10.5) * isoBoost

        // 3. Stream in 512-row horizontal strips into a SINGLE zero-copy output buffer (no duplicate 195MB Data copy!).
        // Note: CoreImage render(toBitmap:bounds:) renders with CoreImage y=0 at bottom and bitmap row 0 at top of bounds!
        let outByteCount = targetW * targetH * 4
        let outRawPtr = UnsafeMutableRawPointer.allocate(byteCount: outByteCount, alignment: 16)
        let outBytes = outRawPtr.bindMemory(to: UInt8.self, capacity: outByteCount)
        let stripH = 512
        let pad = 1 // 1px halo for full 3x3 patch comparison

        var yTop = 0
        while yTop < targetH {
            autoreleasepool {
                let rowCount = min(stripH, targetH - yTop)
                let srcTop = max(0, yTop - pad)
                let srcBot = min(targetH, yTop + rowCount + pad)
                let bandH = srcBot - srcTop
                // CoreImage coordinates: y = 0 is bottom of image; top-down row `srcTop..srcBot` maps to CI y = [targetH - srcBot, targetH - srcTop]
                let ciMinY = targetH - srcBot
                let bandRect = CGRect(x: 0, y: ciMinY, width: targetW, height: bandH)
                let bandPixels = targetW * bandH

                var baseRGBA = [UInt8](repeating: 0, count: bandPixels * 4)
                ciContext.render(alignedTargets[0], toBitmap: &baseRGBA, rowBytes: targetW * 4, bounds: bandRect, format: .RGBA8, colorSpace: colorSpace)

                var accR = [Float](repeating: 0, count: bandPixels)
                var accG = [Float](repeating: 0, count: bandPixels)
                var accB = [Float](repeating: 0, count: bandPixels)
                var accW = [Float](repeating: 1.0, count: bandPixels)
                for i in 0..<bandPixels {
                    let p = i * 4
                    accR[i] = toLin[Int(baseRGBA[p])]
                    accG[i] = toLin[Int(baseRGBA[p + 1])]
                    accB[i] = toLin[Int(baseRGBA[p + 2])]
                }

                var movRGBA = [UInt8](repeating: 0, count: bandPixels * 4)
                for fIdx in 1..<alignedCount {
                    ciContext.render(alignedTargets[fIdx], toBitmap: &movRGBA, rowBytes: targetW * 4, bounds: bandRect, format: .RGBA8, colorSpace: colorSpace)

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
                            let mr = Int(movRGBA[p]), mg = Int(movRGBA[p + 1]), mb = Int(movRGBA[p + 2])

                            // Center pixel max-RGB delta (catches colored moving objects even with identical luma!)
                            let cDiff = Float(max(abs(mr - br), max(abs(mg - bg), abs(mb - bb))))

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

                            let patchSum =
                                abs(mr - br) + abs(mg - bg) + abs(mb - bb) +
                                abs(Int(movRGBA[pL]) - Int(baseRGBA[pL])) + abs(Int(movRGBA[pL + 1]) - Int(baseRGBA[pL + 1])) + abs(Int(movRGBA[pL + 2]) - Int(baseRGBA[pL + 2])) +
                                abs(Int(movRGBA[pR]) - Int(baseRGBA[pR])) + abs(Int(movRGBA[pR + 1]) - Int(baseRGBA[pR + 1])) + abs(Int(movRGBA[pR + 2]) - Int(baseRGBA[pR + 2])) +
                                abs(Int(movRGBA[pU]) - Int(baseRGBA[pU])) + abs(Int(movRGBA[pU + 1]) - Int(baseRGBA[pU + 1])) + abs(Int(movRGBA[pU + 2]) - Int(baseRGBA[pU + 2])) +
                                abs(Int(movRGBA[pD]) - Int(baseRGBA[pD])) + abs(Int(movRGBA[pD + 1]) - Int(baseRGBA[pD + 1])) + abs(Int(movRGBA[pD + 2]) - Int(baseRGBA[pD + 2])) +
                                abs(Int(movRGBA[pUL]) - Int(baseRGBA[pUL])) + abs(Int(movRGBA[pUL + 1]) - Int(baseRGBA[pUL + 1])) + abs(Int(movRGBA[pUL + 2]) - Int(baseRGBA[pUL + 2])) +
                                abs(Int(movRGBA[pUR]) - Int(baseRGBA[pUR])) + abs(Int(movRGBA[pUR + 1]) - Int(baseRGBA[pUR + 1])) + abs(Int(movRGBA[pUR + 2]) - Int(baseRGBA[pUR + 2])) +
                                abs(Int(movRGBA[pDL]) - Int(baseRGBA[pDL])) + abs(Int(movRGBA[pDL + 1]) - Int(baseRGBA[pDL + 1])) + abs(Int(movRGBA[pDL + 2]) - Int(baseRGBA[pDL + 2])) +
                                abs(Int(movRGBA[pDR]) - Int(baseRGBA[pDR])) + abs(Int(movRGBA[pDR + 1]) - Int(baseRGBA[pDR + 1])) + abs(Int(movRGBA[pDR + 2]) - Int(baseRGBA[pDR + 2]))
                            let patchMean = Float(patchSum) / 27.0

                            // Full-RGB local edge gradient (catches pure R/B neon & signage edges as well as green!)
                            let gradR = abs(Int(baseRGBA[pR]) - Int(baseRGBA[pL])) + abs(Int(baseRGBA[pD]) - Int(baseRGBA[pU]))
                            let gradG = abs(Int(baseRGBA[pR + 1]) - Int(baseRGBA[pL + 1])) + abs(Int(baseRGBA[pD + 1]) - Int(baseRGBA[pU + 1]))
                            let gradB = abs(Int(baseRGBA[pR + 2]) - Int(baseRGBA[pL + 2])) + abs(Int(baseRGBA[pD + 2]) - Int(baseRGBA[pU + 2]))
                            let grad = Float(max(gradR, max(gradG, gradB)))
                            let edgeTighten: Float = 1.0 / (1.0 + grad / 36.0)
                            let luma = 0.299 * Float(br) + 0.587 * Float(bg) + 0.114 * Float(bb)
                            let thr = max(5.5, basePatchThr * sqrt(1.0 + luma / 64.0) * (0.42 + 0.58 * edgeTighten))

                            // Combine patch + center RGB error with sharp Tukey biweight cutoff (hard 0 past 1.8*thr!)
                            let effDiff = max(patchMean, cDiff * 0.72)
                            let u = effDiff / (thr * 1.8)
                            if u < 1.0 {
                                let t = 1.0 - u * u
                                let wt = t * t
                                accR[i] += toLin[mr] * wt
                                accG[i] += toLin[mg] * wt
                                accB[i] += toLin[mb] * wt
                                accW[i] += wt
                            }
                        }
                    }
                }

                // Write valid rows (skipping top/bottom overlap padding) directly into single output buffer
                let validStart = yTop - srcTop
                for r in 0..<rowCount {
                    let srcRow = (validStart + r) * targetW
                    let dstRow = (yTop + r) * targetW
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
            yTop += stripH
        }

        // Zero-copy CGDataProvider takes ownership of `outRawPtr` and deallocates it when CGImage finishes!
        guard let provider = CGDataProvider(
            dataInfo: outRawPtr,
            data: outRawPtr,
            size: outByteCount,
            releaseData: { info, _, _ in info?.deallocate() }
        ) else {
            outRawPtr.deallocate()
            return (base, alignedCount)
        }
        guard let cg = CGImage(
                width: targetW, height: targetH,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: targetW * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            return (base, alignedCount)
        }

        var mergedCI = CIImage(cgImage: cg)
        // Subtle crisp detail reconstruction without halo overshoot
        let sh = CIFilter.sharpenLuminance()
        sh.inputImage = mergedCI
        sh.sharpness = upscaleFactor > 1.15 ? 0.34 : 0.18
        sh.radius = upscaleFactor > 1.15 ? 1.3 : 1.0
        mergedCI = (sh.outputImage ?? mergedCI).cropped(to: targetRect)

        return (mergedCI, alignedCount)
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
        tiff[kCGImagePropertyTIFFSoftware] = "XPan Leica (\(filterName))"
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

        // Only pair DNG as .alternatePhoto when original orientation was 1 AND DNG aspect/dimensions match the JPEG
        // (prevents XPan/3:2/16:9/1:1 cropped or framed JPEGs from pairing with a mismatched full-frame 4:3 DNG!).
        let origOrient = (exif.rawProperties[kCGImagePropertyOrientation] as? Int) ?? 1
        let dngMatchesJpeg: Bool = {
            guard origOrient == 1,
                  let src = CGImageSourceCreateWithData(dng as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let dw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
                  let dh = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
                  dw > 0, dh > 0 else { return false }
            let dngOrient = (props[kCGImagePropertyOrientation] as? Int) ?? 1
            guard dngOrient == 1 else { return false }
            let jpgAspect = Double(cg.width) / Double(max(1, cg.height))
            let dngAspect = dw / dh
            return abs(jpgAspect - dngAspect) < 0.02
        }()
        if canPairRaw && dngMatchesJpeg {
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
