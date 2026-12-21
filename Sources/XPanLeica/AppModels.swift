import Foundation
import SwiftUI
import UIKit

// MARK: - Core Enums

enum CaptureBody: String, CaseIterable, Codable, Identifiable {
    case xpan = "xpan"   // 65:24 panoramic
    case photo43 = "x2d" // 4:3 (X2D II vertical 3:4 viewfinder in portrait)
    case ratio32 = "32"  // 3:2 classic Leica
    case ratio169 = "169"
    case ratio11 = "11"

    var id: String { rawValue }

    var pillLabel: String {
        switch self {
        case .xpan: return "XPAN"
        case .photo43: return "4:3"
        case .ratio32: return "3:2"
        case .ratio169: return "16:9"
        case .ratio11: return "1:1"
        }
    }

    var badgeLabel: String {
        switch self {
        case .xpan: return "65:24"
        case .photo43: return "4:3"
        case .ratio32: return "3:2"
        case .ratio169: return "16:9"
        case .ratio11: return "1:1"
        }
    }

    var menuTitle: String {
        switch self {
        case .xpan: return "65:24 · XPAN"
        case .photo43: return "4:3 · Full Sensor"
        case .ratio32: return "3:2 · Classic"
        case .ratio169: return "16:9 · Widescreen"
        case .ratio11: return "1:1 · Square"
        }
    }

    static let photoAspectRatios: [CaptureBody] = [.photo43, .ratio32, .ratio169, .ratio11]

    var aspectRatio: CGFloat {
        switch self {
        case .xpan: return 65.0 / 24.0
        case .photo43: return 4.0 / 3.0
        case .ratio32: return 3.0 / 2.0
        case .ratio169: return 16.0 / 9.0
        case .ratio11: return 1.0
        }
    }

    var isXPan: Bool { self == .xpan }
}

/// Gravity-derived physical camera orientation (works even when iOS Portrait Orientation Lock is enabled).
enum DeviceCaptureOrientation: Int, Equatable, Sendable {
    case portrait = 0           // Upright portrait (earpiece top, gravity -Y)
    case landscapeLeft = 1      // Turned 90° CCW (earpiece left, power button top, gravity -X)
    case landscapeRight = 2     // Turned 90° CW (earpiece right, volume buttons top, gravity +X)
    case portraitUpsideDown = 3 // Upside down (earpiece bottom, gravity +Y)

    var isLandscape: Bool {
        self == .landscapeLeft || self == .landscapeRight
    }

    /// Hardware `AVCaptureConnection.videoRotationAngle` for `photoOutput` so JPEG & DNG save right-side-up.
    /// `portraitBaseAngle` comes from `AVCaptureDevice.RotationCoordinator` (90° on legacy landscape sensors /
    /// iPhone 16 & below / back cameras; 0° on iPhone 17+ front square sensor).
    func photoRotationAngle(isFrontCamera: Bool, portraitBaseAngle: CGFloat = 90) -> CGFloat {
        let delta: CGFloat
        switch self {
        case .portrait:           delta = 0
        case .portraitUpsideDown: delta = 180
        case .landscapeLeft:      delta = isFrontCamera ? 90 : 270
        case .landscapeRight:     delta = isFrontCamera ? 270 : 90
        }
        let angle = (portraitBaseAngle + delta).truncatingRemainder(dividingBy: 360)
        return angle < 0 ? angle + 360 : angle
    }

    /// Maps a portrait-locked `videoOutput` CIImage into gravity-upright orientation.
    var videoBufferToUprightOrientation: CGImagePropertyOrientation {
        switch self {
        case .portrait: return .up
        case .landscapeLeft: return .left
        case .landscapeRight: return .right
        case .portraitUpsideDown: return .down
        }
    }

    /// Inverse UIImage.Orientation to display a gravity-upright CGImage right-side-up inside the portrait-locked viewfinder.
    var uprightToPortraitScreenUIImageOrientation: UIImage.Orientation {
        switch self {
        case .portrait: return .up
        case .landscapeLeft: return .right
        case .landscapeRight: return .left
        case .portraitUpsideDown: return .down
        }
    }

    /// Rotation angle (degrees CW in SwiftUI y-down portrait screen coords) keeping HUD overlays aligned with gravity.
    /// Coordinate proof (M6):
    /// - `.landscapeLeft` (phone turned 90° CCW; gravity -X, power button/+X is SKY, volume buttons/-X is GROUND):
    ///   SwiftUI +90° CW maps view-top `(0, -1)` (pitch-UP sky) -> `(+1, 0)` (screen-RIGHT = power button = real SKY).
    /// - `.landscapeRight` (phone turned 90° CW; gravity +X, volume buttons/-X is SKY):
    ///   SwiftUI -90° CCW maps view-top `(0, -1)` (pitch-UP sky) -> `(-1, 0)` (screen-LEFT = volume buttons = real SKY).
    var hudRotationDegrees: Double {
        switch self {
        case .portrait: return 0
        case .landscapeLeft: return 90
        case .landscapeRight: return -90
        case .portraitUpsideDown: return 180
        }
    }
}

