import Foundation

// MARK: - Aperture Simulation: pure model (styles, f-stop optics, mask baking, focus picking)
//
// Foundation-only on purpose: scripts/aperture/run_tests.sh compiles this file on Linux/macOS without the iOS SDK.

enum ApertureStyleGroup: String, CaseIterable, Identifiable, Sendable {
    case lenses = "Lenses"
    case creative = "Creative"
    case vintage = "Vintage"
    var id: String { rawValue }
}

enum ApertureStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case round, hex6, hept7, oct8, nona9, penta5
    case star8, cross4, snow6, heart, sparkle
    case ninja, soapBubble, swirly, anamorphic

    var id: String { rawValue }

    var group: ApertureStyleGroup {
        switch self {
        case .round, .hex6, .hept7, .oct8, .nona9, .penta5: return .lenses
        case .star8, .cross4, .snow6, .heart, .sparkle: return .creative
        case .ninja, .soapBubble, .swirly, .anamorphic: return .vintage
        }
    }

    var title: String {
        switch self {
        case .round: return "Round"
        case .hex6: return "6-Blade"
        case .hept7: return "7-Blade"
        case .oct8: return "8-Blade"
        case .nona9: return "9-Blade"
        case .penta5: return "5-Blade"
        case .star8: return "8-Pt Star"
        case .cross4: return "Cross"
        case .snow6: return "Snowflake"
        case .heart: return "Heart"
        case .sparkle: return "Sparkle"
        case .ninja: return "Ninja Star"
        case .soapBubble: return "Soap Bubble"
        case .swirly: return "Swirly"
        case .anamorphic: return "Anamorphic"
        }
    }

    var spec: ApertureSpec {
        switch self {
        case .round:      return ApertureSpec(shape: .blades(11), roundness: 0.92, rays: 22, rayGain: 0.25)
        case .hex6:       return ApertureSpec(shape: .blades(6), roundness: 0.15, rays: 6, rayGain: 1.0)
        case .hept7:      return ApertureSpec(shape: .blades(7), roundness: 0.35, rays: 14, rayGain: 0.8)
        case .oct8:       return ApertureSpec(shape: .blades(8), roundness: 0.20, rays: 8, rayGain: 1.0)
        case .nona9:      return ApertureSpec(shape: .blades(9), roundness: 0.55, rays: 18, rayGain: 0.6)
        case .penta5:     return ApertureSpec(shape: .blades(5), roundness: 0.0, rays: 10, rayGain: 0.8)
        case .star8:      return ApertureSpec(shape: .star(points: 8, inner: 0.56), rays: 8, rayGain: 1.1)
        case .cross4:     return ApertureSpec(shape: .star(points: 4, inner: 0.30), rays: 4, rayGain: 1.4)
        case .snow6:      return ApertureSpec(shape: .star(points: 6, inner: 0.46), rays: 6, rayGain: 1.1)
        case .heart:      return ApertureSpec(shape: .heart, rays: 4, rayGain: 0.4)
        case .sparkle:    return ApertureSpec(shape: .astroid, rays: 4, rayGain: 1.2)
        case .ninja:      return ApertureSpec(shape: .blades(6), roundness: 0.0, pinch: 0.22, rays: 6, rayGain: 1.0)
        case .soapBubble: return ApertureSpec(shape: .blades(15), roundness: 1.0, soap: 0.85, rays: 0, rayGain: 0)
        case .swirly:     return ApertureSpec(shape: .blades(13), roundness: 1.0, catEye: 0.95, rays: 0, rayGain: 0)
        case .anamorphic: return ApertureSpec(shape: .blades(11), roundness: 1.0, squeeze: 1.75, rays: 2, rayGain: 1.8)
        }
    }
}

