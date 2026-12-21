// Pure-logic tests + fixture generator for the shader harness.
//   aperture_tool test
//   aperture_tool shader > shaders.metal
//   aperture_tool fixture <dir> <dw> <dh> <style> <fstop> <creative 0|1> <taps> [tapX tapY]
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1 }; print(ok ? "  ok   " : "  FAIL ", what) }
func write(_ v: [Float], _ path: String) { try! v.withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: path)) }

func runTests() {
    func rays(_ s: ApertureStyle) -> Int { ApertureMask.rayDirections(spec: s.spec, rotation: 0).count }
    check(rays(.hex6) == 6 && rays(.oct8) == 8, "even blade counts give N rays")
    check(rays(.penta5) == 10 && rays(.hept7) == 14 && rays(.nona9) == 18, "odd blade counts give 2N rays")
    check(rays(.star8) == 8 && rays(.cross4) == 4 && rays(.snow6) == 6, "star cutouts give one ray per point")
    for s in ApertureStyle.allCases where s.spec.rays > 0 {
        let d = ApertureMask.rayDirections(spec: s.spec, rotation: 0.3)
        let sx = d.reduce(0) { $0 + $1.x }, sy = d.reduce(0) { $0 + $1.y }
        check(abs(sx) < 1e-9 && abs(sy) < 1e-9, "\(s.rawValue): rays are balanced around the light")
    }
    // Blade ray directions are perpendicular to the edges: the mask is narrowest along them
    let hexRay = ApertureMask.rayDirections(spec: ApertureStyle.hex6.spec, rotation: 0)[0]
    check(ApertureMask.transmission(hexRay.x * 0.9, hexRay.y * 0.9, spec: ApertureStyle.hex6.spec, roundness: 0, rotation: 0) == 0
          && ApertureMask.transmission(0, -0.9, spec: ApertureStyle.hex6.spec, roundness: 0, rotation: 0) == 1, "hexagon vertex up, rays off the flats")

    var last = Double.infinity
    var monotonic = true
    for n in ApertureParams.stops { var p = ApertureParams(); p.fStop = n; let b = ApertureOptics.resolve(p).blurFraction; monotonic = monotonic && b < last; last = b }
    check(monotonic && last == 0, "blur shrinks at every stop and reaches zero at f/16")
    var p = ApertureParams(); p.style = .hex6; p.fStop = 1.4
    check(ApertureOptics.resolve(p).roundness == 1 && ApertureOptics.resolve(p).rayStrength == 0, "auto: f/1.4 is round with no rays")
    p.fStop = 16
    check(ApertureOptics.resolve(p).roundness < 0.2 && ApertureOptics.resolve(p).rayStrength > 0.4, "auto: f/16 is polygonal with rays")
    p.fStop = 1.4; p.creative = true
    check(ApertureOptics.resolve(p).roundness < 0.2 && ApertureOptics.resolve(p).rayStrength > 0.2, "creative: shape and rays survive wide open")

    for s in ApertureStyle.allCases {
        let m = ApertureMask.bake(spec: s.spec, roundness: s.spec.roundness, rotation: 0), mean = ApertureMask.meanOverDisc(m)
        check(mean > 0.15 && mean <= 1.01, "\(s.rawValue): mask transmits \(Int(mean * 100))%")
    }
    let n = ApertureMask.size, heart = ApertureMask.bake(spec: ApertureStyle.heart.spec, roundness: 0, rotation: 0)
    var sym = true
    for j in 0..<n { for i in 0..<n { sym = sym && heart[j * n + i] == heart[j * n + n - 1 - i] } }
    func rowSum(_ j: Int) -> Int { (0..<n).reduce(0) { $0 + Int(heart[j * n + $1]) } }
    check(sym && rowSum(n / 4) > rowSum(n * 7 / 8) * 3, "heart is symmetric and point-down")

    // Tap on an object must land on the same object in the upright photo, in every orientation
    let up = ApertureDepthMap(width: 4, height: 3, values: (0..<12).map { Float($0) })
    for o in 0...3 {
        let vf = up.rotatedToViewfinder(orientation: o)
        var same = true
        for y in 0..<vf.height { for x in 0..<vf.width {
            var q = ApertureParams(); q.orientation = o
            q.focusX = (Double(x) + 0.5) / Double(vf.width); q.focusY = (Double(y) + 0.5) / Double(vf.height)
            let f = q.uprightFocus!
            same = same && up.values[Int(f.y * 3) * 4 + Int(f.x * 4)] == vf.values[y * vf.width + x]
        } }
        check(same, "orientation \(o): tap point and depth map rotate together")
    }
    // --- ruler
    typealias RS = ApertureRulerScale
    check(ApertureParams.stops.enumerated().allSatisfy { RS.fStop(at: Double($0.offset)) == $0.element && abs(RS.position(of: $0.element) - Double($0.offset)) < 1e-9 }, "every stop sits on its own mark")
    let sweep = (0...900).map { RS.fStop(at: Double($0) / 100) }
    check(zip(sweep, sweep.dropFirst()).allSatisfy { $0 <= $1 } && sweep.allSatisfy { RS.fStop(at: RS.position(of: $0)) == $0 }, "ruler is monotonic and round-trips")
    check(RS.fStop(at: -3) == 1.2 && RS.fStop(at: 99) == 16, "ruler clamps past its ends")
    check(RS.crossesStop(from: 2.9, to: 3.0) && RS.crossesStop(from: 3.1, to: 3.0) && RS.crossesStop(from: 2.9, to: 3.2) && RS.crossesStop(from: 3.2, to: 2.9), "tick when reaching or passing a stop")
    check(!RS.crossesStop(from: 3.0, to: 3.1) && !RS.crossesStop(from: 3.0, to: 2.9) && !RS.crossesStop(from: 3.2, to: 3.6) && !RS.crossesStop(from: 3, to: 3), "no tick when leaving a stop or between stops")
    check(RS.crossesStop(from: 2.9, to: RS.position(scrolled: 3 - 0.33 / 58)) && !RS.crossesStop(from: RS.position(scrolled: 3 - 0.33 / 58), to: 3.1), "pixel rounding neither loses nor delays a tick")
    check(RS.settled(3.15) == 3 && RS.settled(2.85) == 3 && RS.settled(3.5) == 3.5 && RS.settled(12) == 9, "settles on a nearby stop only")

    // --- light detection
    func probe(_ bg: Float, ev: Float? = nil, previous: [ApertureLight] = [], _ paint: (Int, Int) -> (Float, Float, Float)?) -> ApertureLightMap {
        let w = 640, h = 480
        var v = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let c = paint(x, y) ?? (bg, bg, bg), i = (y * w + x) * 4
            v[i] = c.0; v[i + 1] = c.1; v[i + 2] = c.2; v[i + 3] = 0.2126 * c.0 + 0.7152 * c.1 + 0.0722 * c.2
        } }
        return ApertureLightMap.detect(probe: v, width: w, height: h, ev100: ev, previousLights: previous)
    }
    func lamp(_ x: Int, _ y: Int) -> (Float, Float, Float)? {
        let d = (Float((x - 300) * (x - 300) + (y - 200) * (y - 200))).squareRoot()
        let g = d < 4 ? 1 : 0.08 + 0.55 * exp(-(d - 4) / 5)
        return (g, g, g)
    }
    let one = probe(0.08, lamp)
    check(one.lights.count == 1 && abs(one.lights[0].x - 300.5 / 640) < 0.004, "a glowing lamp at night is one light")
    check(probe(0.08, ev: 13, lamp).lights.isEmpty, "the same spot in daylight is not")
    check(probe(0.1) { x, y in (200..<400).contains(x) && (100..<300).contains(y) ? (1, 1, 1) : nil }.lights.isEmpty, "white sheet / shirt is not a light")
    check(probe(0.1) { x, y in (200..<206).contains(x) && (100..<300).contains(y) ? (1, 1, 1) : nil }.lights.isEmpty, "bright edge is not a light")
    check(probe(0.1) { x, y in (200..<208).contains(x) && (100..<108).contains(y) ? (1, 1, 1) : nil }.lights.isEmpty, "small hard-edged label is not a light")
    check(probe(0.1) { x, y in (200..<208).contains(x) && (100..<108).contains(y) ? (1, 0.1, 0.1) : nil }.lights.isEmpty, "red object is not a light")
    // Hysteresis: a lamp whose glow hovers at the threshold keeps its star, but never gets one from nothing
    func faint(_ glow: Float) -> (Int, Int) -> (Float, Float, Float)? {
        { x, y in
            let d = (Float((x - 300) * (x - 300) + (y - 200) * (y - 200))).squareRoot()
            let g = d < 4 ? 1 : 0.10 + glow * exp(-(d - 4) / 6)
            return (g, g, g)
        }
    }
    let seen = ApertureLight(x: 302.0 / 640, y: 201.0 / 480, radius: 0.006, strength: 0.3)
    let elsewhere = ApertureLight(x: 0.9, y: 0.9, radius: 0.006, strength: 0.3)
    let marginal = stride(from: Float(0.02), to: 0.30, by: 0.004).filter { probe(0.10, faint($0)).lights.isEmpty && !probe(0.10, previous: [seen], faint($0)).lights.isEmpty }
    check(marginal.count >= 2, "a light seen in the last frame survives a dip below the entry threshold (\(marginal.count) steps)")
    check(marginal.allSatisfy { probe(0.10, previous: [elsewhere], faint($0)).lights.isEmpty }, "a light elsewhere in the last frame does not relax this one")
    check(probe(0.10, previous: [seen]) { _, _ in nil }.lights.isEmpty, "a light that is gone does not linger")
    let kept = probe(0.08, previous: [seen], lamp).lights
    check(kept.count == 1 && abs(kept[0].x - 300.5 / 640) < 0.004, "a moving light is reported where it is now, not where it was")

    // White text on a dark screen: strokes 2 cells wide, softened by the lens, in lines like a chat or a terminal
    func text(_ x: Int, _ y: Int, pitch: Int, glyph: Int, line: Int, soft: Float) -> (Float, Float, Float)? {
        guard (180..<460).contains(x), (140..<340).contains(y) else { return nil }
        func ink(_ x: Int, _ y: Int) -> Bool {
            let gx = x / pitch, gy = y / line, u = x % pitch, v = y % line
            guard u < glyph, v < glyph + 1 else { return false }
            let h = (gx &* 73856093) ^ (gy &* 19349663)
            if h % 7 == 0 { return false } // word gaps
            return (h >> ((u / 2) + (v / 2) * 2)) & 1 == 1 // blocky pseudo letters
        }
        if ink(x, y) { return (1, 1, 1) }
        let near = [(-1, 0), (1, 0), (0, -1), (0, 1)].filter { ink(x + $0.0, y + $0.1) }.count
        let g = 0.08 + soft * Float(near)
        return (g, g, g)
    }
    for (pitch, glyph, line) in [(5, 4, 8), (6, 4, 9), (7, 5, 11), (8, 6, 12)] {
        for soft in [Float(0), 0.08, 0.16] {
            let n = probe(0.08) { text($0, $1, pitch: pitch, glyph: glyph, line: line, soft: soft) }.lights.count
            check(n == 0, "white text on a dark screen is not a light (pitch \(pitch), blur \(soft): \(n))")
        }
    }
    // A string of small bulbs is a cluster too, but every bulb glows and has dark space around it
    let bulbs = probe(0.06) { x, y in
        var g: Float = 0.06
        for k in 0..<8 {
            let dx = Float(x - (120 + k * 34)), dy = Float(y - (200 + (k % 2) * 6)), d = (dx * dx + dy * dy).squareRoot()
            g = max(g, d < 2 ? 1 : 0.06 + 0.55 * exp(-(d - 2) / 4))
        }
        return (g, g, g)
    }
    check(bulbs.lights.count == 8, "a string of small bulbs keeps every star (\(bulbs.lights.count)/8)")
    let cluster = probe(0.06) { x, y in
        var g: Float = 0.06
        for k in 0..<6 {
            let dx = Float(x - (200 + (k % 3) * 16)), dy = Float(y - (200 + (k / 3) * 16)), d = (dx * dx + dy * dy).squareRoot()
            g = max(g, d < 2 ? 1 : 0.06 + 0.55 * exp(-(d - 2) / 3))
        }
        return (g, g, g)
    }
    check(cluster.lights.count == 6, "a chandelier is not mistaken for text (\(cluster.lights.count)/6)")
    check(ApertureLightMap.ev100(iso: 50, exposureSec: 1.0 / 2000) > 12 && ApertureLightMap.ev100(iso: 1600, exposureSec: 1.0 / 30) < 4, "EV separates day from night")

    // --- LiDAR fusion: subject at 1.2 m, wall at 4 m, sky beyond LiDAR range
    func sceneDioptre(_ u: Double, _ v: Double) -> Float {
        let dx = u - 0.45, dy = v - 0.6
        if dx * dx / 0.03 + dy * dy / 0.12 < 1 { return 1 / 1.2 }
        return v < 0.25 ? 0.02 : 0.25
    }
    func makeMap(_ w: Int, _ h: Int, _ f: (Double, Double) -> Float) -> ApertureDepthMap {
        ApertureDepthMap(width: w, height: h, values: (0..<(w * h)).map { f((Double($0 % w) + 0.5) / Double(w), (Double($0 / w) + 0.5) / Double(h)) })
    }
    let neural = makeMap(518, 392) { (sceneDioptre($0, $1) * 0.7 + 0.1) } // right shape, wrong scale
    struct Seeded: RandomNumberGenerator { // SplitMix64, so a failure can be reproduced
        var s: UInt64
        mutating func next() -> UInt64 {
            s &+= 0x9E3779B97F4A7C15
            var z = s
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
    var rng = Seeded(s: 1)
    func noisyLidar() -> ApertureDepthMap { makeMap(320, 240) { u, v in
        let d = sceneDioptre(u, v)
        return d < 0.18 || Float.random(in: 0...1, using: &rng) < 0.1 ? .nan : d * Float.random(in: 0.97...1.03, using: &rng)
    } }
    let lidar = noisyLidar()
    func metres(_ m: ApertureDepthMap?, _ u: Double, _ v: Double) -> Float {
        m.map { 1 / max(0.01, $0.quantile(0.5, x: u, y: v, w: 0.01, h: 0.01) * ApertureDepthFusion.dioptresPerUnit) } ?? -1
    }
    let fused = ApertureDepthFusion.fuse(neural: neural, lidar: lidar)
    check(abs(metres(fused, 0.45, 0.6) - 1.2) < 0.06 && abs(metres(fused, 0.9, 0.7) - 4) < 0.4, "fusion recovers real distances (\(metres(fused, 0.45, 0.6)) m, \(metres(fused, 0.9, 0.7)) m)")
    check(metres(fused, 0.5, 0.1) > 12, "beyond LiDAR range the neural map extends the scene")
    var upright = 0, flipped = 0
    for seed in 0..<200 {
        rng = Seeded(s: UInt64(seed))
        let l = noisyLidar()
        if abs(metres(ApertureDepthFusion.fuse(neural: neural, lidar: l), 0.45, 0.6) - 1.2) < 0.06 { upright += 1 }
        if abs(metres(ApertureDepthFusion.fuse(neural: neural, lidar: l.rotated(quarterTurnsCW: 2)), 0.45, 0.6) - 1.2) < 0.06 { flipped += 1 }
    }
    check(upright == 200 && flipped == 200, "LiDAR frame orientation is resolved (upright \(upright)/200, upside-down \(flipped)/200)")
    let noise = makeMap(320, 240) { _, _ in Float.random(in: 0.2...3, using: &rng) }
    check(ApertureDepthFusion.fuse(neural: neural, lidar: noise) == nil, "LiDAR that contradicts the picture is rejected")
    check(ApertureDepthFusion.fuse(neural: neural, lidar: makeMap(320, 240) { _, _ in .nan }) == nil, "no LiDAR returns falls back to neural")
    let plane = ApertureDepthFusion.fuse(neural: makeMap(518, 392) { u, _ in 0.5 + Float(u) * 0.4 }, lidar: makeMap(320, 240) { _, _ in 0.5 })
    check(plane.map { $0.values.max()! - $0.values.min()! < 0.02 } ?? false, "LiDAR overrules fake relief on a flat wall")
    let crop = makeMap(40, 30) { u, _ in Float(u) }.centerCropped(aspect: 1)
    check(crop.width == 30 && crop.height == 30 && abs(crop.values[0] - 5.5 / 40) < 1e-5, "depth crop is centred like the photo")

    // Digital zoom: the depth camera still sees the whole wide field, the photo only its centre
    let wide = makeMap(400, 300) { u, _ in Float(u) }
    let z2 = wide.centerCropped(aspect: 4.0 / 3, zoom: 2)
    check(z2.width == 200 && z2.height == 150 && abs(z2.values[0] - 100.5 / 400) < 1e-5 && abs(z2.values[199] - 299.5 / 400) < 1e-5, "2x zoom keeps the centre half of the depth map")
    let z15 = wide.centerCropped(aspect: 1, zoom: 1.5)
    check(z15.width == 200 && z15.height == 200 && abs(z15.values[0] - 100.5 / 400) < 0.004, "zoom crop and aspect crop combine")
    check(wide.centerCropped(aspect: 4.0 / 3, zoom: 1.0) == wide && wide.centerCropped(aspect: 4.0 / 3, zoom: 1.005) == wide, "no zoom leaves the map alone")
    check(wide.centerCropped(aspect: 4.0 / 3, zoom: 0.5) == wide && wide.centerCropped(aspect: 4.0 / 3, zoom: .nan) == wide, "a nonsense zoom is ignored")
    rng = Seeded(s: 7)
    let zoomedNeural = makeMap(518, 392) { sceneDioptre(0.25 + $0 / 2, 0.25 + $1 / 2) * 0.7 + 0.1 }
    let zoomFused = ApertureDepthFusion.fuse(neural: zoomedNeural, lidar: noisyLidar().centerCropped(aspect: 4.0 / 3, zoom: 2))
    check(abs(metres(zoomFused, 0.4, 0.7) - 1.2) < 0.08 && abs(metres(zoomFused, 0.92, 0.7) - 4) < 0.5, "fusion lines up at 2x zoom")

    // Foreground blur must stay inside what ap_dilate can spread (5 tiles of 16 px, minus one block)
    for (w, h) in [(8064, 6048), (6048, 8064), (5712, 4284), (4032, 3024), (1080, 810), (8064, 2977)] {
        let b = ApertureOptics.bokehBuffer(width: w, height: h)
        var wideOpen = ApertureParams(); wideOpen.fStop = 1.2
        let reach = ApertureOptics.resolve(wideOpen).blurFraction * Double(max(b.width, b.height)) * 0.75
        check(max(b.width, b.height) <= 2048 && reach <= 64 && abs(Double(b.width) / Double(b.height) - Double(w) / Double(h)) < 0.01, "\(w)x\(h): bokeh buffer \(b.width)x\(b.height), reach \(Int(reach)) px")
    }
    check(ApertureOptics.bokehBuffer(width: 4032, height: 3024) == (2016, 1512), "12 MP still blurs at half size")

    // Focus follows the subject when the crop changes; mirrored previews flip left and right
    var tap = ApertureParams(); tap.focusX = 0.2; tap.focusY = 0.3
    check(tap.mirroredFocus().focusX == 0.8 && tap.mirroredFocus().focusY == 0.3 && ApertureParams().mirroredFocus().focusX == nil, "mirroring flips the tap left to right")

    let wall = ApertureDepthMap(width: 64, height: 64, values: (0..<4096).map { 0.95 + 0.02 * Float($0 % 64) / 64 }).normalized()
    check((wall.values.max()! - wall.values.min()!) < 0.15, "flat wall is not stretched into fake depth")
    let bad = ApertureDepthMap(width: 8, height: 8, values: [.nan] + [Float](repeating: 0, count: 63)).normalized()
    check(bad.values.allSatisfy { $0.isFinite }, "NaN / all-zero depth stays finite")
    var q = ApertureParams(); q.style = .heart; q.focusX = 0.2
    check(try! JSONDecoder().decode(ApertureParams.self, from: JSONEncoder().encode(q)) == q, "settings round-trip")
}

let a = CommandLine.arguments
switch a.count > 1 ? a[1] : "" {
case "test":
    runTests()
    print(failures == 0 ? "PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
case "shader":
    print(ApertureShaders.source)
case "lights": // <dir> <w> <h>: probe.f32 -> lights.f32
    let pr = try! Data(contentsOf: URL(fileURLWithPath: a[2] + "/probe.f32")).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let t0 = Date()
    let m = ApertureLightMap.detect(probe: pr, width: Int(a[3])!, height: Int(a[4])!)
    let ms = Date().timeIntervalSince(t0) * 1000
    write(m.mask.map { Float($0) / 255 }, a[2] + "/lights.f32")
    print(m.lights.count, String(format: "%.1fms", ms))
case "fixture":
    let dir = a[2], dw = Int(a[3])!, dh = Int(a[4])!
    var p = ApertureParams(); p.enabled = true; p.style = ApertureStyle(rawValue: a[5])!; p.fStop = Double(a[6])!; p.creative = a[7] == "1"
    if a.count > 10 { p.focusX = Double(a[9]); p.focusY = Double(a[10]) }
    let raw = try! Data(contentsOf: URL(fileURLWithPath: dir + "/rawdepth.f32")).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let depth = ApertureDepthMap(width: dw, height: dh, values: raw).normalized()
    let o = ApertureOptics.resolve(p), mask = ApertureMask.bake(spec: p.style.spec, roundness: o.roundness, rotation: 0)
    let rays = ApertureMask.rayDirections(spec: p.style.spec, rotation: 0)
    write(depth.values, dir + "/depth.f32")
    write(mask.map { Float($0) / 255 }, dir + "/mask.f32")
    write([depth.focusDisparity(tap: p.uprightFocus, face: nil), Float(o.blurFraction), Float(ApertureMask.meanOverDisc(mask)), Float(o.catEye),
           Float(o.rayStrength), Float(a[8])!, 0.004, Float(rays.count)] + rays.flatMap { [Float($0.x), Float($0.y)] }, dir + "/params.f32")
default:
    print("usage: test | shader | lights … | fixture …")
}