enum CaptureMode: String, CaseIterable, Codable, Identifiable {
    case normal = "normal"
    case fast = "fast"
    case hq = "hq"
    case hqRaw = "hq_raw"
    case up = "up"
    case night = "night"
    case longExp = "long_exp"
    case doubleExp = "double_exp"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .normal: return "NORMAL"
        case .fast: return "FAST"
        case .hq: return "HQ"
        case .hqRaw: return "HQ RAW"
        case .up: return "UP"
        case .night: return "NIGHT"
        case .longExp: return "LONG EXP"
        case .doubleExp: return "DOUBLE EXP"
        }
    }

    var splashTitle: String? {
        switch self {
        case .hq, .hqRaw: return "REAL DETAILS"
        case .up: return "ULTRA PIXEL"
        case .longExp: return "LONG EXPOSURE"
        case .night: return "IRO NIGHT"
        default: return nil
        }
    }

    var lunaBadgeSuffix: String {
        switch self {
        case .hqRaw: return " RAW"
        case .up: return " UP"
        case .night: return " Night Art"
        case .longExp: return " Long Exp"
        default: return ""
        }
    }
}

enum LeicaGlobalStyle: Int, CaseIterable, Codable, Identifiable {
    case off = 0
    case authentic = 1
    case vibrant = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .authentic: return "Leica Authentic"
        case .vibrant: return "Leica Vibrant"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "STD"
        case .authentic: return "AUTH"
        case .vibrant: return "VIB"
        }
    }
}

enum CaptureFXStyle: Int, CaseIterable, Codable, Identifiable {
    case filmDevelop = 0
    case curtain = 1

    var id: Int { rawValue }
    var label: String { self == .filmDevelop ? "Film Develop" : "Curtain Shutter" }
}

enum ShutterSoundOption: Int, CaseIterable, Codable, Identifiable {
    case cameraSim = 0
    case oppo = 1
    case leicaMech = 2
    case leicaModern = 3

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .cameraSim: return "Classic Film"
        case .oppo: return "Soft Shutter"
        case .leicaMech: return "Leica Mechanical"
        case .leicaModern: return "Leica Modern"
        }
    }
}

enum LensSwitchFX: Int, CaseIterable, Codable, Identifiable {
    case zoomBlur = 0
    case shutterClose = 1

    var id: Int { rawValue }
    var label: String { self == .zoomBlur ? "Zoom Blur" : "Shutter Curtain" }
}

enum NormalAlgo: Int, CaseIterable, Codable, Identifiable {
    case hardwareIsp = 0
    case rawHdr = 1
    case processZero = 2

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .hardwareIsp: return "Hardware ISP"
        case .rawHdr: return "RAW 1× HDR+"
        case .processZero: return "Process Zero (RAW)"
        }
    }

    var shortTag: String {
        switch self {
        case .hardwareIsp: return "ISP"
        case .rawHdr: return "RAW HDR+"
        case .processZero: return "PROC ZERO"
        }
    }

    var descriptionText: String {
        switch self {
        case .hardwareIsp:
            return "Native Apple Photonic Engine & Deep Fusion with Leica/LUT color science. Fastest shutter and cleanest everyday output."
        case .rawHdr:
            return "16-bit linear CIRAWFilter development with highlight recovery, shadow latitude, and natural micro-detail."
        case .processZero:
            return "Minimal Bayer RAW development (0 NR, 0 sharpening, 0 local tone mapping) for pure, organic optical sensor rendering. Saves a JPEG; the DNG is added only when Save RAW (DNG) is on."
        }
    }
}

