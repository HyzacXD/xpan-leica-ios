import Foundation

// MARK: - 2x sub-pixel shift-and-add: geometry and Metal kernels
//
// Foundation only on purpose: scripts/superres/run_tests.sh compiles this file on Linux/macOS and runs the shader
// source on the CPU against a synthetic burst whose true high-resolution picture is known.

/// Row-major 3x3 projective transform in double precision (float loses sub-pixel accuracy while chaining at 4000 px).
struct SRMatrix: Equatable, Sendable {
    var m: [Double]

    static let identity = SRMatrix(m: [1, 0, 0, 0, 1, 0, 0, 0, 1])
    static func translation(_ x: Double, _ y: Double) -> SRMatrix { SRMatrix(m: [1, 0, x, 0, 1, y, 0, 0, 1]) }
    static func scale(_ s: Double) -> SRMatrix { SRMatrix(m: [s, 0, 0, 0, s, 0, 0, 0, 1]) }

    static func * (a: SRMatrix, b: SRMatrix) -> SRMatrix {
        var out = [Double](repeating: 0, count: 9)
        for r in 0..<3 { for c in 0..<3 { for k in 0..<3 { out[r * 3 + c] += a.m[r * 3 + k] * b.m[k * 3 + c] } } }
        return SRMatrix(m: out)
    }

    var inverse: SRMatrix? {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        guard det.isFinite, abs(det) > 1e-12 else { return nil }
        return SRMatrix(m: [e * i - f * h, c * h - b * i, b * f - c * e,
                            f * g - d * i, a * i - c * g, c * d - a * f,
                            d * h - e * g, b * g - a * h, a * e - b * d].map { $0 / det })
    }

    func apply(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        let w = m[6] * x + m[7] * y + m[8]
        return ((m[0] * x + m[1] * y + m[2]) / w, (m[3] * x + m[4] * y + m[5]) / w)
    }
}

enum SuperResGeometry {
    /// Turns "moving frame -> anchor" in CoreImage space (origin bottom-left, pixel centres at .5) into
    /// "anchor pixel index -> moving pixel index" (origin top-left, pixel centres at whole numbers).
    static func anchorToMoving(movingToAnchorCI forward: SRMatrix, anchorHeight: Double, movingHeight: Double) -> SRMatrix? {
        func pixelToCI(_ h: Double) -> SRMatrix { SRMatrix(m: [1, 0, 0.5, 0, -1, h - 0.5, 0, 0, 1]) }
        guard let back = forward.inverse, let ciToPixel = pixelToCI(movingHeight).inverse else { return nil }
        var out = ciToPixel * back * pixelToCI(anchorHeight)
        guard abs(out.m[8]) > 1e-9 else { return nil }
        let k = out.m[8]
        out.m = out.m.map { $0 / k }
        return out.m.allSatisfy(\.isFinite) ? out : nil
    }

    /// Anchor rows read for output rows `y0..<y1`, including the neighbours needed for interpolation.
    static func anchorRows(outputRows y0: Int, _ y1: Int, height: Int) -> Range<Int> {
        let a = Int((Double(y0) * 0.5 - 0.25).rounded(.down)), b = Int((Double(y1 - 1) * 0.5 - 0.25).rounded(.down)) + 2
        return max(0, a)..<min(height, b)
    }

    /// Moving-frame rows covering `anchorRows`; nil when that part of the frame lies outside the picture.
    /// A projective map takes its extremes over a rectangle at the corners.
    static func movingRows(_ h: SRMatrix, anchorRows r: Range<Int>, width: Int, height: Int, margin: Int = 4) -> Range<Int>? {
        let ys = [(0, r.lowerBound - 1), (width - 1, r.lowerBound - 1), (0, r.upperBound), (width - 1, r.upperBound)]
            .map { h.apply(Double($0.0), Double($0.1)).y }
        guard ys.allSatisfy(\.isFinite) else { return nil }
        let a = max(-1e6, ys.min()!), b = min(1e6, ys.max()!)
        let lo = max(0, Int(a.rounded(.down)) - margin), hi = min(height, Int(b.rounded(.up)) + margin + 1)
        return lo < hi ? lo..<hi : nil
    }

    /// Minimum of the parabola through three equally spaced errors, relative to the middle one and never past the half step.
    static func parabolicOffset(before: Double, at: Double, after: Double, step: Double) -> Double {
        let curve = before - 2 * at + after
        guard before.isFinite, at.isFinite, after.isFinite, curve > 1e-9, before >= at, after >= at else { return 0 }
        return max(-0.5, min(0.5, 0.5 * (before - after) / curve)) * step
    }
}

