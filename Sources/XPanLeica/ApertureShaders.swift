import Foundation

// MARK: - Aperture Simulation: Metal kernels
//
// Plain `float` throughout (no half/float mixing). scripts/aperture/run_tests.sh compiles and *runs* this exact
// source on the CPU through a small metal_stdlib shim, so keep to the subset that shim supports.

enum ApertureShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct ApertureUniforms {
        float halfW;         // half-res buffer size
        float halfH;
        float maxRadius;     // half-res px
        float focus;         // disparity 0..1
        float deadZone;
        float fullAt;        // disparity delta for maximum blur
        float maskMean;
        float catEye;
        float personLock;    // 1 = a person matte is bound
        float highlight;     // HDR boost of near-clipped values
        float taps;
        float rayStrength;
        float grain;
        float seed;
        float hasBokeh;
        float aspect;        // width / height
    };

    struct StreakUniforms {
        float dirX;
        float dirY;
        float stride;
        float falloff;       // per-pixel attenuation
        float addAccum;
        float gain;
        float pad0;
        float pad1;
    };

    constexpr sampler linS(coord::normalized, address::clamp_to_edge, filter::linear);

    static inline float ap_max3(float3 c) { return max(c.x, max(c.y, c.z)); }
    static inline float ap_luma(float3 c) { return dot(c, float3(0.2126f, 0.7152f, 0.0722f)); }

    static inline float ap_lin1(float v) {
        return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f);
    }
    static inline float ap_gam1(float v) {
        return v <= 0.0031308f ? v * 12.92f : 1.055f * pow(v, 1.0f / 2.4f) - 0.055f;
    }
    static inline float3 ap_toLinear(float3 c) {
        c = clamp(c, float3(0.0f), float3(1.6f));
        return float3(ap_lin1(c.x), ap_lin1(c.y), ap_lin1(c.z));
    }
    static inline float3 ap_toGamma(float3 c) {
        c = max(c, float3(0.0f));
        return float3(ap_gam1(c.x), ap_gam1(c.y), ap_gam1(c.z));
    }

    // Invertible highlight expansion f(m) = m (1 + k m^4) on the max channel. Invertible matters: a uniformly
    // clipped sky must come back as exactly the same white after blurring.
    static inline float3 ap_expand(float3 c, float k) {
        float m = min(ap_max3(c), 1.6f);
        float m2 = m * m;
        return c * (1.0f + k * m2 * m2);
    }
    static inline float3 ap_compress(float3 c, float k) {
        float y = ap_max3(c);
        if (y <= 1e-5f) { return c; }
        float m = min(y, pow(y / max(k, 1e-3f), 0.2f));
        for (int i = 0; i < 6; ++i) {
            float m2 = m * m;
            float m4 = m2 * m2;
            m = m - (m * (1.0f + k * m4) - y) / (1.0f + 5.0f * k * m4);
        }
        return c * (m / y);
    }

    // Signed blur radius in half-res px: + behind the focal plane, - in front of it.
    static inline float ap_coc(float disparity, constant ApertureUniforms& u) {
        float d = u.focus - disparity;
        float a = clamp((fabs(d) - u.deadZone) / u.fullAt, 0.0f, 1.0f) * u.maxRadius;
        return d >= 0.0f ? a : -a * 0.75f;
    }

    // 0. Low-res guide: rgb (gamma) + disparity at the depth map's own resolution
    kernel void ap_guide(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d<float, access::read> depth [[texture(1)]],
                         texture2d<float, access::write> out [[texture(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
        float2 size = float2(float(out.get_width()), float(out.get_height()));
        float3 c = float3(0.0f);
        for (int j = 0; j < 3; ++j) {
            for (int i = 0; i < 3; ++i) {
                float2 uv = (float2(float(gid.x), float(gid.y)) + (float2(float(i), float(j)) + 0.5f) / 3.0f) / size;
                c += src.sample(linS, uv, level(0.0f)).xyz;
            }
        }
        out.write(float4(c / 9.0f, depth.read(gid).x), gid);
    }

    // 1. Half-res linear HDR colour + signed blur radius (joint bilateral depth upsampling)
    kernel void ap_prepare(texture2d<float, access::sample> src [[texture(0)]],
                           texture2d<float, access::read> guide [[texture(1)]],
                           texture2d<float, access::sample> person [[texture(2)]],
                           texture2d<float, access::sample> lights [[texture(3)]],
                           texture2d<float, access::write> out [[texture(4)]],
                           constant ApertureUniforms& u [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
        float2 size = float2(u.halfW, u.halfH);
        float2 uv = (float2(float(gid.x), float(gid.y)) + 0.5f) / size;
        float3 g;
        if (float(src.get_width()) > u.halfW * 2.5f) {
            // More than 2x smaller than the photo (48 MP): one bilinear tap would skip pixels, and small lamps with them
            float2 o = float2(0.25f) / size;
            g = (src.sample(linS, uv + float2(-o.x, -o.y), level(0.0f)).xyz + src.sample(linS, uv + float2(o.x, -o.y), level(0.0f)).xyz
               + src.sample(linS, uv + float2(-o.x, o.y), level(0.0f)).xyz + src.sample(linS, uv + o, level(0.0f)).xyz) * 0.25f;
        } else {
            g = src.sample(linS, uv, level(0.0f)).xyz;
        }

        float2 gs = float2(float(guide.get_width()), float(guide.get_height()));
        float2 gp = uv * gs - 0.5f;
        int2 base = int2(int(floor(gp.x + 0.5f)), int(floor(gp.y + 0.5f)));
        float sum = 0.0f;
        float wsum = 1e-6f;
        for (int j = -2; j <= 2; ++j) {
            for (int i = -2; i <= 2; ++i) {
                int2 q = int2(clamp(base.x + i, 0, int(gs.x) - 1), clamp(base.y + j, 0, int(gs.y) - 1));
                float4 t = guide.read(uint2(uint(q.x), uint(q.y)));
                float2 dp = float2(float(base.x + i), float(base.y + j)) - gp;
                float3 dc = t.xyz - g;
                float w = exp(-dot(dp, dp) * 0.45f - dot(dc, dc) * 70.0f) + 1e-5f * exp(-dot(dp, dp));
                sum += t.w * w;
                wsum += w;
            }
        }
        float disparity = sum / wsum;
        float matte = person.sample(linS, uv, level(0.0f)).x * u.personLock;
        // Only people standing in the focal plane are locked sharp; others blur with their own distance
        matte *= 1.0f - smoothstep(0.34f, 0.50f, fabs(disparity - u.focus));
        disparity = mix(disparity, u.focus, smoothstep(0.35f, 0.75f, matte));

        // Detected lights carry far more energy than a clipped pixel can record
        float isolated = smoothstep(0.72f, 0.97f, ap_max3(g)) * lights.sample(linS, uv, level(0.0f)).x;
        float3 hdr = ap_expand(ap_toLinear(g), u.highlight) * (1.0f + 5.0f * isolated);
        out.write(float4(hdr, ap_coc(disparity, u)), gid);
    }

    // 2. Edge-aware 2x reduction: only averages texels on the same side of a depth edge
    kernel void ap_reduce(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> out [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int mx = int(src.get_width()) - 1;
        int my = int(src.get_height()) - 1;
        float4 t[4];
        float ref = 0.0f;
        for (int k = 0; k < 4; ++k) {
            int x = min(int(gid.x) * 2 + (k & 1), mx);
            int y = min(int(gid.y) * 2 + (k >> 1), my);
            t[k] = src.read(uint2(uint(x), uint(y)));
            if (k == 0 || fabs(t[k].w) > fabs(ref)) { ref = t[k].w; }
        }
        float4 acc = float4(0.0f);
        float ws = 0.0f;
        for (int k = 0; k < 4; ++k) {
            float w = exp(-0.8f * fabs(t[k].w - ref)) + 1e-4f;
            acc += t[k] * w;
            ws += w;
        }
        out.write(float4(acc.xyz / ws, ref), gid);
    }

    // 3. Largest foreground radius per 4x4 block of the quarter-size level, then spread to its reach
    kernel void ap_tiles(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> out [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int mx = int(src.get_width()) - 1;
        int my = int(src.get_height()) - 1;
        float m = 0.0f;
        for (int j = 0; j < 4; ++j) {
            for (int i = 0; i < 4; ++i) {
                int x = min(int(gid.x) * 4 + i, mx);
                int y = min(int(gid.y) * 4 + j, my);
                m = max(m, -src.read(uint2(uint(x), uint(y))).w);
            }
        }
        out.write(float4(m, 0.0f, 0.0f, 0.0f), gid);
    }

    kernel void ap_dilate(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> out [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int mx = int(src.get_width()) - 1;
        int my = int(src.get_height()) - 1;
        float m = 0.0f;
        for (int j = -5; j <= 5; ++j) {
            for (int i = -5; i <= 5; ++i) {
                int x = clamp(int(gid.x) + i, 0, mx);
                int y = clamp(int(gid.y) + j, 0, my);
                float v = src.read(uint2(uint(x), uint(y))).x;
                float gap = (max(fabs(float(i)), fabs(float(j))) - 1.0f) * 16.0f; // half-res px between blocks
                m = max(m, v > gap ? v : 0.0f);
            }
        }
        out.write(float4(m, 0.0f, 0.0f, 0.0f), gid);
    }

    // Shape of one highlight at `p` (unit disc), clipped by the lens barrel away from the optical centre
    static inline float ap_sprite(texture2d<float, access::sample> mask, float2 p, float2 field, float catEye, float soft) {
        float r2 = dot(p, p);
        if (r2 >= 1.21f) { return 0.0f; }
        float m = mask.sample(linS, p * 0.5f + 0.5f, level(0.0f)).x;
        if (catEye > 0.001f) {
            float2 q = p + field * catEye;
            m *= 1.0f - smoothstep(1.0f - soft, 1.0f + soft, length(q) - 0.06f);
        }
        return m;
    }

    // 4. Scatter-as-gather: each tap asks "does that pixel's bokeh shape land on me?"
    kernel void ap_gather(texture2d<float, access::sample> l0 [[texture(0)]],
                          texture2d<float, access::sample> l1 [[texture(1)]],
                          texture2d<float, access::sample> l2 [[texture(2)]],
                          texture2d<float, access::sample> tiles [[texture(3)]],
                          texture2d<float, access::sample> mask [[texture(4)]],
                          texture2d<float, access::write> out [[texture(5)]],
                          constant ApertureUniforms& u [[buffer(0)]],
                          constant uint& rowOffset [[buffer(1)]],
                          uint2 tid [[thread_position_in_grid]]) {
        uint2 gid = uint2(tid.x, tid.y + rowOffset);
        if (float(gid.y) >= u.halfH) { return; }
        float2 size = float2(u.halfW, u.halfH);
        float2 pos = float2(float(gid.x), float(gid.y)) + 0.5f;
        float4 centre = l0.sample(linS, pos / size, level(0.0f));
        float cp = centre.w;
        float fgReach = tiles.sample(linS, pos / size, level(0.0f)).x;
        float R = max(fabs(cp), fgReach);
        if (R < 0.75f) {
            out.write(float4(centre.xyz, 0.0f), gid);
            return;
        }
        R = R + 0.5f;

        // Do not waste taps on tiny radii
        float n = clamp(R * R * 3.2f, 24.0f, u.taps);
        int count = int(n);
        float spacing = R * sqrt(3.14159265f / n);
        float lod = log2(max(spacing, 1.0f));
        float tapArea = 3.14159265f * R * R / n;

        float2 toIso = float2(u.aspect, 1.0f) * (2.0f / length(float2(u.aspect, 1.0f)));
        float3 backSum = float3(0.0f);
        float backW = 0.0f;
        float3 foreSum = float3(0.0f);
        float foreW = 0.0f;
        float pIsFore = smoothstep(0.75f, 2.0f, -cp);

        for (int i = 0; i < count; ++i) {
            float rad = R * sqrt((float(i) + 0.5f) / n);
            float ang = float(i) * 2.39996323f;
            float2 o = float2(cos(ang), sin(ang)) * rad;
            float2 uv = (pos + o) / size;
            if (uv.x < 0.0f || uv.y < 0.0f || uv.x > 1.0f || uv.y > 1.0f) { continue; }
            float4 s = lod < 0.5f ? l0.sample(linS, uv, level(0.0f))
                     : (lod < 1.5f ? l1.sample(linS, uv, level(0.0f)) : l2.sample(linS, uv, level(0.0f)));
            float cq = s.w;
            float isFore = smoothstep(0.75f, 2.0f, -cq);
            float2 field = (uv - 0.5f) * toIso;

            if (isFore > 0.0f) {
                float rq = max(-cq, 1.0f);
                float m = ap_sprite(mask, -o / rq, field, u.catEye, 1.0f / rq);
                float w = isFore * m * tapArea / (3.14159265f * rq * rq * u.maskMean);
                foreSum += s.xyz * w;
                foreW += w;
            }
            if (isFore < 1.0f) {
                // Things behind p may only blur as far as p itself does, so backgrounds never leak onto a sharp subject
                float rq = max(cq, 0.0f);
                rq = cq > cp ? min(rq, max(cp, 0.0f)) : rq;
                float w = 0.0f;
                if (rq > 0.6f) {
                    float m = ap_sprite(mask, -o / rq, field, u.catEye, 1.0f / rq);
                    w = m * tapArea / (3.14159265f * rq * rq);
                }
                // Behind a blurred foreground the true background is hidden: fill it from whatever is visible nearby
                w = max(w, pIsFore * 0.02f);
                w *= 1.0f - isFore;
                backSum += s.xyz * w;
                backW += w;
            }
        }

        // Own pixel only matters for tiny radii; inside a large disc the taps already cover it
        float own = (1.0f - pIsFore) * (1.0f - smoothstep(2.0f, 5.0f, cp)) / (3.14159265f * max(cp * cp, 1.0f));
        backSum += centre.xyz * own;
        backW += own;
        float3 back = backW > 1e-5f ? backSum / backW : centre.xyz;
        float3 fore = foreW > 1e-5f ? foreSum / foreW : centre.xyz;
        float cover = clamp(foreW * 1.06f, 0.0f, 1.0f);
        if (backW <= 1e-5f) { cover = 1.0f; }
        float3 c = mix(back, fore, cover);
        float alpha = max(smoothstep(0.7f, 2.2f, fabs(cp)), cover);
        out.write(float4(c, alpha), gid);
    }

    // 5a. Input for ApertureLightMap.detect: brightest sample and mean luma of every cell
    kernel void ap_probe(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d<float, access::write> out [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
        float2 size = float2(float(out.get_width()), float(out.get_height()));
        float3 best = float3(0.0f);
        float bestY = -1.0f;
        float mean = 0.0f;
        for (int j = 0; j < 4; ++j) {
            for (int i = 0; i < 4; ++i) {
                float2 uv = (float2(float(gid.x), float(gid.y)) + (float2(float(i), float(j)) + 0.5f) * 0.25f) / size;
                float3 c = src.sample(linS, uv, level(0.0f)).xyz;
                float y = ap_luma(c);
                mean += y;
                if (y > bestY) { bestY = y; best = c; }
            }
        }
        out.write(float4(best, mean / 16.0f), gid);
    }

    // 5b. Streak source: only pixels belonging to detected lights
    kernel void ap_bright(texture2d<float, access::sample> src [[texture(0)]],
                          texture2d<float, access::sample> lights [[texture(1)]],
                          texture2d<float, access::write> out [[texture(2)]],
                          uint2 gid [[thread_position_in_grid]]) {
        float2 size = float2(float(out.get_width()), float(out.get_height()));
        float2 p = float2(float(gid.x), float(gid.y));
        float light = lights.sample(linS, (p + 0.5f) / size, level(0.0f)).x;
        float3 acc = float3(0.0f);
        if (light > 0.004f) {
            for (int j = 0; j < 3; ++j) {
                for (int i = 0; i < 3; ++i) {
                    float2 q = (p + (float2(float(i), float(j)) + 0.5f) / 3.0f) / size;
                    float3 c = src.sample(linS, q, level(0.0f)).xyz;
                    acc += ap_toLinear(c) * smoothstep(0.80f, 0.97f, ap_max3(c));
                }
            }
        }
        out.write(float4(acc * (light / 9.0f), 1.0f), gid);
    }

    // 6. Kawase directional streak; reach grows 4x per pass. Red diffracts slightly farther than blue.
    kernel void ap_streak(texture2d<float, access::sample> src [[texture(0)]],
                          texture2d<float, access::read> accum [[texture(1)]],
                          texture2d<float, access::write> out [[texture(2)]],
                          constant StreakUniforms& k [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        float2 size = float2(float(out.get_width()), float(out.get_height()));
        float2 p = float2(float(gid.x), float(gid.y)) + 0.5f;
        float2 dir = float2(k.dirX, k.dirY);
        float3 sum = float3(0.0f);
        for (int i = 0; i < 4; ++i) {
            float d = float(i) * k.stride;
            float w = pow(k.falloff, d);
            // Past the frame there is no light; clamping would smear an edge pixel into a wedge
            float2 q = p - dir * d;
            if (q.x < 0.0f || q.y < 0.0f || q.x > size.x || q.y > size.y) { break; }
            float2 r = (p - dir * d * 1.06f) / size;
            float2 g = (p - dir * d) / size;
            float2 b = (p - dir * d * 0.94f) / size;
            sum += w * float3(src.sample(linS, r, level(0.0f)).x,
                              src.sample(linS, g, level(0.0f)).y,
                              src.sample(linS, b, level(0.0f)).z);
        }
        sum = sum * k.gain;
        if (k.addAccum > 0.5f) { sum += accum.read(gid).xyz; }
        out.write(float4(sum, 1.0f), gid);
    }

    static inline float ap_hash(float2 p) {
        float3 q = fract(float3(p.x, p.y, p.x) * 0.1031f);
        q += dot(q, float3(q.y, q.z, q.x) + 33.33f);
        return fract((q.x + q.y) * q.z);
    }

    // 7. Full-res composite: sharp original, blurred layer, matched grain, sunstars
    kernel void ap_composite(texture2d<float, access::sample> src [[texture(0)]],
                             texture2d<float, access::sample> blurred [[texture(1)]],
                             texture2d<float, access::sample> stars [[texture(2)]],
                             texture2d<float, access::write> out [[texture(3)]],
                             constant ApertureUniforms& u [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        float2 size = float2(float(out.get_width()), float(out.get_height()));
        float2 uv = (float2(float(gid.x), float(gid.y)) + 0.5f) / size;
        float3 g = src.read(gid).xyz;
        if (u.hasBokeh > 0.5f) {
            float4 b = blurred.sample(linS, uv, level(0.0f));
            float a = clamp(b.w, 0.0f, 1.0f);
            if (a > 0.002f) {
                float3 sharp = ap_expand(ap_toLinear(g), u.highlight);
                float3 c = ap_toGamma(min(ap_compress(mix(sharp, b.xyz, a), u.highlight), float3(1.0f)));
                if (u.grain > 0.0f) {
                    float2 q = float2(float(gid.x), float(gid.y)) + u.seed;
                    float n = ap_hash(q) + ap_hash(q + 71.7f) + ap_hash(q + 153.1f) - 1.5f;
                    float y = ap_luma(c);
                    c += n * 2.0f * u.grain * a * (0.35f + 0.65f * (1.0f - y)) * smoothstep(0.0f, 0.06f, y);
                }
                g = c;
            }
        }
        if (u.rayStrength > 0.0f) {
            float3 s = stars.sample(linS, uv, level(0.0f)).xyz * u.rayStrength;
            if (ap_max3(s) > 0.0005f) {
                float3 lin = min(ap_toLinear(g), float3(1.0f));
                g = ap_toGamma(1.0f - (1.0f - lin) * exp(-s));
            }
        }
        out.write(float4(g, 1.0f), gid);
    }
    """
}