/// Complete leica.apk Ambilight / Long Exposure sub-modes (AmbilightEngine modes 0..5 + ambilight_parameter.xml)
enum LongExposureMode: Int, CaseIterable, Codable, Identifiable {
    case neonTrails = 0    // Engine 0: Traffic / Neon Trails (EV -1.5, 1/20s, peak-hold + mean)
    case silkyWater = 1    // Engine 1: Silky Water / Oil Painting (AE target 40, linear temporal mean + blur)
    case lightPainting = 2 // Engine 2: Light Painting / Light Track (ISO 50, 1/3s, zero-decay peak-hold)
    case starTrails = 3    // Engine 3: Star Trails (ISO 800, sky-masked peak-hold, homography aligned)
    case movingCrowd = 4   // Engine 4: Moving Crowd (ISO 800, 64x64 block motion mask + trimmed mean)
    case starrySky = 5     // Engine 5: Starry Sky / Magic Star (ISO 800, aligned low-noise star stack)

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .neonTrails: return "NEON"
        case .silkyWater: return "SILKY"
        case .lightPainting: return "LIGHT"
        case .starTrails: return "STARS"
        case .movingCrowd: return "CROWD"
        case .starrySky: return "SKY"
        }
    }

    var fullTitle: String {
        switch self {
        case .neonTrails: return "Neon Trails"
        case .silkyWater: return "Silky Water"
        case .lightPainting: return "Light Painting"
        case .starTrails: return "Star Trails"
        case .movingCrowd: return "Moving Crowd"
        case .starrySky: return "Starry Sky"
        }
    }

    var shortDetail: String {
        switch self {
        case .neonTrails: return "Traffic"
        case .silkyWater: return "Flow"
        case .lightPainting: return "Bulb"
        case .starTrails: return "30s+"
        case .movingCrowd: return "Motion"
        case .starrySky: return "Astro"
        }
    }

    var iconName: String {
        switch self {
        case .neonTrails: return "car.2.fill"
        case .silkyWater: return "drop.fill"
        case .lightPainting: return "scribble.variable"
        case .starTrails: return "sparkle"
        case .movingCrowd: return "figure.walk.motion"
        case .starrySky: return "moon.stars.fill"
        }
    }

    /// Default capture duration (seconds) aligned with leica.apk AmbilightModule.getDuration() (porting_spec.md §2.2; 0 = manual BULB, max 60s)
    var defaultDurationSec: Int {
        switch self {
        case .neonTrails: return 2
        case .silkyWater: return 2
        case .lightPainting: return 0 // BULB (manual stop up to 60s; 2s timed option available)
        case .starTrails: return 30
        case .movingCrowd: return 2
        case .starrySky: return 2 // Spec §2.2 scene-5 default fallback (2000 ms); longer presets/BULB selectable in HUD
        }
    }

    /// Whether this mode needs full 3x3 homography alignment when handheld (stars/sky)
    var requiresHomography: Bool {
        self == .starTrails || self == .starrySky
    }
}

enum SceneTier: Int, Codable {
    case daylight = 0
    case indoor = 1
    case dim = 2
    case dark = 3

    var label: String {
        switch self {
        case .daylight: return "DAYLIGHT"
        case .indoor: return "INDOOR"
        case .dim: return "DIM"
        case .dark: return "LOW LIGHT"
        }
    }
}

// MARK: - Complete Frame / Watermark Styles (XPan-Mode + leica.apk)

enum FrameStyle: Int, CaseIterable, Codable, Identifiable {
    case none = 0
    // Leica Series (leica.apk + XPan-Mode)
    case leicaClassicWhite = 1
    case leicaFilmDark = 2
    case leicaBlurLight = 3
    case leicaBlurDark = 4
    case leicaLimited = 5
    case leicaExifGrid = 6
    case leicaVerticalSide = 7
    case leicaMasterLens = 8
    case leicaTopCenter = 9
    case leicaGoldEdition = 10
    case leicaLiveMoment = 11
    // XPan & Hasselblad Series (XPan-Mode)
    case hasselbladClassic = 12
    case xpanGalleryMat = 13
    case hasselbladStrip = 14
    case hasselbladInImage = 15
    case hasselbladLogoOnly = 16
    case ambientColorBlur = 17
    // Film & Instant Series (leica.apk)
    case film35mmSprocket = 18
    case filmTexturedPaper = 19
    case filmFrostedGold = 20
    case polaroidWhite = 21
    case polaroidBlack = 22
    case minimalStamp = 23

    var id: Int { rawValue }

    var category: String {
        switch self {
        case .none: return "None"
        case .leicaClassicWhite, .leicaFilmDark, .leicaBlurLight, .leicaBlurDark,
             .leicaLimited, .leicaExifGrid, .leicaVerticalSide, .leicaMasterLens,
             .leicaTopCenter, .leicaGoldEdition, .leicaLiveMoment:
            return "Leica"
        case .hasselbladClassic, .xpanGalleryMat, .hasselbladStrip,
             .hasselbladInImage, .hasselbladLogoOnly, .ambientColorBlur:
            return "XPan / Hasselblad"
        case .film35mmSprocket, .filmTexturedPaper, .filmFrostedGold,
             .polaroidWhite, .polaroidBlack, .minimalStamp:
            return "Film & Instant"
        }
    }

