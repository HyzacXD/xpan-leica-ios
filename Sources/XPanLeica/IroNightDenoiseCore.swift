import Foundation

// MARK: - Iro Night AI Denoise: platform-independent core
//
// Runs on the *merged linear* night stack, BEFORE black point, white balance, local tone mapping and 8-bit
// quantisation. At that point noise still follows the sensor's shot/read model, and the accumulator weight says
// how many frames really contributed to each pixel. After tone mapping (up to 8x local gain) neither is true.
//
//   1. Variance-stabilise:  u = sqrt(gain * y + vstOffset)
//   2. Estimate the noise model (variance = a*y + b, per merged frame) from flat blocks of the photo itself
//   3. Build a per-pixel noise map: sigma(y) / sqrt(weight)  -> motion areas with fewer frames are cleaned harder
//   4. Run the neural network tile by tile with a halo equal to its receptive field (no seams)
//   5. Blend by `amount`, protect highlights, return to linear light
//
// This file imports Foundation only, so it can be compiled and tested off-device (scripts/night_denoise/run_tests.sh).

enum IroNightDenoiseCore {
    /// Full-resolution tile edge fed to the network. Must be even.
    static let tileSize = 512
    /// 12 conv layers (3x3) on a 2x pixel-unshuffled grid = 12 half-res px = 24 full-res px of context.
    static let halo = 24
    /// Must match the offset used when the network was trained.
    static let vstOffset: Float = 2e-3
    static let inputChannels = 13
    static let outputChannels = 12

    /// Read-only view of the accumulator: weighted linear RGB sums plus the weight plane.
    struct Source {
        let r: UnsafePointer<Float>
        let g: UnsafePointer<Float>
        let b: UnsafePointer<Float>
        let w: UnsafePointer<Float>
        let width: Int
        let height: Int
    }

    /// Receives normalised (weight-divided) linear RGB.
    struct Destination {
        let r: UnsafeMutablePointer<Float>
        let g: UnsafeMutablePointer<Float>
        let b: UnsafeMutablePointer<Float>
    }

    /// Single-frame noise in gained linear light: variance = a * y + b.
    struct NoiseModel {
        var gain: Float
        var a: Float
        var b: Float

        /// Noise sigma in the variance-stabilised domain for gained luma `y` and merge weight `w`.
        @inline(__always)
        func sigma(y: Float, weight w: Float) -> Float {
            let v = (a * y + b) / ((y + IroNightDenoiseCore.vstOffset) * max(w, 0.05))
            return min(0.6, v.squareRoot())
        }
    }

    /// Takes [1, 13, n, n] NCHW input (n = half the tile edge) and returns [1, 12, n, n], or nil on failure.
    typealias Inference = (_ input: [Float], _ halfEdge: Int) -> [Float]?

    @inline(__always)
    private static func mirror(_ i: Int, _ n: Int) -> Int {
        var v = i
        if v < 0 { v = -v - 1 }
        if v >= n { v = 2 * n - 1 - v }
        return max(0, min(n - 1, v))
    }

    // MARK: Noise estimation