struct ApertureSpec: Sendable {
    enum Shape: Sendable, Equatable {
        case blades(Int)
        case star(points: Int, inner: Double)
        case heart
        case astroid
    }
    var shape: Shape
    /// 0 = straight blades, 1 = perfect circle (stopped-down value; wide open always tends to 1).
    var roundness: Double = 0
    /// Concave blade edges (Contax "ninja star").
    var pinch: Double = 0
    /// Over-corrected spherical aberration: hollow centre, bright rim.
    var soap: Double = 0
    /// Intrinsic barrel clipping on top of the user's amount.
    var catEye: Double = 0
    /// Horizontal squeeze of the aperture (>1 = tall ovals).
    var squeeze: Double = 1
    /// Number of visible sunstar rays (even blades N -> N, odd blades N -> 2N).
    var rays: Int
    var rayGain: Double

    var isBladed: Bool { if case .blades = shape { return true }; return false }
}

/// Everything the renderer needs to know, carried inside `RenderParams`.
struct ApertureParams: Equatable, Codable, Sendable {
    var enabled: Bool = false
    var fStop: Double = 2.0
    var style: ApertureStyle = .round
    /// false = physically coupled (round wide open, rays only stopped down); true = shape & rays at every stop.
    var creative: Bool = false
    /// 0...1 user amounts.
    var starburst: Double = 0.5
    var catEye: Double = 0.4
    var rotationDeg: Double = 0

    /// Tap-to-focus point, normalized in the portrait viewfinder (origin top-left). nil = automatic.
    var focusX: Double? = nil
    var focusY: Double? = nil
    /// `DeviceCaptureOrientation.rawValue` at the time of the frame / shutter press.
    var orientation: Int = 0

    static let stops: [Double] = [1.2, 1.4, 1.8, 2.0, 2.8, 4.0, 5.6, 8.0, 11.0, 16.0]

    var fLabel: String {
        fStop >= 10 ? String(format: "ƒ%.0f", fStop) : String(format: "ƒ%.1f", fStop)
    }

    /// Focus point re-expressed in the gravity-upright photo (origin top-left).
    var uprightFocus: (x: Double, y: Double)? {
        guard let x = focusX, let y = focusY else { return nil }
        switch orientation {
        case 1: return (y, 1 - x)       // landscapeLeft: screen-right is the sky
        case 2: return (1 - y, x)       // landscapeRight: screen-left is the sky
        case 3: return (1 - x, 1 - y)
        default: return (x, y)
        }
    }

    /// Clockwise degrees that turn an upright shape into the portrait-locked viewfinder.
    var viewfinderRotationDeg: Double {
        switch orientation {
        case 1: return 90
        case 2: return -90
        case 3: return 180
        default: return 0
        }
    }
}

/// Values derived from the virtual aperture ring.
struct ApertureOptics: Equatable, Sendable {
    /// Largest blur radius as a fraction of the photo's long edge.
    var blurFraction: Double
    var roundness: Double
    var catEye: Double
    var rayStrength: Double