    var displayName: String {
        switch self {
        case .none: return "No Frame"
        case .leicaClassicWhite: return "Leica Classic White"
        case .leicaFilmDark: return "Leica Classic Dark"
        case .leicaBlurLight: return "Leica Translucent Light"
        case .leicaBlurDark: return "Leica Translucent Dark"
        case .leicaLimited: return "Leica Gallery Mat"
        case .leicaExifGrid: return "Leica Editorial Bar"
        case .leicaVerticalSide: return "Leica Side Border"
        case .leicaMasterLens: return "Leica Master Lens"
        case .leicaTopCenter: return "Leica Minimal Top"
        case .leicaGoldEdition: return "Leica Noir Gold"
        case .leicaLiveMoment: return "Leica Viewfinder"
        case .hasselbladClassic: return "Hasselblad Classic"
        case .xpanGalleryMat: return "XPAN Gallery Mat"
        case .hasselbladStrip: return "Hasselblad Strip"
        case .hasselbladInImage: return "In-Image Device"
        case .hasselbladLogoOnly: return "Create to Inspire"
        case .ambientColorBlur: return "Ambient Color Blur"
        case .film35mmSprocket: return "35mm Film Strip"
        case .filmTexturedPaper: return "Archival Paper Mat"
        case .filmFrostedGold: return "Frosted Bronze Mat"
        case .polaroidWhite: return "Instant Print White"
        case .polaroidBlack: return "Instant Print Dark"
        case .minimalStamp: return "Minimal EXIF Stamp"
        }
    }

    var shortTag: String {
        switch self {
        case .none: return "OFF"
        case .leicaClassicWhite: return "LC W"
        case .leicaFilmDark: return "LC D"
        case .leicaBlurLight: return "LB L"
        case .leicaBlurDark: return "LB D"
        case .leicaLimited: return "LTD"
        case .leicaExifGrid: return "GRID"
        case .leicaVerticalSide: return "SIDE"
        case .leicaMasterLens: return "LENS"
        case .leicaTopCenter: return "TOP"
        case .leicaGoldEdition: return "GOLD"
        case .leicaLiveMoment: return "LIVE"
        case .hasselbladClassic: return "HB C"
        case .xpanGalleryMat: return "XPAN"
        case .hasselbladStrip: return "HB S"
        case .hasselbladInImage: return "IN"
        case .hasselbladLogoOnly: return "LOGO"
        case .ambientColorBlur: return "AMB"
        case .film35mmSprocket: return "35MM"
        case .filmTexturedPaper: return "MAT"
        case .filmFrostedGold: return "FRST"
        case .polaroidWhite: return "POL W"
        case .polaroidBlack: return "POL B"
        case .minimalStamp: return "TAG"
        }
    }
}

// MARK: - 2D Palette, Manual Controls & Adjustments

struct PaletteSelection: Equatable, Hashable, Codable {
    var tone: Double = 0.0   // -100 (Dark) .. +100 (Bright)
    var color: Double = 0.0  // -100 (Muted) .. +100 (Vivid)

    var isNeutral: Bool { abs(tone) < 0.5 && abs(color) < 0.5 }
    /// Matches Palette.kt: colorCharacter = 1 + (color/100) * 0.8 (0.2 .. 1.8)
    var colorCharacter: Double { 1.0 + (color / 100.0) * 0.8 }
}

struct ColorAdjust: Equatable, Hashable, Codable {
    var contrast: Double = 0.0    // -100 .. +100
    var temperature: Double = 0.0 // -100 .. +100
    var tint: Double = 0.0        // -100 .. +100
    var saturation: Double = 0.0  // -100 .. +100
    var sharpness: Double = 0.0   // 0 .. 100
    var vignetteBoost: Double = 0.0 // 0 .. 100
    var grainBoost: Double = 0.0    // 0 .. 100
    var halationBoost: Double = 0.0 // 0 .. 100

    var isZero: Bool {
        abs(contrast) < 0.5 && abs(temperature) < 0.5 && abs(tint) < 0.5 &&
        abs(saturation) < 0.5 && sharpness < 0.5 && vignetteBoost < 0.5 &&
        grainBoost < 0.5 && halationBoost < 0.5
    }
}

struct ManualCamParams: Equatable, Codable {
    var ev: Float = 0.0           // -3.0 .. +3.0
    var shutterIndex: Int = 0     // 0 = AUTO, 1..N = shutterSpeeds
    var isoIndex: Int = 0         // 0 = AUTO, 1..N = isoSteps
    var wbPreset: Int = 0         // 0 = AUTO, 1 = Incandescent, 2 = Fluorescent, 3 = Daylight, 4 = Cloudy, 5 = Shade
    var manualFocus: Float = -1.0 // -1 = AF, 0.0 .. 1.0 = lensPosition

    static let shutterSpeeds: [(label: String, seconds: Double)] = [
        ("AUTO", 0),
        ("1/8000", 1.0 / 8000.0), ("1/4000", 1.0 / 4000.0), ("1/2000", 1.0 / 2000.0),
        ("1/1000", 1.0 / 1000.0), ("1/500", 1.0 / 500.0), ("1/250", 1.0 / 250.0),
        ("1/125", 1.0 / 125.0), ("1/60", 1.0 / 60.0), ("1/30", 1.0 / 30.0),
        ("1/15", 1.0 / 15.0), ("1/8", 1.0 / 8.0), ("1/4", 1.0 / 4.0), ("1/2", 0.5)
    ]

