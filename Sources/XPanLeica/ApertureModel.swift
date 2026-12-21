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
    /// LiDAR disparity (1/m) of this very photo, gravity-upright. Never persisted.
    var metricDepth: ApertureDepthMap? = nil
    /// Digital zoom of the frame `metricDepth` (or the live LiDAR stream) belongs to: depth is not cropped by zoom. Never persisted.
    var depthZoom: Double = 1

    private enum CodingKeys: String, CodingKey {
        case enabled, fStop, style, creative, starburst, catEye, rotationDeg, focusX, focusY, orientation
    }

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

    /// Same subject when the preview was mirrored but the photo is not (or the other way round).
    func mirroredFocus() -> ApertureParams {
        var p = self
        p.focusX = focusX.map { 1 - $0 }
        return p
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

    /// Size of the blur layer: half the photo, capped at 2048 px. The cap keeps foreground blur inside the reach of
    /// `ap_dilate` and a 48 MP photo inside the memory limit; sharp areas always come from the full-size original.
    static func bokehBuffer(width: Int, height: Int) -> (width: Int, height: Int) {
        let scale = min(0.5, 2048 / Double(max(width, height, 1)))
        return (max(32, Int((Double(width) * scale).rounded())), max(32, Int((Double(height) * scale).rounded())))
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

// MARK: - Ruler scale (evenly spaced stops, continuous in between)

enum ApertureRulerScale {
    static let maxPosition = Double(ApertureParams.stops.count - 1)

    /// Rounded to what the label shows, so equal labels always render equally.
    static func fStop(at position: Double) -> Double {
        let stops = ApertureParams.stops
        let p = max(0, min(maxPosition, position))
        let i = min(stops.count - 2, Int(p))
        let f = stops[i] * pow(stops[i + 1] / stops[i], p - Double(i))
        return f >= 9.95 ? f.rounded() : (f * 10).rounded() / 10
    }

    static func position(of fStop: Double) -> Double {
        let stops = ApertureParams.stops
        let f = max(stops[0], min(stops[stops.count - 1], fStop))
        let i = min(stops.count - 2, (stops.lastIndex { $0 <= f }) ?? 0)
        return Double(i) + log(f / stops[i]) / log(stops[i + 1] / stops[i])
    }

    /// Clamped position for a raw scroll offset. Scroll views round to whole pixels, so "on a stop" needs a little slack.
    static func position(scrolled raw: Double) -> Double {
        let p = max(0, min(maxPosition, raw))
        return abs(p - p.rounded()) < 0.015 ? p.rounded() : p
    }

    /// True when moving from `a` to `b` passes or lands on a stop; leaving one does not count.
    static func crossesStop(from a: Double, to b: Double) -> Bool {
        b > a ? b.rounded(.down) > a.rounded(.down) : b.rounded(.up) < a.rounded(.up)
    }

    /// Where the ruler comes to rest: on the stop when close to one, otherwise where it was left.
    static func settled(_ position: Double) -> Double {
        let p = max(0, min(maxPosition, position))
        return abs(p - p.rounded()) < 0.2 ? p.rounded() : p
    }

    static func label(_ f: Double) -> String { f >= 10 ? String(format: "%.0f", f) : String(format: "%.1f", f) }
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

// MARK: - Disparity map (neural or LiDAR)

struct ApertureDepthMap: Equatable, Sendable {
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

    /// Upright photo -> portrait-locked viewfinder.
    func rotatedToViewfinder(orientation: Int) -> ApertureDepthMap {
        rotated(quarterTurnsCW: [0, 1, 3, 2][max(0, min(3, orientation))])
    }

    func rotated(quarterTurnsCW: Int) -> ApertureDepthMap {
        let turns = ((quarterTurnsCW % 4) + 4) % 4
        guard turns != 0 else { return self }
        let W = turns == 2 ? width : height, H = turns == 2 ? height : width
        var out = [Float](repeating: 0, count: values.count)
        for y in 0..<H {
            for x in 0..<W {
                let u: Int, v: Int
                switch turns {
                case 1: u = y; v = height - 1 - x
                case 3: u = width - 1 - y; v = x
                default: u = width - 1 - x; v = height - 1 - y
                }
                out[y * W + x] = values[v * width + u]
            }
        }
        return ApertureDepthMap(width: W, height: H, values: out)
    }

    /// Same centred crop the photo gets: first the digital zoom (the depth map keeps the full field), then 3:2, 16:9 or 1:1.
    func centerCropped(aspect: Double, zoom: Double = 1) -> ApertureDepthMap {
        let z = zoom.isFinite && zoom > 1.01 ? zoom : 1
        let w = Double(width) / z, h = Double(height) / z, own = w / h
        let keepAspect = !(aspect > 0) || abs(own - aspect) / own <= 0.01
        guard z > 1 || !keepAspect else { return self }
        let cw = min(width, max(1, Int((keepAspect || own <= aspect ? w : h * aspect).rounded())))
        let ch = min(height, max(1, Int((keepAspect || own > aspect ? h : w / aspect).rounded())))
        let x0 = (width - cw) / 2, y0 = (height - ch) / 2
        var out: [Float] = []
        out.reserveCapacity(cw * ch)
        for y in y0..<(y0 + ch) { out.append(contentsOf: values[(y * width + x0)..<(y * width + x0 + cw)]) }
        return ApertureDepthMap(width: cw, height: ch, values: out)
    }
}

// MARK: - LiDAR + neural fusion

/// LiDAR knows true distances but is coarse and stops at about 5 m; the neural map has fine edges and unlimited range
/// but no scale. Fitting one to the other gives a metric map with the neural map's edges.
enum ApertureDepthFusion {
    /// Output units are dioptres / 1.2, so a 0.6 dioptre defocus gives full blur with the shared `fullAt` = 0.5.
    static let dioptresPerUnit: Float = 1.2
    private static let gw = 64, gh = 48

    struct Fit { var scale: Float; var offset: Float; var quality: Float }

    /// `neural`: raw model output. `lidar`: disparity in 1/m, NaN or <= 0 where unknown. Both cover the same frame.
    /// Returns nil when they disagree (misaligned, too few returns), so callers fall back to neural only.
    static func fuse(neural: ApertureDepthMap, lidar: ApertureDepthMap) -> ApertureDepthMap? {
        var best: (fit: Fit, n: [Float], d: [Float])?
        // Always try both ways up: a wrong one can still correlate. The nominal rotation wins unless the other is clearly better
        for turns in [0, 2] {
            let l = lidar.rotated(quarterTurnsCW: turns)
            let (n, d) = pairs(neural, l)
            if let f = fit(n, d), f.quality > (best?.fit.quality ?? 0) + (turns == 0 ? 0 : 0.15) { best = (f, n, d) }
        }
        guard let b = best, b.fit.quality >= 0.6 else { return nil }

        // Low-frequency correction toward the measured distances
        var res = [Float](repeating: 0, count: gw * gh), wgt = res
        for i in 0..<(gw * gh) where b.d[i] > 0 {
            let e = b.d[i] - (b.fit.scale * b.n[i] + b.fit.offset)
            wgt[i] = 1 / (1 + (e / 0.25) * (e / 0.25))
            res[i] = max(-0.5, min(0.5, e)) * wgt[i]
        }
        var field = [Float](repeating: 0, count: gw * gh)
        for y in 0..<gh {
            for x in 0..<gw {
                var s: Float = 0, w: Float = 0
                for j in max(0, y - 3)...min(gh - 1, y + 3) {
                    for i in max(0, x - 3)...min(gw - 1, x + 3) {
                        let g = exp(-Float((i - x) * (i - x) + (j - y) * (j - y)) / 5)
                        s += res[j * gw + i] * g
                        w += wgt[j * gw + i] * g
                    }
                }
                field[y * gw + x] = s / (w + 1.5) // fades out where LiDAR saw nothing
            }
        }
        var out = neural
        for y in 0..<out.height {
            let fy = max(0, min(Float(gh - 1), (Float(y) + 0.5) / Float(out.height) * Float(gh) - 0.5))
            let y0 = Int(fy), y1 = min(gh - 1, y0 + 1), ty = fy - Float(y0)
            for x in 0..<out.width {
                let fx = max(0, min(Float(gw - 1), (Float(x) + 0.5) / Float(out.width) * Float(gw) - 0.5))
                let x0 = Int(fx), x1 = min(gw - 1, x0 + 1), tx = fx - Float(x0)
                let top = field[y0 * gw + x0] * (1 - tx) + field[y0 * gw + x1] * tx
                let bot = field[y1 * gw + x0] * (1 - tx) + field[y1 * gw + x1] * tx
                let i = y * out.width + x
                let m = b.fit.scale * neural.values[i] + b.fit.offset + top * (1 - ty) + bot * ty
                out.values[i] = m.isFinite ? max(0, min(12, m)) / dioptresPerUnit : 0
            }
        }
        return out
    }

    private static func pairs(_ neural: ApertureDepthMap, _ lidar: ApertureDepthMap) -> ([Float], [Float]) {
        var n = [Float](repeating: 0, count: gw * gh), d = n
        for y in 0..<gh {
            for x in 0..<gw {
                let u = (Double(x) + 0.5) / Double(gw), v = (Double(y) + 0.5) / Double(gh)
                n[y * gw + x] = neural.values[Int(v * Double(neural.height)) * neural.width + Int(u * Double(neural.width))]
                let m = lidar.values[Int(v * Double(lidar.height)) * lidar.width + Int(u * Double(lidar.width))]
                d[y * gw + x] = m.isFinite && m > 0.15 && m < 12 ? m : 0
            }
        }
        return (n, d)
    }

    /// Robust line fit d = scale * n + offset; quality is the weighted correlation.
    private static func fit(_ n: [Float], _ d: [Float]) -> Fit? {
        let idx = d.indices.filter { d[$0] > 0 && n[$0].isFinite }
        guard idx.count > d.count / 8 else { return nil }
        let sorted = idx.map { d[$0] }.sorted()
        let spread = sorted[sorted.count * 19 / 20] - sorted[sorted.count / 20]
        // A flat wall has no relief to correlate; LiDAR alone is then the better answer
        if spread < 0.10 && idx.count > d.count * 3 / 4 { return Fit(scale: 0, offset: sorted[sorted.count / 2], quality: 1) }
        var w = [Float](repeating: 1, count: idx.count)
        var f = Fit(scale: 0, offset: 0, quality: 0)
        for _ in 0..<10 {
            var sw: Float = 0, sn: Float = 0, sd: Float = 0
            for (k, i) in idx.enumerated() { sw += w[k]; sn += w[k] * n[i]; sd += w[k] * d[i] }
            let mn = sn / sw, md = sd / sw
            var nn: Float = 0, nd: Float = 0, dd: Float = 0
            for (k, i) in idx.enumerated() {
                let a = n[i] - mn, b = d[i] - md
                nn += w[k] * a * a; nd += w[k] * a * b; dd += w[k] * b * b
            }
            guard nn > 1e-9, dd > 1e-9 else { return nil }
            f.scale = nd / nn
            f.offset = md - f.scale * mn
            f.quality = nd / (nn * dd).squareRoot()
            let err = idx.map { abs(d[$0] - f.scale * n[$0] - f.offset) }
            let sigma = max(0.02, err.sorted()[err.count / 2] * 2)
            for k in err.indices { w[k] = 1 / (1 + (err[k] / sigma) * (err[k] / sigma)) }
        }
        // Down-weighting must not hide a disagreement: most returns have to support the line
        let inliers = idx.filter { abs(d[$0] - f.scale * n[$0] - f.offset) < max(0.12, 0.15 * d[$0]) }.count
        guard f.scale > 0, inliers * 2 > idx.count else { return nil }
        return f
    }
}
