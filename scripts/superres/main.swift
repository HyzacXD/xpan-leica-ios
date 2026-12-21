// Geometry tests for the 2x super-resolution merge.   sr_tool test | sr_tool shader
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1 }; print(ok ? "  ok   " : "  FAIL ", what) }
func near(_ a: Double, _ b: Double, _ e: Double = 1e-6) -> Bool { abs(a - b) < e }

func runTests() {
    let h = SRMatrix(m: [1.002, 0.013, 5.25, -0.012, 0.998, -3.5, 1.5e-6, -2e-6, 1])
    let round = h * h.inverse!
    check(zip(round.m, SRMatrix.identity.m).allSatisfy { near($0 / round.m[8], $1, 1e-9) }, "matrix times its inverse is the identity")
    check(SRMatrix(m: [Double](repeating: 0, count: 9)).inverse == nil, "a singular matrix has no inverse")

    let H = 3024.0
    check(SuperResGeometry.anchorToMoving(movingToAnchorCI: .identity, anchorHeight: H, movingHeight: H)! == .identity, "no movement maps every pixel onto itself")
    // CoreImage y points up: moving content up by 0.5 on the anchor means reading 0.5 further down in the moving frame
    let t = SuperResGeometry.anchorToMoving(movingToAnchorCI: .translation(0.25, 0.5), anchorHeight: H, movingHeight: H)!
    let q = t.apply(100, 200)
    check(near(q.x, 99.75) && near(q.y, 200.5), "translation keeps its sign through the y flip")
    // Full chain against a point mapped by hand
    let inv = SuperResGeometry.anchorToMoving(movingToAnchorCI: h, anchorHeight: H, movingHeight: H)!
    var worst = 0.0
    for (mx, my) in [(0.0, 0.0), (4031, 0), (0, 3023), (4031, 3023), (1234, 987)] {
        let a = h.apply(mx + 0.5, H - (my + 0.5))
        let back = inv.apply(a.x - 0.5, H - a.y - 0.5)
        worst = max(worst, abs(back.x - mx), abs(back.y - my))
    }
    check(worst < 1e-6, "homography: anchor pixels find their moving pixel (\(worst) px)")
    var u = SRUniforms(); u.setMatrix(inv)
    let fx = u.h0 * 4031 + u.h1 * 3023 + u.h2, fw = u.h6 * 4031 + u.h7 * 3023 + u.h8
    check(abs(Double(fx / fw) - inv.apply(4031, 3023).x) < 0.002, "float precision is enough at the far corner")

    check(SuperResGeometry.anchorRows(outputRows: 0, 256, height: 3024) == 0..<129, "first strip")
    check(SuperResGeometry.anchorRows(outputRows: 256, 512, height: 3024) == 127..<257, "middle strip has both neighbours")
    check(SuperResGeometry.anchorRows(outputRows: 5888, 6048, height: 3024).upperBound == 3024, "last strip ends at the picture")
    var covered = true
    let tilt = SRMatrix(m: [0.9998, -0.0175, 20, 0.0175, 0.9998, -30, 0, 0, 1])
    for y0 in stride(from: 0, to: 6048, by: 256) {
        let a = SuperResGeometry.anchorRows(outputRows: y0, y0 + 256, height: 3024)
        guard let m = SuperResGeometry.movingRows(tilt, anchorRows: a, width: 4032, height: 3024) else { covered = false; continue }
        for x in stride(from: 0, to: 4032, by: 31) { for y in a {
            let v = tilt.apply(Double(x), Double(y)).y
            if v >= 0 && v <= 3023 { covered = covered && Double(m.lowerBound) <= max(0, v - 2) && Double(m.upperBound - 1) >= min(3023, v + 2) }
        } }
    }
    check(covered, "strip rows cover everything a 1 degree tilt can reach")
    check(SuperResGeometry.movingRows(.translation(0, 5000), anchorRows: 0..<129, width: 4032, height: 3024) == nil, "a strip outside the moving frame is skipped")

    func err(_ x: Double) -> Double { 3 + 7 * (x - 0.07) * (x - 0.07) }
    check(near(SuperResGeometry.parabolicOffset(before: err(-0.25), at: err(0), after: err(0.25), step: 0.25), 0.07), "parabola finds the minimum between steps")
    check(SuperResGeometry.parabolicOffset(before: 1, at: 1, after: 1, step: 0.25) == 0 && SuperResGeometry.parabolicOffset(before: 1, at: 2, after: 3, step: 0.25) == 0
          && SuperResGeometry.parabolicOffset(before: .infinity, at: 1, after: 2, step: 0.25) == 0, "flat, one-sided or missing errors change nothing")
}

switch CommandLine.arguments.dropFirst().first ?? "" {
case "test":
    runTests()
    print(failures == 0 ? "PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
case "shader":
    print(SuperResShaders.source)
default:
    print("usage: test | shader")
}