    static let isoSteps: [(label: String, value: Float)] = [
        ("AUTO", 0), ("50", 50), ("100", 100), ("200", 200),
        ("400", 400), ("800", 800), ("1600", 1600), ("3200", 3200), ("6400", 6400)
    ]

    static let wbPresets: [(label: String, kelvin: Float, tint: Float)] = [
        ("AUTO", 0, 0),
        ("Tungsten", 3200, 0),
        ("Fluorescent", 4200, 12),
        ("Daylight", 5500, 0),
        ("Cloudy", 6500, 5),
        ("Shade", 7500, 8)
    ]

    var isAutoExposure: Bool { shutterIndex == 0 && isoIndex == 0 }
}

// MARK: - XPan Filter Procedural Specification

struct XPanFilterMath: Hashable, Codable {
    var c: Float?    // contrast (default 1.0)
    var l: Float?    // black lift (default 0.0)
    var s: Float?    // saturation (default 1.0)
    var r: Float?    // red gain (default 1.0)
    var g: Float?    // green gain (default 1.0)
    var b: Float?    // blue gain (default 1.0)
    var m: Bool?     // monochrome
    var t: Float?    // temp (-1..1)
    var i: Float?    // tint (-1..1)
    var sh: Float?   // sharpen (0..1)
    var sr: Float?   // shadow R (-40..40)
    var sg: Float?   // shadow G
    var sb: Float?   // shadow B
    var hr: Float?   // highlight R (-40..40)
    var hg: Float?   // highlight G
    var hb: Float?   // highlight B
    var hk: Bool?    // highlight S-curve slope protection above 0.72 (v8)
}

struct FilterEntry: Identifiable, Hashable, Codable {
    let cat: String
    let name: String
    let key: String
    let lut: String?
    let preset: String?
    let aiMode: Int?
    let vignette: Float?
    let grain: Float?
    let softGlow: Float?
    let halo: Float?
    let haloR: Float?
    let haloG: Float?
    let haloB: Float?
    let xpan: XPanFilterMath?
    var customURL: URL?
    var savedPreset: SavedPreset?

    var id: String { key }
    var isLunaAi: Bool { (aiMode ?? 0) != 0 }
    var defaultVignette: Double { Double(vignette ?? 0) }
    var defaultGrain: Double { Double(grain ?? 0) }
    var defaultSoftGlow: Double { Double(softGlow ?? 0) }
    var defaultHalo: Double { Double(halo ?? 0) }
    var haloColor: (Float, Float, Float) { (haloR ?? 1.0, haloG ?? 0.30, haloB ?? 0.12) }

    enum CodingKeys: String, CodingKey {
        case cat, name, key, lut, preset, aiMode, vignette, grain, softGlow, halo, haloR, haloG, haloB, xpan
    }
}

struct SavedPreset: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var baseFilterKey: String
    var filterStrength: Double
    var leicaStyle: Int
    var palette: PaletteSelection
    var adjust: ColorAdjust
}

// MARK: - EXIF Metadata

struct ExifMetadata {
    var rawProperties: [CFString: Any] = [:]
    var hdrGainmapAuxiliary: [AnyHashable: Any]? = nil
    var metricDepth: ApertureDepthMap? = nil // LiDAR, gravity-upright
    var depthZoom: Double = 1 // digital zoom at the shutter press; `metricDepth` is not cropped by it
    var focusMirrored = false // photo and viewfinder disagree about mirroring, so the tapped point must flip
    var make: String?
    var model: String?
    var lensModel: String?
    var focal35: Int?
    var fNumber: Double?
    var exposureTime: Double?
    var iso: Int?
    var dateTime: String?
    var locationTag: String?

    var deviceLabel: String {
        let mk = make?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let md = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !md.isEmpty && !mk.isEmpty && md.lowercased().hasPrefix(mk.lowercased()) { return md }
        if !md.isEmpty && !mk.isEmpty { return "\(mk) \(md)" }
        if !md.isEmpty { return md }
        return Self.readableHardwareModel()
    }

    var focalString: String {
        if let fl = focal35, fl > 0 { return "\(fl)mm" }
        return "24mm"
    }

    var apertureString: String {
        if let ap = fNumber, ap > 0 { return String(format: "f/%.1f", ap) }
        return "f/1.8"
    }

    var shutterString: String {
        if let exp = exposureTime, exp > 0 {
            return exp < 0.5 ? "1/\(max(1, Int((1.0 / exp).rounded())))s" : String(format: "%.1fs", exp)
        }
        return "1/125s"
    }

    var isoString: String {
        if let i = iso, i > 0 { return "ISO\(i)" }
        return "ISO100"
    }

    var specLine: String {
        "\(focalString)   \(apertureString)   \(shutterString)   \(isoString)"
    }