    static func estimateNoise(_ s: Source) -> NoiseModel? {
        let w = s.width, h = s.height
        guard w >= 64, h >= 64 else { return nil }

        // Exposure normalisation: 99.5th percentile luma -> 1.0
        var lum: [Float] = []
        let step = max(1, Int((Double(w * h) / 60_000.0).squareRoot()))
        for y in Swift.stride(from: step / 2, to: h, by: step) {
            for x in Swift.stride(from: step / 2, to: w, by: step) {
                let i = y * w + x
                let l = (s.r[i] + s.g[i] + s.b[i]) / (3 * max(s.w[i], 1e-5))
                if l.isFinite { lum.append(max(0, l)) }
            }
        }
        guard lum.count >= 256 else { return nil }
        lum.sort()
        let gain = 1.0 / max(1e-3, lum[Int(Float(lum.count - 1) * 0.995)])

        // 16x16 blocks: energy of a dilated Laplacian. The 2 px spacing sees through the short-range
        // correlation that demosaicing and sub-pixel warping introduce; a 1 px kernel reads far too low.
        let block = 16, pad = 2
        let cols = (w - 2 * pad) / block, rows = (h - 2 * pad) / block
        let skip = max(1, Int((Double(cols * rows) / 16_000.0).squareRoot()))
        var ys: [Float] = [], vs: [Float] = []
        let side = block + 2 * pad
        var u = [Float](repeating: 0, count: side * side)
        for by in Swift.stride(from: 0, to: rows, by: skip) {
            for bx in Swift.stride(from: 0, to: cols, by: skip) {
                let x0 = bx * block, y0 = by * block
                var energy: Float = 0, lumaSum: Float = 0, weightSum: Float = 0
                for plane in [s.r, s.g, s.b] {
                    for y in 0..<side {
                        for x in 0..<side {
                            let i = (y0 + y) * w + x0 + x
                            u[y * side + x] = (max(0, plane[i] / max(s.w[i], 1e-5)) * gain + vstOffset).squareRoot()
                        }
                    }
                    for y in pad..<(pad + block) {
                        for x in pad..<(pad + block) {
                            let c = y * side + x
                            let up = c - 2 * side, dn = c + 2 * side
                            let e: Float = u[up - 2] + u[up + 2] + u[dn - 2] + u[dn + 2]
                            let f: Float = u[up] + u[dn] + u[c - 2] + u[c + 2]
                            let l = (e - 2 * f + 4 * u[c]) / 6
                            energy += l * l
                            lumaSum += u[c] * u[c] - vstOffset
                        }
                    }
                }
                for y in pad..<(pad + block) {
                    for x in pad..<(pad + block) { weightSum += s.w[(y0 + y) * w + x0 + x] }
                }
                let n = Float(block * block)
                let yMean = lumaSum / (3 * n)
                let variance = energy / (3 * n) * (weightSum / n)
                // Crushed blacks and clipped highlights carry no usable noise statistics
                if yMean > 2e-4, yMean < 0.95, variance.isFinite, variance > 1e-9 {
                    ys.append(yMean)
                    vs.append(variance * (yMean + vstOffset))
                }
            }
        }
        guard ys.count >= 48 else { return nil }

        // Quantile fit of variance = k * (y + rho): flat blocks form the lower envelope, texture only adds energy.
        let tau: Float = 0.15
        var best: (loss: Float, k: Float, rho: Float)?
        var rho: Float = 1e-4
        while rho < 4 {
            let z = zip(ys, vs).map { log($1 / ($0 + rho)) }
            let q = z.sorted()[Int(Float(z.count - 1) * tau)]
            var loss: Float = 0
            for v in z { loss += v > q ? tau * (v - q) : (1 - tau) * (q - v) }
            if best == nil || loss < best!.loss { best = (loss, exp(q), rho) }
            rho *= 2
        }
        guard let fit = best, fit.k.isFinite else { return nil }
        return NoiseModel(gain: gain, a: fit.k, b: fit.k * fit.rho)
    }

    // MARK: Tiled denoise