    private static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = max(0, min(1, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    static func resolve(_ p: ApertureParams) -> ApertureOptics {
        let spec = p.style.spec
        let n = max(1.2, min(16, p.fStop))
        let l = log2(n)
        // Circle of confusion is proportional to 1/N; f/16 is the "everything sharp" end of the ring.
        let blur = 0.027 * max(0, 1.4 / n - 1.4 / 16)
        // Blades hide behind the barrel wide open and emerge by ~f/4.
        let closed = p.creative ? 1 : smooth(log2(1.4), log2(4.0), l)
        let round = spec.roundness + (1 - spec.roundness) * (1 - closed)
        let vign = 1 - smooth(log2(1.4), log2(8.0), l)
        let cat = min(1.2, p.catEye * vign + spec.catEye * (0.35 + 0.65 * vign))
        let physicalRays = smooth(log2(2.4), log2(16.0), l)
        let rays = (p.creative ? max(0.55, physicalRays) : physicalRays) * p.starburst * spec.rayGain
        return ApertureOptics(blurFraction: blur, roundness: round, catEye: cat, rayStrength: rays)
    }
}

// MARK: - Aperture mask

enum ApertureMask {
    static let size = 128

    /// Transmission at `(x, y)` in aperture space: unit disc, y down, 0...1.
    static func transmission(_ x0: Double, _ y0: Double, spec: ApertureSpec, roundness: Double, rotation: Double) -> Double {
        let c = cos(-rotation), s = sin(-rotation)
        let x = (c * x0 - s * y0) * spec.squeeze
        let y = s * x0 + c * y0
        let r = (x * x + y * y).squareRoot()
        guard r <= 1 else { return 0 }

        switch spec.shape {
        case .blades(let n):
            // theta measured from "up" so a polygon flat/vertex sits symmetrically in the frame
            let sector = 2 * Double.pi / Double(n)
            let edge = bladeEdge(theta: atan2(x, -y), sector: sector, roundness: roundness, pinch: spec.pinch)
            guard r <= edge else { return 0 }
            guard spec.soap > 0 else { return 1 }
            let q = r / edge
            let rim = max(0, min(1, (q - 0.62) / 0.26))
            let profile = 0.16 + 0.84 * rim * rim * (3 - 2 * rim)
            return 1 + (profile - 1) * spec.soap
        case .star(let points, let inner):
            return r <= starEdge(theta: atan2(x, -y), points: points, inner: inner) ? 1 : 0
        case .heart:
            return insideHeart(x, y) ? 1 : 0
        case .astroid:
            return pow(abs(x), 0.62) + pow(abs(y), 0.62) <= 1 ? 1 : 0
        }
    }

    private static func foldedAngle(_ theta: Double, _ sector: Double) -> Double {
        theta - sector * (theta / sector).rounded()
    }

    private static func bladeEdge(theta: Double, sector: Double, roundness: Double, pinch: Double) -> Double {
        // Vertex at theta = 0, flat edge centred half a sector away
        let fromEdge = sector / 2 - abs(foldedAngle(theta, sector))
        let poly = cos(sector / 2) / max(0.001, cos(fromEdge))
        let straight = poly * (1 - pinch * (1 - fromEdge / (sector / 2)))
        return straight + (1 - straight) * max(0, min(1, roundness))
    }

    private static func starEdge(theta: Double, points: Int, inner: Double) -> Double {
        // Straight line between a tip (angle 0, radius 1) and a valley (angle h, radius inner)
        let h = Double.pi / Double(points)
        let a = abs(foldedAngle(theta, 2 * h))
        return inner * sin(h) / (inner * sin(h - a) + sin(a))
    }

    private static func insideHeart(_ x: Double, _ y: Double) -> Bool {
        // (X² + Y² − 1)³ − X²Y³ < 0, scaled so the outline touches the unit disc
        let X = x * 1.40, Y = -y * 1.26 + 0.14
        let k = X * X + Y * Y - 1
        return k * k * k - X * X * Y * Y * Y < 0
    }

    /// Antialiased `size × size` mask, row 0 = top.
    static func bake(spec: ApertureSpec, roundness: Double, rotation: Double, size: Int = ApertureMask.size) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: size * size)
        let ss = 3
        let step = 2.0 / Double(size)
        for j in 0..<size {
            for i in 0..<size {
                var acc = 0.0
                for b in 0..<ss {
                    for a in 0..<ss {
                        let x = -1 + (Double(i) + (Double(a) + 0.5) / Double(ss)) * step
                        let y = -1 + (Double(j) + (Double(b) + 0.5) / Double(ss)) * step
                        acc += transmission(x, y, spec: spec, roundness: roundness, rotation: rotation)
                    }
                }
                out[j * size + i] = UInt8((acc / Double(ss * ss) * 255).rounded())
            }
        }
        return out
    }

    /// Mean transmission over the enclosing unit disc.
    static func meanOverDisc(_ mask: [UInt8]) -> Double {
        let side = Double(mask.count).squareRoot()
        let total = mask.reduce(0.0) { $0 + Double($1) } / 255
        return max(0.02, total / (side * side * Double.pi / 4))
    }