    var dateLabel: String {
        if let dt = dateTime, dt.count >= 16 {
            let dPart = dt.prefix(10).replacingOccurrences(of: ":", with: ".")
            let tStart = dt.index(dt.startIndex, offsetBy: 11)
            let tEnd = dt.index(dt.startIndex, offsetBy: 16)
            return "\(dPart)  \(dt[tStart..<tEnd])"
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy.MM.dd  HH:mm"
        return fmt.string(from: Date())
    }

    static func readableHardwareModel() -> String {
        var sys = utsname()
        uname(&sys)
        let id = withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        if id.hasPrefix("iPhone17,1") { return "iPhone 16 Pro" }
        if id.hasPrefix("iPhone17,2") { return "iPhone 16 Pro Max" }
        if id.hasPrefix("iPhone17,3") { return "iPhone 16" }
        if id.hasPrefix("iPhone17,4") { return "iPhone 16 Plus" }
        if id.hasPrefix("iPhone16,1") { return "iPhone 15 Pro" }
        if id.hasPrefix("iPhone16,2") { return "iPhone 15 Pro Max" }
        if id.hasPrefix("iPhone15,2") { return "iPhone 14 Pro" }
        if id.hasPrefix("iPhone15,3") { return "iPhone 14 Pro Max" }
        return UIDevice.current.model
    }
}

// MARK: - App Render Parameters

struct RenderParams: Equatable {
    var filterKey: String = "original"
    var filterStrength: Double = 1.0
    var leicaStyle: LeicaGlobalStyle = .off
    var authenticLighting: Bool = false
    var sceneTier: SceneTier = .daylight
    var isNightStack: Bool = false
    var exposureSec: Double = 1.0 / 120.0
    var zoomRatio: Float = 1.0
    var lensAperture: Double = 1.8 // f-number of the real lens, not of the simulated aperture
    var palette: PaletteSelection = PaletteSelection()
    var adjust: ColorAdjust = ColorAdjust()
    var exposureEV: Double = 0 // Lab exposure, applied to the ungraded picture
    var aperture: ApertureParams = ApertureParams()
    var body: CaptureBody = .photo43
    var frameStyle: FrameStyle = .none
    var autoFrame: Bool = false
    var showLunaBadge: Bool = false
    var lunaBadgeText: String = "IRO."
    var customDeviceName: String = ""
    var customSubtitle: String = ""
    var masterLensName: String = "SUMMILUX-M 1:1.4/35 ASPH."
}

// MARK: - Persisted App Preferences (ObservableObject)

final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    static let defaultTop5Favorites: [String] = [
        "leica_m9_neural",
        "leica_authentic",
        "leica_m3_monopan",
        "cl_kodak_5207",
        "cl_fuji_nc"
    ]

    @Published var hasCompletedIntro: Bool { didSet { UserDefaults.standard.set(hasCompletedIntro, forKey: "intro_done") } }
    @Published var body: CaptureBody {
        didSet {
            UserDefaults.standard.set(body.rawValue, forKey: "cam_body")
            if !body.isXPan && lastPhotoBody != body {
                lastPhotoBody = body
            }
        }
    }
    @Published var lastPhotoBody: CaptureBody { didSet { UserDefaults.standard.set(lastPhotoBody.rawValue, forKey: "last_photo_body") } }
    @Published var filterKey: String { didSet { UserDefaults.standard.set(filterKey, forKey: "filter_key") } }
    @Published var filterStrength: Double { didSet { UserDefaults.standard.set(filterStrength, forKey: "filter_str") } }
    @Published var leicaStyle: LeicaGlobalStyle { didSet { UserDefaults.standard.set(leicaStyle.rawValue, forKey: "leica_style") } }
    @Published var authenticLighting: Bool { didSet { UserDefaults.standard.set(authenticLighting, forKey: "authentic_lighting") } }
    @Published var pinnedFavorites: [String] { didSet { UserDefaults.standard.set(pinnedFavorites, forKey: "pinned_top5_v15") } }
    @Published var frameStyle: FrameStyle { didSet { UserDefaults.standard.set(frameStyle.rawValue, forKey: "frame_style") } }
    @Published var autoFrame: Bool { didSet { UserDefaults.standard.set(autoFrame, forKey: "auto_frame") } }
    @Published var showLunaLogo: Bool { didSet { UserDefaults.standard.set(showLunaLogo, forKey: "show_luna_logo") } }
    @Published var captureFX: CaptureFXStyle { didSet { UserDefaults.standard.set(captureFX.rawValue, forKey: "capture_fx_v3") } }
    @Published var shutterSound: ShutterSoundOption { didSet { UserDefaults.standard.set(shutterSound.rawValue, forKey: "shutter_snd") } }
    @Published var lensSwitchFX: LensSwitchFX { didSet { UserDefaults.standard.set(lensSwitchFX.rawValue, forKey: "lens_fx") } }
    @Published var normalAlgo: NormalAlgo { didSet { UserDefaults.standard.set(normalAlgo.rawValue, forKey: "normal_algo_v2") } }
    @Published var nightSeconds: Int { didSet { UserDefaults.standard.set(nightSeconds, forKey: "night_secs") } }
    @Published var nightAiDenoise: Bool { didSet { UserDefaults.standard.set(nightAiDenoise, forKey: "night_ai_denoise") } }
    @Published var nightAiDenoiseAmount: Double { didSet { UserDefaults.standard.set(nightAiDenoiseAmount, forKey: "night_ai_denoise_amt") } }
    @Published var longExpMode: LongExposureMode { didSet { UserDefaults.standard.set(longExpMode.rawValue, forKey: "long_exp_mode_v2") } }
    @Published var longExpSeconds: Int { didSet { UserDefaults.standard.set(longExpSeconds, forKey: "long_exp_secs") } }
    @Published var showGrid: Bool { didSet { UserDefaults.standard.set(showGrid, forKey: "show_grid") } }
    @Published var showLevel: Bool { didSet { UserDefaults.standard.set(showLevel, forKey: "show_level") } }
    @Published var saveRawDng: Bool { didSet { UserDefaults.standard.set(saveRawDng, forKey: "save_raw") } }
    @Published var keepOriginal: Bool { didSet { UserDefaults.standard.set(keepOriginal, forKey: "keep_orig") } }
    @Published var soundEnabled: Bool { didSet { UserDefaults.standard.set(soundEnabled, forKey: "snd_on") } }
    @Published var focusSoundEnabled: Bool { didSet { UserDefaults.standard.set(focusSoundEnabled, forKey: "focus_snd_on") } }
    @Published var respectSilentSwitch: Bool { didSet { UserDefaults.standard.set(respectSilentSwitch, forKey: "respect_silent") } }
    @Published var volumeShutter: Bool { didSet { UserDefaults.standard.set(volumeShutter, forKey: "vol_shutter") } }
    @Published var customDeviceName: String { didSet { UserDefaults.standard.set(customDeviceName, forKey: "custom_dev") } }
    @Published var customSubtitle: String { didSet { UserDefaults.standard.set(customSubtitle, forKey: "custom_sub") } }
    @Published var masterLensLabel: String { didSet { UserDefaults.standard.set(masterLensLabel, forKey: "master_lens") } }