    /// Returns false without a usable result if inference fails or looks wrong; the caller must then discard
    /// `dst` and keep using the untouched source planes.
    static func denoise(
        _ s: Source,
        into dst: Destination,
        model: NoiseModel,
        amount: Float,
        infer: Inference
    ) -> Bool {
        let w = s.width, h = s.height
        let tile = tileSize, half = tile / 2, area = half * half
        let core = tile - 2 * halo
        let strength = max(0, min(1, amount))

        var rgb = [Float](repeating: 0, count: 3 * tile * tile)
        var weight = [Float](repeating: 0, count: tile * tile)
        var lumaHalf = [Float](repeating: 0, count: area)
        var rowBlur = [Float](repeating: 0, count: area)
        var input = [Float](repeating: 0, count: inputChannels * area)

        for ty in Swift.stride(from: 0, to: h, by: core) {
            for tx in Swift.stride(from: 0, to: w, by: core) {
                // Variance-stabilised tile, mirrored at the photo border
                for y in 0..<tile {
                    let sy = mirror(ty - halo + y, h) * w
                    for x in 0..<tile {
                        let i = sy + mirror(tx - halo + x, w)
                        let t = y * tile + x
                        let wt = max(s.w[i], 1e-5)
                        let k = model.gain / wt
                        rgb[t] = (max(0, s.r[i] * k) + vstOffset).squareRoot()
                        rgb[tile * tile + t] = (max(0, s.g[i] * k) + vstOffset).squareRoot()
                        rgb[2 * tile * tile + t] = (max(0, s.b[i] * k) + vstOffset).squareRoot()
                        weight[t] = wt
                    }
                }
                // PixelUnshuffle(2), PyTorch channel order: c * 4 + dy * 2 + dx
                for c in 0..<3 {
                    for dy in 0..<2 {
                        for dx in 0..<2 {
                            let out = (c * 4 + dy * 2 + dx) * area
                            for y in 0..<half {
                                let src = c * tile * tile + (2 * y + dy) * tile + dx
                                for x in 0..<half { input[out + y * half + x] = rgb[src + 2 * x] }
                            }
                        }
                    }
                }
                // Locally averaged luma (5x5 at half-res) so the noise map itself is not noisy
                for i in 0..<area {
                    var sum: Float = 0
                    for c in 0..<12 { let v = input[c * area + i]; sum += v * v }
                    lumaHalf[i] = max(0, sum / 12 - vstOffset)
                }
                for y in 0..<half {
                    for x in 0..<half {
                        var sum: Float = 0
                        for k in -2...2 { sum += lumaHalf[y * half + max(0, min(half - 1, x + k))] }
                        rowBlur[y * half + x] = sum / 5
                    }
                }
                var sigmaSum: Float = 0
                for y in 0..<half {
                    for x in 0..<half {
                        var sum: Float = 0
                        for k in -2...2 { sum += rowBlur[max(0, min(half - 1, y + k)) * half + x] }
                        let t = 2 * y * tile + 2 * x
                        let wt = min(min(weight[t], weight[t + 1]), min(weight[t + tile], weight[t + tile + 1]))
                        let sg = model.sigma(y: sum / 5, weight: wt)
                        input[12 * area + y * half + x] = sg
                        sigmaSum += sg
                    }
                }

                guard let out = infer(input, half), out.count == outputChannels * area else { return false }

                // A backgrounded app or GPU fault can hand back zeros/NaNs: reject the whole result, never half a photo
                var change: Float = 0
                for i in 0..<(outputChannels * area) { change += abs(out[i] - input[i]) }
                change /= Float(outputChannels * area)
                guard change.isFinite, change <= 3 * sigmaSum / Float(area) + 0.02 else { return false }

                let yEnd = min(core, h - ty), xEnd = min(core, w - tx)
                let planes = [dst.r, dst.g, dst.b]
                for c in 0..<3 {
                    for y in 0..<yEnd {
                        let yy = y + halo
                        for x in 0..<xEnd {
                            let xx = x + halo
                            let noisy = rgb[c * tile * tile + yy * tile + xx]
                            let clean = out[(c * 4 + (yy & 1) * 2 + (xx & 1)) * area + (yy >> 1) * half + (xx >> 1)]
                            // Lamps and neon are far above the noise floor and outside the trained range: leave them
                            let hl = max(0, min(1, (1.25 - noisy) / 0.20))
                            let v = max(0, noisy + (clean - noisy) * strength * hl)
                            planes[c][(ty + y) * w + tx + x] = max(0, v * v - vstOffset) / model.gain
                        }
                    }
                }
            }
        }
        return true
    }
}