/// Mirrors `SRUniforms` in the shader (all 4-byte scalars, so no padding surprises).
struct SRUniforms {
    var h0: Float = 1, h1: Float = 0, h2: Float = 0
    var h3: Float = 0, h4: Float = 1, h5: Float = 0
    var h6: Float = 0, h7: Float = 0, h8: Float = 1
    var outY0: Float = 0
    var anchorY0: Float = 0
    var movY0: Float = 0
    var movRows: Float = 0
    var movHeight: Float = 0
    var gain: Float = 1
    var sharp: Float = 1
    var patchThr: Float = 11
    var isAnchor: Float = 0
    var noise: Float = 0.0004
    var outWidth: UInt32 = 0

    mutating func setMatrix(_ s: SRMatrix) {
        let f = s.m.map { Float($0) }
        (h0, h1, h2, h3, h4, h5, h6, h7, h8) = (f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8])
    }
}

enum SuperResShaders {
    static let kernelNames = ["sr_tensor_strip", "sr_robustness_strip", "sr_splat_gather_2x", "sr_finalize_strip"]

    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct SRUniforms {
        float h0; float h1; float h2;   // anchor pixel -> moving pixel, row-major
        float h3; float h4; float h5;
        float h6; float h7; float h8;
        float outY0;        // first output row of this strip
        float anchorY0;     // first anchor row of the per-strip textures
        float movY0;        // first moving-frame row held by the strip texture
        float movRows;
        float movHeight;    // full moving-frame height
        float gain;         // linear exposure match
        float sharp;
        float patchThr;
        float isAnchor;
        float noise;        // luma gradient energy that still counts as flat
        uint outWidth;
    };

    constexpr sampler srLin(coord::normalized, address::clamp_to_edge, filter::linear);