    // Auri Library. Captures finish off the main actor and read these keys straight from UserDefaults
    static let libraryEnabledKey = "auri_library_on", libraryKeepDngKey = "auri_library_dng", libraryCapKey = "auri_library_cap_gb"
    static let libraryDefaultCapGB = 3.0
    static let libraryCapSteps: [Double] = [1, 3, 5, 10, 0] // 0 = unlimited
    @Published var saveToAuriLibrary: Bool { didSet { UserDefaults.standard.set(saveToAuriLibrary, forKey: Self.libraryEnabledKey) } }
    @Published var keepRawDngInAuriLibrary: Bool { didSet { UserDefaults.standard.set(keepRawDngInAuriLibrary, forKey: Self.libraryKeepDngKey) } }
    @Published var auriLibraryCapGB: Double { didSet { UserDefaults.standard.set(auriLibraryCapGB, forKey: Self.libraryCapKey) } }

    static let nightDurationSteps = [3, 5, 8, 10]
    static let longExpDurationSteps = [0, 2, 4, 8, 15, 30] // 0 = BULB (manual stop)

    private init() {
        let d = UserDefaults.standard
        self.hasCompletedIntro = d.bool(forKey: "intro_done")
        let initialBody = CaptureBody(rawValue: d.string(forKey: "cam_body") ?? "x2d") ?? .photo43
        self.body = initialBody
        let savedLastPhoto = CaptureBody(rawValue: d.string(forKey: "last_photo_body") ?? "x2d") ?? .photo43
        self.lastPhotoBody = savedLastPhoto.isXPan ? (initialBody.isXPan ? .photo43 : initialBody) : savedLastPhoto
        self.filterKey = d.string(forKey: "filter_key") ?? "original"
        self.filterStrength = d.object(forKey: "filter_str") as? Double ?? 1.0
        self.leicaStyle = LeicaGlobalStyle(rawValue: d.integer(forKey: "leica_style")) ?? .off
        self.authenticLighting = d.object(forKey: "authentic_lighting") as? Bool ?? false
        if let savedFavs = d.stringArray(forKey: "pinned_top5_v15"), !savedFavs.isEmpty {
            self.pinnedFavorites = Array(savedFavs.prefix(5))
        } else {
            self.pinnedFavorites = Self.defaultTop5Favorites
        }
        self.frameStyle = FrameStyle(rawValue: d.integer(forKey: "frame_style")) ?? .leicaClassicWhite
        self.autoFrame = d.bool(forKey: "auto_frame")
        self.showLunaLogo = d.object(forKey: "show_luna_logo_v2") as? Bool ?? false
        if let rawFX = d.object(forKey: "capture_fx_v3") as? Int, let parsedFX = CaptureFXStyle(rawValue: rawFX) {
            self.captureFX = parsedFX
        } else {
            self.captureFX = .curtain
        }
        self.shutterSound = ShutterSoundOption(rawValue: d.integer(forKey: "shutter_snd")) ?? .leicaMech
        self.lensSwitchFX = LensSwitchFX(rawValue: d.integer(forKey: "lens_fx")) ?? .zoomBlur
        self.normalAlgo = NormalAlgo(rawValue: d.integer(forKey: "normal_algo_v2")) ?? .hardwareIsp
        self.nightSeconds = d.object(forKey: "night_secs") as? Int ?? 5
        self.nightAiDenoise = d.object(forKey: "night_ai_denoise") as? Bool ?? true
        self.nightAiDenoiseAmount = d.object(forKey: "night_ai_denoise_amt") as? Double ?? 0.85
        self.longExpMode = LongExposureMode(rawValue: d.integer(forKey: "long_exp_mode_v2")) ?? .neonTrails
        self.longExpSeconds = d.object(forKey: "long_exp_secs") as? Int ?? 0
        self.showGrid = d.object(forKey: "show_grid") as? Bool ?? true
        self.showLevel = d.object(forKey: "show_level") as? Bool ?? true
        self.saveRawDng = d.bool(forKey: "save_raw")
        self.keepOriginal = d.bool(forKey: "keep_orig")
        self.soundEnabled = d.object(forKey: "snd_on") as? Bool ?? true
        self.focusSoundEnabled = d.object(forKey: "focus_snd_on") as? Bool ?? true
        self.respectSilentSwitch = d.object(forKey: "respect_silent") as? Bool ?? true
        self.volumeShutter = d.object(forKey: "vol_shutter") as? Bool ?? true
        self.customDeviceName = d.string(forKey: "custom_dev") ?? ""
        self.customSubtitle = d.string(forKey: "custom_sub") ?? ""
        self.masterLensLabel = d.string(forKey: "master_lens") ?? "SUMMILUX-M 1:1.4/35 ASPH."
        self.saveToAuriLibrary = d.object(forKey: Self.libraryEnabledKey) as? Bool ?? true
        self.keepRawDngInAuriLibrary = d.bool(forKey: Self.libraryKeepDngKey)
        self.auriLibraryCapGB = d.object(forKey: Self.libraryCapKey) as? Double ?? Self.libraryDefaultCapGB
    }

