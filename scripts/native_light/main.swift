// Tests for Authentic Lighting.   tool shader | tool field in.ppm out.bin | tool scenes dir | tool check dir
import Foundation

struct Pic {
    var w: Int, h: Int, rgb: [UInt8]
    init(_ w: Int, _ h: Int, _ f: (Double, Double) -> (Double, Double, Double)) { // linear light, 0...1 coordinates
        self.w = w; self.h = h; rgb = []
        for y in 0..<h { for x in 0..<w {
            let c = f((Double(x) + 0.5) / Double(w), (Double(y) + 0.5) / Double(h))
            for v in [c.0, c.1, c.2] { let g = v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055; rgb.append(UInt8(max(0, min(255, (g * 255).rounded())))) }
        } }
    }
    init(path: String) {
        let d = [UInt8](try! Data(contentsOf: URL(fileURLWithPath: path)))
        var i = 0, t: [Int] = []
        while t.count < 4 { var s = ""; while d[i] > 32 { s.append(Character(UnicodeScalar(d[i]))); i += 1 }; i += 1; t.append(Int(s) ?? 0) }
        w = t[1]; h = t[2]; rgb = Array(d[i...])
    }
    func write(_ path: String) { try! (Data("P6 \(w) \(h) 255\n".utf8) + Data(rgb)).write(to: URL(fileURLWithPath: path)) }
    /// Area average down to the grid, like the filtered downscale on the phone.
    func field() -> NativeLightField {
        let g = NativeLightField.gridSize(width: Double(w), height: Double(h))
        var out: [UInt8] = []
        for y in 0..<g.height { for x in 0..<g.width {
            let x0 = x * w / g.width, x1 = max(x0 + 1, (x + 1) * w / g.width), y0 = y * h / g.height, y1 = max(y0 + 1, (y + 1) * h / g.height)
            for c in 0..<3 { var s = 0; for j in y0..<y1 { for i in x0..<x1 { s += Int(rgb[(j * w + i) * 3 + c]) } }; out.append(UInt8(s / ((x1 - x0) * (y1 - y0)))) }
            out.append(255)
        } }
        return NativeLightField(rgba: out, width: g.width, height: g.height)!
    }
    func lin(_ x: Double, _ y: Double, _ c: Int) -> Double { Double(NativeLightField.linear(Float(rgb[(Int(y * Double(h)) * w + Int(x * Double(w))) * 3 + c]) / 255)) }
    func luma(_ x: Double, _ y: Double) -> Double { 0.2126 * lin(x, y, 0) + 0.7152 * lin(x, y, 1) + 0.0722 * lin(x, y, 2) }
    func mean(_ x: ClosedRange<Double>, _ y: ClosedRange<Double>) -> Double {
        var s = 0.0; for j in 0..<20 { for i in 0..<20 { s += luma(x.lowerBound + (x.upperBound - x.lowerBound) * Double(i) / 20, y.lowerBound + (y.upperBound - y.lowerBound) * Double(j) / 20) } }; return s / 400
    }
}
func save(_ f: NativeLightField, _ path: String) {
    var d = withUnsafeBytes(of: f.uniforms) { Data($0) }
    f.coefficients.withUnsafeBytes { d.append(contentsOf: $0) }
    try! d.write(to: URL(fileURLWithPath: path))
}
func grey(_ v: Double) -> (Double, Double, Double) { (v, v, v) }
/// Squeezed by HDR: a sky and a dark foreground only 2 stops apart, with fine texture; a coloured patch in each
func hdr(_ x: Double, _ y: Double) -> (Double, Double, Double) {
    if (0.1...0.2).contains(x), (0.1...0.2).contains(y) { return (0.75, 0.42, 0.30) }
    if (0.1...0.2).contains(x), (0.8...0.9).contains(y) { return (0.16, 0.05, 0.03) }
    let t = (Int(x * 300) % 2 == 0) ? 1.08 : 0.92
    return y < 0.5 ? (0.42 * t, 0.45 * t, 0.50 * t) : grey(0.11 * t)
}
let scenes: [(String, Pic)] = [
    ("hdr", Pic(1200, 900, hdr)), ("hdr_small", Pic(600, 450, hdr)),
    ("contrasty", Pic(600, 450) { _, y in grey(y < 0.5 ? 0.80 : 0.008) }),
    ("grey", Pic(600, 450) { _, _ in grey(0.18) }), ("snow", Pic(600, 450) { _, _ in grey(0.80) }),
    ("night", Pic(600, 450) { x, y in hypot(x - 0.5, y - 0.4) < 0.03 ? grey(1) : grey(0.012) }),
    ("ramp", Pic(1200, 300) { x, _ in grey(x) }), ("ends", Pic(600, 450) { x, _ in grey(x < 0.5 ? 0 : 1) })
]
var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1 }; print(ok ? "  ok   " : "  FAIL ", what) }
func f2(_ v: Double) -> String { String(format: "%.2f", v) }