    static inline float sr_lin1(float v) { return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f); }
    static inline float sr_gam1(float v) { return v <= 0.0031308f ? v * 12.92f : 1.055f * pow(v, 1.0f / 2.4f) - 0.055f; }
    static inline float sr_max3(float3 c) { return max(c.x, max(c.y, c.z)); }
    static inline float3 sr_abs(float3 c) { return max(c, -c); }

    static inline float2 sr_map(float2 p, constant SRUniforms& u) {
        float w = u.h6 * p.x + u.h7 * p.y + u.h8;
        return float2((u.h0 * p.x + u.h1 * p.y + u.h2) / w, (u.h3 * p.x + u.h4 * p.y + u.h5) / w);
    }

    // sRGB code value 0..255 after the exposure gain; keeps growing past white so clipped highlights still differ
    static inline float sr_eq1(float v, float gain) {
        if (gain == 1.0f) { return v * 255.0f; }
        float l = sr_lin1(v) * gain;
        return l <= 1.0f ? sr_gam1(l) * 255.0f : 255.0f + (l - 1.0f) * 180.0f;
    }

    static inline float3 sr_readClamped(texture2d<float, access::read> t, int x, int y) {
        x = clamp(x, 0, int(t.get_width()) - 1);
        y = clamp(y, 0, int(t.get_height()) - 1);
        return t.read(uint2(uint(x), uint(y))).xyz;
    }

    // 0. Smoothed structure tensor of the anchor (gamma luma), one strip at a time
    kernel void sr_tensor_strip(texture2d<float, access::read> anchor [[texture(0)]],
                                texture2d<float, access::write> out [[texture(1)]],
                                constant SRUniforms& u [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
        int cx = int(gid.x);
        int cy = int(gid.y) + int(u.anchorY0);
        float l[25];
        for (int j = 0; j < 5; ++j) {
            for (int i = 0; i < 5; ++i) {
                l[j * 5 + i] = dot(sr_readClamped(anchor, cx + i - 2, cy + j - 2), float3(0.299f, 0.587f, 0.114f));
            }
        }
        float xx = 0.0f;
        float xy = 0.0f;
        float yy = 0.0f;
        for (int j = 1; j < 4; ++j) {
            for (int i = 1; i < 4; ++i) {
                int k = j * 5 + i;
                float gx = (l[k - 4] - l[k - 6] + 2.0f * (l[k + 1] - l[k - 1]) + l[k + 6] - l[k + 4]) * 0.125f;
                float gy = (l[k + 4] - l[k - 6] + 2.0f * (l[k + 5] - l[k - 5]) + l[k + 6] - l[k - 4]) * 0.125f;
                float w = (i == 2 ? 2.0f : 1.0f) * (j == 2 ? 2.0f : 1.0f) / 16.0f;
                xx += w * gx * gx;
                xy += w * gx * gy;
                yy += w * gy * gy;
            }
        }
        out.write(float4(xx, xy, yy, 0.0f), gid);
    }

    // 1. How far each anchor pixel may trust the moving frame: 3x3 patch + highlight difference, Tukey biweight
    kernel void sr_robustness_strip(texture2d<float, access::read> anchor [[texture(0)]],
                                    texture2d<float, access::sample> moving [[texture(1)]],
                                    texture2d<float, access::write> conf [[texture(2)]],
                                    constant SRUniforms& u [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        int cx = int(gid.x);
        int cy = int(gid.y) + int(u.anchorY0);
        float2 movSize = float2(float(moving.get_width()), float(moving.get_height()));
        float2 centre = sr_map(float2(float(cx), float(cy)), u);
        // Outside the moving frame there is nothing to add
        if (!(centre.x >= 0.0f && centre.y >= 0.0f && centre.x <= movSize.x - 1.0f && centre.y <= u.movHeight - 1.0f)) {
            conf.write(float4(0.0f), gid);
            return;
        }
        float3 n[25];
        for (int j = 0; j < 5; ++j) {
            for (int i = 0; i < 5; ++i) { n[j * 5 + i] = sr_readClamped(anchor, cx + i - 2, cy + j - 2) * 255.0f; }
        }
        // Reading the moving frame between its pixels blurs fine detail by up to f(1-f) times the local curvature. That
        // difference is what super-resolution feeds on, so it must not count as movement.
        float fx = centre.x - floor(centre.x);
        float fy = centre.y - floor(centre.y);
        float ex = fx * (1.0f - fx);
        float ey = fy * (1.0f - fy);
        float patchSum = 0.0f;
        float cDiff = 0.0f;
        for (int j = 0; j < 3; ++j) {
            for (int i = 0; i < 3; ++i) {
                int k = j * 3 + i;
                int c = (j + 1) * 5 + i + 1;
                float3 a = n[c] / 255.0f;
                float3 soft = sr_abs(n[c - 1] + n[c + 1] - n[c] * 2.0f) * ex + sr_abs(n[c - 5] + n[c + 5] - n[c] * 2.0f) * ey;
                float2 q = sr_map(float2(float(cx + i - 1), float(cy + j - 1)), u);
                q.y = clamp(q.y - u.movY0, 0.0f, u.movRows - 1.0f);
                float3 m = moving.sample(srLin, (q + 0.5f) / movSize, level(0.0f)).xyz;
                float3 d = sr_abs(float3(sr_eq1(m.x, u.gain), sr_eq1(m.y, u.gain), sr_eq1(m.z, u.gain)) - n[c]);
                d = max(d - soft, float3(0.0f));
                patchSum += d.x + d.y + d.z;
                if (k == 4) {
                    cDiff = sr_max3(d);
                    if (max(sr_max3(a), sr_max3(m)) >= 0.882f) {
                        float3 la = float3(sr_lin1(a.x), sr_lin1(a.y), sr_lin1(a.z));
                        float3 lm = float3(sr_lin1(m.x), sr_lin1(m.y), sr_lin1(m.z)) * u.gain;
                        cDiff = max(cDiff, sr_max3(max(sr_abs(lm - la) * 255.0f - soft, float3(0.0f))));
                    }
                }
            }
        }
        float grad = sr_max3(sr_abs(n[13] - n[11]) + sr_abs(n[17] - n[7]));
        float tighten = 1.0f / (1.0f + grad / 36.0f);
        float luma = dot(n[12], float3(0.299f, 0.587f, 0.114f));
        float thr = max(5.0f, u.patchThr * sqrt(1.0f + luma / 255.0f) * (0.45f + 0.55f * tighten));
        float r = max(patchSum / 27.0f, cDiff * 0.78f) / (thr * 1.30f);
        float t = max(0.0f, 1.0f - r * r);
        conf.write(float4(t * t, 0.0f, 0.0f, 0.0f), gid);
    }

    // 2. Adds one frame to the 2x grid: every output pixel gathers the 3x3 native pixels around its true position.
    //    `moving` is an sRGB texture, so reads are already linear light.
    kernel void sr_splat_gather_2x(texture2d<float, access::read> moving [[texture(0)]],
                                   texture2d<float, access::sample> conf [[texture(1)]],
                                   texture2d<float, access::sample> tensor [[texture(2)]],
                                   constant SRUniforms& u [[buffer(0)]],
                                   device float4* acc [[buffer(1)]],
                                   device float* own [[buffer(2)]],
                                   uint2 gid [[thread_position_in_grid]]) {
        uint idx = gid.y * u.outWidth + gid.x;
        float2 p0 = (float2(float(gid.x), float(gid.y) + u.outY0) + 0.5f) * 0.5f - 0.5f;
        float2 stripSize = float2(float(tensor.get_width()), float(tensor.get_height()));
        float2 stripUV = (float2(p0.x, p0.y - u.anchorY0) + 0.5f) / stripSize;

        float weight = u.sharp;
        if (u.isAnchor < 0.5f) {
            weight *= conf.sample(srLin, stripUV, level(0.0f)).x;
            if (weight <= 0.002f) { return; }
        }

        // Kernel stretched along edges and narrowed across them; round where the picture is flat. The width was measured
        // in scripts/superres: a base of 0.45f smears the detail the extra frames bring and ends up softer than a cubic upscale.
        float3 j = tensor.sample(srLin, stripUV, level(0.0f)).xyz;
        float diff = sqrt((j.x - j.z) * (j.x - j.z) + 4.0f * j.y * j.y);
        float coherence = diff / (j.x + j.z + u.noise);
        float angle = 0.5f * atan2(2.0f * j.y, j.x - j.z); // direction of the gradient, across the edge
        float2 across = float2(cos(angle), sin(angle));
        float sPar = 0.27f * (1.0f + 0.40f * coherence);
        float sPerp = 0.27f * (1.0f - 0.31f * coherence);
        float kPar = 0.5f / (sPar * sPar);
        float kPerp = 0.5f / (sPerp * sPerp);

        float2 q = sr_map(p0, u);
        int qx = int(floor(q.x + 0.5f));
        int qy = int(floor(q.y + 0.5f));
        int w = int(moving.get_width());
        int y0 = int(u.movY0);
        int rows = int(u.movRows);
        float3 sum = float3(0.0f);
        float ws = 0.0f;
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dx = -1; dx <= 1; ++dx) {
                int x = qx + dx;
                int y = qy + dy - y0;
                if (x < 0 || y < 0 || x >= w || y >= rows) { continue; }
                float2 d = float2(float(qx + dx) - q.x, float(qy + dy) - q.y);
                float a = d.x * across.x + d.y * across.y;
                float b = d.y * across.x - d.x * across.y;
                float k = exp(-a * a * kPerp - b * b * kPar);
                sum += moving.read(uint2(uint(x), uint(y))).xyz * k;
                ws += k;
            }
        }
        acc[idx] = acc[idx] + float4(sum * (u.gain * weight), ws * weight);
        if (u.isAnchor > 0.5f) { own[idx] = ws; }
    }

    static inline float4 sr_cubic(float t) {
        float t2 = t * t;
        float t3 = t2 * t;
        return float4(-0.5f * t3 + t2 - 0.5f * t, 1.5f * t3 - 2.5f * t2 + 1.0f, -1.5f * t3 + 2.0f * t2 + 0.5f * t, 0.5f * t3 - 0.5f * t2);
    }

    static inline uint sr_byte(float v) { return uint(clamp(sr_gam1(max(v, 0.0f)) * 255.0f + 0.5f, 0.0f, 255.0f)); }

    // 3. Normalise. Where the other frames were rejected (movement), a sharp cubic upscale of the anchor takes over.
    //    Coverage is measured in anchors: 1 = nothing but the anchor contributed.
    kernel void sr_finalize_strip(texture2d<float, access::read> anchor [[texture(0)]],
                                  constant SRUniforms& u [[buffer(0)]],
                                  device float4* acc [[buffer(1)]],
                                  device float* own [[buffer(2)]],
                                  device uint* out [[buffer(3)]],
                                  uint2 gid [[thread_position_in_grid]]) {
        uint idx = gid.y * u.outWidth + gid.x;
        float4 s = acc[idx];
        float3 c = s.xyz / max(s.w, 1e-5f);
        float coverage = s.w / max(own[idx], 1e-5f);
        float fallback = 1.0f - smoothstep(1.0f, 1.15f, coverage);
        if (fallback > 0.001f) {
            float2 p = (float2(float(gid.x), float(gid.y) + u.outY0) + 0.5f) * 0.5f - 0.5f;
            int ix = int(floor(p.x));
            int iy = int(floor(p.y));
            float4 wx = sr_cubic(p.x - float(ix));
            float4 wy = sr_cubic(p.y - float(iy));
            float fx[4] = {wx.x, wx.y, wx.z, wx.w};
            float fy[4] = {wy.x, wy.y, wy.z, wy.w};
            float3 cub = float3(0.0f);
            float3 lo = float3(1e6f);
            float3 hi = float3(0.0f);
            for (int j = 0; j < 4; ++j) {
                for (int i = 0; i < 4; ++i) {
                    float3 t = sr_readClamped(anchor, ix + i - 1, iy + j - 1);
                    cub += t * (fx[i] * fy[j]);
                    if (i > 0 && i < 3 && j > 0 && j < 3) { lo = min(lo, t); hi = max(hi, t); }
                }
            }
            c = mix(c, clamp(cub, lo, hi), fallback);
        }
        out[idx] = sr_byte(c.x) | (sr_byte(c.y) << 8) | (sr_byte(c.z) << 16) | 0xFF000000u;
    }
    """
}
