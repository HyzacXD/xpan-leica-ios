import Foundation

// MARK: - Aperture Simulation: light-source detection (Foundation only, unit tested)
//
// A bright pixel is not a light. White shirts, plates, signs and snow reach the same values, so each bright blob
// is judged as a whole: small, compact, dark on every side, and glowing into its surroundings the way lamps do.

struct ApertureLight: Equatable, Sendable {
    var x: Double      // normalized, origin top-left
    var y: Double
    var radius: Double // fraction of the long edge
    var strength: Double
}

struct ApertureLightMap: Sendable {
    let width: Int
    let height: Int
    /// 0...255 confidence per cell; zero everywhere except on accepted lights.
    var mask: [UInt8]
    var lights: [ApertureLight]

    static let longEdge = 640
    private static let maxLights = 48

    private static func ramp(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = max(0, min(1, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    /// Exposure value at ISO 100: ~15 full sun, ~8 bright interior, below 5 night.
    static func ev100(iso: Float, exposureSec: Double, aperture: Double = 1.8) -> Float {
        guard iso > 0, exposureSec > 0 else { return 0 }
        return Float(log2(aperture * aperture / exposureSec) - log2(Double(iso) / 100))
    }

    /// Share of hard luma steps between neighbouring cells in the ring around a small blob. A lamp's halo fades smoothly
    /// (near 0) even with other lamps close by; lines of text measured 0.11 to 0.24.
    private static func clutter(_ probe: [Float], _ w: Int, _ h: Int, _ cx: Float, _ cy: Float, _ r: Float) -> Float {
        let inner = max(r * 1.5, r + 1.5), outer = max(r * 4.5, r + 6)
        var steps = 0, pairs = 0
        for y in max(0, Int(cy - outer))...min(h - 2, max(0, Int(cy + outer))) {
            for x in max(0, Int(cx - outer))...min(w - 2, max(0, Int(cx + outer))) {
                let dx = Float(x) - cx, dy = Float(y) - cy, d2 = dx * dx + dy * dy
                guard d2 >= inner * inner, d2 <= outer * outer else { continue }
                let c = probe[(y * w + x) * 4 + 3]
                if abs(probe[(y * w + x + 1) * 4 + 3] - c) >= 0.26 { steps += 1 }
                if abs(probe[((y + 1) * w + x) * 4 + 3] - c) >= 0.26 { steps += 1 }
                pairs += 2
            }
        }
        return pairs > 0 ? Float(steps) / Float(pairs) : 0
    }

    /// `probe`: 4 floats per cell = gamma RGB of the cell's brightest sample, then the cell's mean luma.
    /// `previousLights`: lights of the last viewfinder frame. Near one of them the entry bar is lower, so a lamp that
    /// hovers around the threshold does not flicker; its position always comes from the current frame.
    static func detect(probe: [Float], width w: Int, height h: Int, ev100: Float? = nil, previousLights: [ApertureLight] = []) -> ApertureLightMap {
        var map = ApertureLightMap(width: w, height: h, mask: [UInt8](repeating: 0, count: w * h), lights: [])
        guard w > 32, h > 32, probe.count >= w * h * 4 else { return map }
        let long = Float(max(w, h))

        // Scene key: lamps only dominate when the rest of the picture is not itself bright
        var hist = [Int](repeating: 0, count: 64)
        var samples = 0
        var i = 3
        while i < w * h * 4 { hist[max(0, min(63, Int(probe[i] * 63)))] += 1; samples += 1; i += 4 * 5 }
        var acc = 0, median: Float = 1
        for (b, c) in hist.enumerated() { acc += c; if acc * 2 >= samples { median = Float(b) / 63; break } }
        // In daylight a small white spot is a reflection or an object, whatever it looks like
        let darkScene = (1 - ramp(0.30, 0.46, median)) * (1 - ramp(8.0, 10.0, ev100 ?? 0))
        guard darkScene > 0.02 else { return map }

        func hot(_ c: Int) -> Bool {
            let r = probe[c * 4], g = probe[c * 4 + 1], b = probe[c * 4 + 2]
            let m = max(r, max(g, b))
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            return m > 0.955 && y > 0.74
        }

        var seen = [Bool](repeating: false, count: w * h)
        var stack: [Int] = []
        var found: [(cells: [Int], light: ApertureLight)] = []
        let maxDiameter = 0.030 * long
        var specks: [(x: Float, y: Float)] = []

        for start in 0..<(w * h) where !seen[start] && hot(start) {
            var cells: [Int] = []
            var x0 = w, x1 = 0, y0 = h, y1 = 0
            stack.append(start)
            seen[start] = true
            while let c = stack.popLast() {
                cells.append(c)
                let x = c % w, y = c / w
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                for dy in -1...1 {
                    for dx in -1...1 {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                        let n = ny * w + nx
                        if !seen[n] && hot(n) { seen[n] = true; stack.append(n) }
                    }
                }
            }
            if cells.count <= 3 { specks.append((Float(x0 + x1) / 2, Float(y0 + y1) / 2)) }
            // Small and compact
            let bw = Float(x1 - x0 + 1), bh = Float(y1 - y0 + 1)
            guard max(bw, bh) <= maxDiameter else { continue }
            guard max(bw, bh) / min(bw, bh) <= 2.0 || max(bw, bh) <= 3 else { continue }
            guard Float(cells.count) / (bw * bh) >= 0.50 else { continue }

            // Dark on every side, with light spilling from the near ring to the far ring
            let cx = Float(x0 + x1) / 2, cy = Float(y0 + y1) / 2, r = max(bw, bh) / 2
            func ring(_ radius: Float) -> [Float] {
                (0..<24).compactMap { k in
                    let a = Float(k) * .pi / 12
                    let x = Int((cx + cos(a) * radius).rounded()), y = Int((cy + sin(a) * radius).rounded())
                    guard x >= 0, y >= 0, x < w, y < h else { return nil }
                    return probe[(y * w + x) * 4 + 3]
                }.sorted()
            }
            let near = ring(r + 3), far = ring(r * 1.6 + 0.014 * long), outer = ring(r * 2 + 0.028 * long)
            guard near.count >= 10, far.count >= 10, outer.count >= 10 else { continue }
            let farHigh = far[far.count * 9 / 10], outerMid = outer[outer.count / 2]
            let nx = Double((cx + 0.5) / Float(w)), ny = Double((cy + 0.5) / Float(h))
            let known = previousLights.contains { ($0.x - nx) * ($0.x - nx) + ($0.y - ny) * ($0.y - ny) < 0.06 * 0.06 }
            let contrast = known ? 1 - ramp(0.42, 0.64, farHigh) : 1 - ramp(0.36, 0.56, farHigh)
            let glow = near[near.count / 2] - outerMid
            let glowing = known ? ramp(0.015, 0.09, glow) : ramp(0.03, 0.12, glow)
            let s = darkScene * contrast * glowing
            guard s > (known ? 0.04 : 0.08) else { continue }
            // Letters and icons on a dark screen: tiny white marks with more hard-edged marks all around them
            if max(bw, bh) <= 6, clutter(probe, w, h, cx, cy, r) > 0.08 { continue }
            found.append((cells, ApertureLight(x: nx, y: ny, radius: Double(r / long), strength: Double(s))))
        }

        // Dense clouds of tiny specks are leaves, glitter or fabric, not lamps
        found.removeAll { f in
            guard f.cells.count <= 3 else { return false }
            let x = Float(f.light.x) * Float(w), y = Float(f.light.y) * Float(h), reach = 0.05 * long
            return specks.filter { abs($0.x - x) < reach && abs($0.y - y) < reach }.count > 7
        }
        found.sort { $0.light.strength * ($0.light.radius + 0.002) > $1.light.strength * ($1.light.radius + 0.002) }
        for f in found.prefix(maxLights) {
            map.lights.append(f.light)
            let v = UInt8(max(0, min(255, f.light.strength * 255)))
            for c in f.cells {
                let x = c % w, y = c / w
                for dy in -1...1 { // one cell of margin so bilinear sampling keeps the whole core
                    for dx in -1...1 where x + dx >= 0 && y + dy >= 0 && x + dx < w && y + dy < h {
                        let n = (y + dy) * w + x + dx
                        map.mask[n] = max(map.mask[n], v)
                    }
                }
            }
        }
        return map
    }
}