let args = CommandLine.arguments
switch args[1] {
case "shader": print(NativeLightShader.source)
case "field": save(Pic(path: args[2]).field(), args[3])
case "scenes": for (n, p) in scenes { p.write("\(args[2])/\(n).ppm"); save(p.field(), "\(args[2])/\(n).bin"); print(n) }
default:
    let src = Dictionary(uniqueKeysWithValues: scenes)
    let out = Dictionary(uniqueKeysWithValues: scenes.map { ($0.0, Pic(path: "\(args[2])/\($0.0)_out.ppm")) })
    check(MemoryLayout<NativeLightUniforms>.stride == 24, "uniforms match the Metal struct")
    let a = src["hdr"]!, b = out["hdr"]!
    func range(_ p: Pic) -> Double { log2(p.mean(0.4...0.9, 0.05...0.3) / p.mean(0.4...0.9, 0.7...0.95)) }
    check(range(b) > range(a) + 0.5 && range(b) < range(a) + 1.5, "squeezed light opens up: \(f2(range(a))) -> \(f2(range(b))) stops")
    func whole(_ p: Pic) -> Double { log2((p.mean(0.3...0.9, 0.05...0.45) * p.mean(0.3...0.9, 0.55...0.95)).squareRoot()) }
    check(abs(whole(b) - whole(a)) < 0.25, "overall exposure stays: \(f2(whole(b) - whole(a))) EV")
    // Edge: brightness right beside the border equals the brightness further away
    var halo = 0.0
    for (near, far) in [(0.485, 0.35), (0.515, 0.65)] {
        let n = b.mean(0.4...0.9, (near - 0.005)...(near + 0.005)), f = b.mean(0.4...0.9, (far - 0.005)...(far + 0.005))
        let n0 = a.mean(0.4...0.9, (near - 0.005)...(near + 0.005)), f0 = a.mean(0.4...0.9, (far - 0.005)...(far + 0.005))
        halo = max(halo, abs(log2(n / f) - log2(n0 / f0)))
    }
    check(halo < 0.12, "no halo at the edge: \(f2(halo)) stops")
    for (n, y) in [("light", 0.15), ("shadow", 0.85)] {
        let r = { (p: Pic, c: Int) in p.lin(0.15, y, c) / p.lin(0.15, y, 1) }
        check(abs(r(b, 0) / r(a, 0) - 1) < 0.06 && abs(r(b, 2) / r(a, 2) - 1) < 0.08, "colour in the \(n) keeps its hue and saturation")
    }
    let tex = { (p: Pic) in p.luma(0.5 + 0.5 / 300, 0.8) / p.luma(0.5 + 1.5 / 300, 0.8) }
    check(abs(log2(tex(b) / tex(a))) < 0.08, "fine texture is not exaggerated")
    let s = out["hdr_small"]!
    var diff = 0.0
    for y in stride(from: 0.05, to: 0.95, by: 0.05) where abs(y - 0.5) > 0.02 { diff = max(diff, abs(log2(s.mean(0.4...0.9, y...(y + 0.02)) / b.mean(0.4...0.9, y...(y + 0.02))))) }
    check(diff < 0.05, "viewfinder size and full size agree: \(f2(diff)) stops")
    let c0 = src["contrasty"]!, c1 = out["contrasty"]!
    let grow = log2(c1.luma(0.5, 0.1) / c1.luma(0.5, 0.9)) - log2(c0.luma(0.5, 0.1) / c0.luma(0.5, 0.9))
    check(grow >= 0 && grow < 1.0, "hard light is left mostly alone: +\(f2(grow)) stops on 6.6")
    check(abs(log2(out["grey"]!.luma(0.5, 0.5) / 0.18)) < 0.05, "a plain grey wall stays grey")
    check(abs(log2(out["snow"]!.luma(0.5, 0.5) / 0.80)) < 0.1, "snow stays white")
    let n0 = src["night"]!.luma(0.9, 0.9), n1 = out["night"]!.luma(0.9, 0.9)
    check(n1 <= n0 * 1.02 && n1 > n0 * 0.6 && out["night"]!.luma(0.5, 0.4) > 0.97, "night is not lifted, lamps still glow")
    let r = out["ramp"]!
    check((1..<r.w).allSatisfy { Int(r.rgb[(150 * r.w + $0) * 3]) >= Int(r.rgb[(150 * r.w + $0 - 1) * 3]) - 1 }, "a gradient stays a gradient")
    check(out["ends"]!.luma(0.2, 0.5) == 0 && out["ends"]!.luma(0.8, 0.5) > 0.999, "black stays black, white stays white")
    check(NativeLightField(rgba: [], width: 0, height: 0) == nil, "an empty picture is refused")
    print(failures == 0 ? "PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
}