    /// Unit directions (y down) of every sunstar ray. Rays leave perpendicular to the blade edges;
    /// each edge diffracts both ways, so even counts overlap into N rays and odd counts make 2N.
    static func rayDirections(spec: ApertureSpec, rotation: Double) -> [(x: Double, y: Double)] {
        guard spec.rays > 0 else { return [] }
        let step = 2 * Double.pi / Double(spec.rays)
        var phase = 0.0
        if case .blades(let n) = spec.shape, spec.rays != 2 { phase = Double.pi / Double(n) }
        if spec.rays == 2 { phase = Double.pi / 2 } // anamorphic: horizontal flare
        return (0..<spec.rays).map { k in
            let t = phase + Double(k) * step + rotation
            return (sin(t), -cos(t))
        }
    }
}

// MARK: - Disparity map (source-agnostic: neural today, LiDAR / AVDepthData can fill the same struct)

struct ApertureDepthMap: Sendable {
    let width: Int
    let height: Int
    /// Relative inverse depth, larger = nearer, row 0 = top.
    var values: [Float]

    /// Robust far/near bounds (2nd and 98th percentile).
    func robustRange() -> (far: Float, near: Float) {
        var sample: [Float] = []
        sample.reserveCapacity(values.count / 7 + 1)
        var i = 0
        while i < values.count { if values[i].isFinite { sample.append(values[i]) }; i += 7 }
        guard sample.count > 8 else { return (0, 1) }
        sample.sort()
        return (sample[Int(Float(sample.count - 1) * 0.02)], sample[Int(Float(sample.count - 1) * 0.98)])
    }

    /// 0 = far, 1 = near. Scenes with almost no relief (a flat wall) keep a small range, so they stay sharp
    /// instead of having model noise stretched into fake depth.
    func normalized() -> ApertureDepthMap {
        let r = robustRange()
        let span = max(r.near - r.far, 0.22 * max(r.near, 0.001))
        var out = self
        for i in out.values.indices {
            let v = (values[i] - r.far) / span
            out.values[i] = v.isFinite ? max(0, min(1, v)) : 0
        }
        return out
    }

    /// Value at quantile `q` inside a normalized rect.
    func quantile(_ q: Double, x: Double, y: Double, w: Double, h: Double) -> Float {
        let x0 = max(0, min(width - 1, Int(x * Double(width))))
        let y0 = max(0, min(height - 1, Int(y * Double(height))))
        let x1 = max(x0, min(width - 1, Int((x + w) * Double(width))))
        let y1 = max(y0, min(height - 1, Int((y + h) * Double(height))))
        var s: [Float] = []
        for j in stride(from: y0, through: y1, by: max(1, (y1 - y0) / 48)) {
            for i in stride(from: x0, through: x1, by: max(1, (x1 - x0) / 48)) { s.append(values[j * width + i]) }
        }
        s.sort()
        return s[Int(Double(s.count - 1) * max(0, min(1, q)))]
    }

    /// Disparity of the focal plane: tapped point, else largest face, else the nearer part of the centre.
    func focusDisparity(tap: (x: Double, y: Double)?, face: CGRect?) -> Float {
        if let t = tap { return quantile(0.5, x: t.x - 0.02, y: t.y - 0.02, w: 0.04, h: 0.04) }
        if let f = face {
            return quantile(0.5, x: f.minX + f.width * 0.25, y: f.minY + f.height * 0.25, w: f.width * 0.5, h: f.height * 0.5)
        }
        return quantile(0.70, x: 0.32, y: 0.34, w: 0.36, h: 0.36)
    }

    /// Clockwise quarter turns from the upright photo back to the portrait-locked viewfinder.
    func rotatedToViewfinder(orientation: Int) -> ApertureDepthMap {
        guard orientation != 0 else { return self }
        let swap = orientation != 3
        let W = swap ? height : width, H = swap ? width : height
        var out = [Float](repeating: 0, count: values.count)
        for y in 0..<H {
            for x in 0..<W {
                let u: Int, v: Int
                switch orientation {
                case 1: u = y; v = height - 1 - x
                case 2: u = width - 1 - y; v = x
                default: u = width - 1 - x; v = height - 1 - y
                }
                out[y * W + x] = values[v * width + u]
            }
        }
        return ApertureDepthMap(width: W, height: H, values: out)
    }
}
