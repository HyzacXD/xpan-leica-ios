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
    print("usage: test | shader | fixture …")
}
