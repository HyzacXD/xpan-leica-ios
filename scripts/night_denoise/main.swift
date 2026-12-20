// Off-device tests for IroNightDenoiseCore. Built and run by run_tests.sh (Linux or macOS, no Apple GPU needed).
import Foundation

var failures = 0
func check(_ ok: Bool, _ name: String, _ detail: String = "") {
    print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  [\(detail)]")")
    if !ok { failures += 1 }
}

struct Rng {
    var s: UInt64
    mutating func uniform() -> Float {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17
        return (Float(s >> 40) + 0.5) / Float(1 << 24)
    }
    mutating func normal() -> Float { (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform()) }
}

final class Stack {
    let w: Int, h: Int
    var r: [Float], g: [Float], b: [Float], wt: [Float]
    init(_ w: Int, _ h: Int) {
        self.w = w; self.h = h
        r = .init(repeating: 0, count: w * h); g = r; b = r; wt = .init(repeating: 1, count: w * h)
    }
    func run(amount: Float, model: IroNightDenoiseCore.NoiseModel? = nil, infer: IroNightDenoiseCore.Inference)
        -> (ok: Bool, r: [Float], g: [Float], b: [Float], model: IroNightDenoiseCore.NoiseModel?) {
        var or = [Float](repeating: -1, count: w * h), og = or, ob = or
        let n = w * h
        return r.withUnsafeBufferPointer { rp in g.withUnsafeBufferPointer { gp in b.withUnsafeBufferPointer { bp in
            wt.withUnsafeBufferPointer { wp in
                let s = IroNightDenoiseCore.Source(r: rp.baseAddress!, g: gp.baseAddress!, b: bp.baseAddress!,
                                                   w: wp.baseAddress!, width: w, height: h)
                guard let m = model ?? IroNightDenoiseCore.estimateNoise(s) else { return (false, [], [], [], nil) }
                let ok = or.withUnsafeMutableBufferPointer { a in og.withUnsafeMutableBufferPointer { c in
                    ob.withUnsafeMutableBufferPointer { d in
                        IroNightDenoiseCore.denoise(s, into: .init(r: a.baseAddress!, g: c.baseAddress!, b: d.baseAddress!),
                                                    model: m, amount: amount, infer: infer)
                    } } }
                precondition(or.count == n)
                return (ok, or, og, ob, m)
            } } } }
    }
}

// Synthetic stack: gradient scene, shot+read noise, left half merged from 8 frames and right half from 1
let trueA: Float = 0.004, trueB: Float = 2e-5
func synthetic(_ w: Int, _ h: Int) -> Stack {
    let s = Stack(w, h); var rng = Rng(s: 42)
    for y in 0..<h { for x in 0..<w {
        let i = y * w + x, n: Float = x < w / 2 ? 8 : 1
        let base = 0.05 + 0.9 * Float(y) / Float(h)
        s.wt[i] = n
        s.r[i] = max(0, base + rng.normal() * ((trueA * base + trueB) / n).squareRoot()) * n
        s.g[i] = max(0, base + rng.normal() * ((trueA * base + trueB) / n).squareRoot()) * n
        s.b[i] = max(0, base + rng.normal() * ((trueA * base + trueB) / n).squareRoot()) * n
    } }
    return s
}
let half = IroNightDenoiseCore.tileSize / 2, area = half * half
let identity: IroNightDenoiseCore.Inference = { x, n in Array(x[0..<(12 * n * n)]) }

do {
    let s = synthetic(700, 530)   // not a multiple of the tile, spans several tiles
    let res = s.run(amount: 1, infer: identity)
    var worst: Float = 0
    for i in 0..<(s.w * s.h) {
        worst = max(worst, abs(res.r[i] - s.r[i] / s.wt[i]), abs(res.g[i] - s.g[i] / s.wt[i]), abs(res.b[i] - s.b[i] / s.wt[i]))
    }
    check(res.ok && worst < 1e-5, "identity network returns the weight-normalised photo, every pixel written", "max error \(worst)")

    if let m = res.model {
        for y: Float in [0.1, 0.5, 0.9] {
            let want = ((trueA * y + trueB) * m.gain * m.gain).squareRoot()
            let got = (m.a * y * m.gain + m.b).squareRoot()
            // Linear sigma -> VST sigma halves it, so compare against half
            let ratio = got / (want / 2)
            check(abs(ratio - 1) < 0.2, "noise estimate near truth at luma \(y)", "ratio \(ratio)")
        }
        check(abs(m.sigma(y: 0.5, weight: 1) / m.sigma(y: 0.5, weight: 4) - 2) < 1e-3, "a quarter of the frames doubles sigma")
    } else { check(false, "noise model available") }

    check(!s.run(amount: 1, infer: { _, _ in nil }).ok, "inference failure is reported")
    check(!s.run(amount: 1, infer: { _, n in .init(repeating: .nan, count: 12 * n * n) }).ok, "NaN output is rejected")
    check(!s.run(amount: 1, infer: { _, n in .init(repeating: 0, count: 12 * n * n) }).ok, "all-zero output is rejected")

    let blurish: IroNightDenoiseCore.Inference = { x, n in x[0..<(12 * n * n)].map { $0 * 0.99 } }
    let zero = s.run(amount: 0, infer: blurish)
    check(zero.ok && zip(zero.r, zip(s.r, s.wt)).allSatisfy { abs($0 - $1.0 / $1.1) < 1e-5 }, "amount 0 leaves the photo alone")

    let m = s.run(amount: 1, infer: identity).model!
    var sigmaSeen: (l: Float, r: Float) = (0, 0)
    _ = s.run(amount: 1, infer: { x, n in
        if sigmaSeen.l == 0 { let row = n / 2; sigmaSeen = (x[12 * n * n + row * n + 60], x[12 * n * n + row * n + 240]) }
        return Array(x[0..<(12 * n * n)]) })
    check(abs(sigmaSeen.r / sigmaSeen.l - Float(8).squareRoot()) < 0.15, "noise map is stronger where fewer frames merged",
          "ratio \(sigmaSeen.r / sigmaSeen.l)")
    _ = m
}