    func cycleNightDuration() {
        if let idx = Self.nightDurationSteps.firstIndex(of: nightSeconds) {
            nightSeconds = Self.nightDurationSteps[(idx + 1) % Self.nightDurationSteps.count]
        } else {
            nightSeconds = 5
        }
    }

    func cycleLongExpDuration() {
        if let idx = Self.longExpDurationSteps.firstIndex(of: longExpSeconds) {
            longExpSeconds = Self.longExpDurationSteps[(idx + 1) % Self.longExpDurationSteps.count]
        } else {
            longExpSeconds = 0
        }
    }

    func cycleLongExpMode() {
        let next = (longExpMode.rawValue + 1) % LongExposureMode.allCases.count
        longExpMode = LongExposureMode(rawValue: next) ?? .neonTrails
    }

    func isPinnedFavorite(_ key: String) -> Bool {
        pinnedFavorites.contains(key)
    }

    /// Toggles a look in the always-accessible Top 5 strip (LRU eviction keeps at most 5 favorites).
    func togglePinFavorite(_ key: String) {
        guard key != "original" else { return }
        if let idx = pinnedFavorites.firstIndex(of: key) {
            pinnedFavorites.remove(at: idx)
        } else {
            var updated = pinnedFavorites
            if updated.count >= 5 {
                updated.removeLast()
            }
            updated.insert(key, at: 0)
            pinnedFavorites = updated
        }
    }
}

// MARK: - Media Asset Loader

enum BundledMedia {
    static func image(_ name: String) -> UIImage? {
        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension.isEmpty ? "png" : ns.pathExtension
        if let url = Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "media"),
           let data = try? Data(contentsOf: url) {
            return UIImage(data: data)
        }
        return nil
    }
}

// MARK: - Brand Theme Colors

enum XPanTheme {
    static let orange = Color(red: 0.957, green: 0.482, blue: 0.125) // #F47B20
    static let amber = Color(red: 1.0, green: 0.753, blue: 0.251)    // #FFC040
    static let leicaRed = Color(red: 0.886, green: 0.106, blue: 0.137) // #E21B23
    static let introRed = Color(red: 0.910, green: 0.157, blue: 0.157) // #E82828
    static let surface = Color(red: 0.086, green: 0.086, blue: 0.102)
    static let card = Color(red: 0.133, green: 0.133, blue: 0.157)
    static let gold = Color(red: 0.902, green: 0.647, blue: 0.310)   // #E6A54F
}