// Real weights on a CPU network, compared with PyTorch
if CommandLine.arguments.count >= 3 {
    let res = URL(fileURLWithPath: CommandLine.arguments[1]), ref = URL(fileURLWithPath: CommandLine.arguments[2])
    let half16 = try Data(contentsOf: res.appendingPathComponent("iro_night_denoise_f16.bin"))
        .withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
    func f16(_ v: UInt16) -> Float {
        let e = Int(v >> 10) & 31, m = Float(v & 1023), sg: Float = v & 0x8000 != 0 ? -1 : 1
        return e == 0 ? sg * m * Float(sign: .plus, exponent: -24, significand: 1)
                      : sg * (1 + m / 1024) * Float(sign: .plus, exponent: e - 15, significand: 1)
    }
    let weights = half16.map(f16)
    func cnn(_ input: [Float], _ n: Int) -> [Float]? {
        var x = input, cur = 0
        for layer in 0..<12 {
            let ci = layer == 0 ? 13 : 96, co = layer == 11 ? 12 : 96, base = cur, bias = cur + co * ci * 9
            var out = [Float](repeating: 0, count: co * n * n)
            x.withUnsafeBufferPointer { xp in weights.withUnsafeBufferPointer { wp in out.withUnsafeMutableBufferPointer { op in
                let xb = xp.baseAddress!, wb = wp.baseAddress!
                nonisolated(unsafe) let o = op.baseAddress!, xs = xb, ws = wb
                DispatchQueue.concurrentPerform(iterations: co) { c in
                    let d = o + c * n * n
                    for i in 0..<(n * n) { d[i] = ws[bias + c] }
                    for k in 0..<ci { for ky in 0..<3 { for kx in 0..<3 {
                        let v = ws[base + ((c * ci + k) * 3 + ky) * 3 + kx], src = xs + k * n * n
                        let x0 = max(0, 1 - kx), x1 = min(n, n + 1 - kx)
                        for y in max(0, 1 - ky)..<min(n, n + 1 - ky) {
                            let a = d + y * n, q = src + (y + ky - 1) * n + (kx - 1)
                            for i in x0..<x1 { a[i] += v * q[i] }
                        }
                    } } }
                    if layer < 11 { for i in 0..<(n * n) where d[i] < 0 { d[i] = 0 } }
                }
            } } }
            cur = bias + co; x = out
        }
        precondition(cur == weights.count)
        return x
    }
    func floats(_ u: URL) throws -> [Float] { try Data(contentsOf: u).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
    let chk = try floats(res.appendingPathComponent("iro_night_denoise_check.bin"))
    let got = cnn(Array(chk[0..<(13 * 256)]), 16)!
    let worst = (0..<(12 * 256)).map { abs(got[$0] - chk[13 * 256 + $0]) }.max()!
    check(worst < 5e-3, "bundled weights reproduce the bundled self-check vector", "max error \(worst)")

    let planes = try floats(ref.appendingPathComponent("stack.f32"))   // r,g,b (weighted), w
    let dims = try String(contentsOf: ref.appendingPathComponent("stack.txt"), encoding: .utf8).split(separator: " ").map { Int($0.trimmingCharacters(in: .whitespacesAndNewlines))! }
    let s = Stack(dims[0], dims[1]), n = dims[0] * dims[1]
    s.r = Array(planes[0..<n]); s.g = Array(planes[n..<(2 * n)]); s.b = Array(planes[(2 * n)..<(3 * n)]); s.wt = Array(planes[(3 * n)..<(4 * n)])
    let out = s.run(amount: 1, infer: cnn)
    check(out.ok, "real network runs on a simulated night stack")
    if out.ok {
        let m = out.model!
        print("      model gain \(m.gain) a \(m.a) b \(m.b)")
        try (out.r + out.g + out.b).withUnsafeBufferPointer { Data(buffer: $0) }.write(to: ref.appendingPathComponent("swift_out.f32"))
        try "\(m.gain) \(m.a) \(m.b)".write(to: ref.appendingPathComponent("model.txt"), atomically: true, encoding: .utf8)
        // No tile seams: one whole-image-sized comparison is done in evaluate.py against untiled PyTorch
    }
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
