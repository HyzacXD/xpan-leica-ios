import Foundation

// MARK: - Authentic Lighting: tone maths (no iOS frameworks, tested by scripts/native_light)
//
// Phone HDR squeezes the light: it lifts shadow areas and pulls bright areas down. This gives those areas back their
// distance from each other. Each pixel gets a gain that depends only on how bright its surroundings are, so texture
// inside an area is neither sharpened nor flattened, and hue and saturation stay as they were. See docs/AUTHENTIC_LIGHTING.md.

/// Layout is shared with the Metal struct of the same name.
struct NativeLightUniforms: Equatable {
    var amount: Float = 0        // how much of the squeezed light range is given back
    var pivot: Float = -2.47     // log2 luminance that keeps its brightness
    var shadowLimit: Float = 2.0 // stops that shadows can approach but never reach
    var lightLimit: Float = 1.2
    var fieldWidth: UInt32 = 1
    var fieldHeight: UInt32 = 1
}

/// Brightness of the surroundings as a small grid of lines: base = a * log2(luminance) + b (fast guided filter).
/// Evaluating the line at full resolution follows edges exactly, which is what prevents halos.
struct NativeLightField {
    var uniforms = NativeLightUniforms()
    var coefficients: [SIMD2<Float>] = []

    static let longEdge = 192
    static let floorLuma: Float = 1.0 / 1024
    private static let edge: Float = 0.25 // (stops²) variation below this counts as texture
    private static let maxAmount: Float = 0.55

    static func gridSize(width: Double, height: Double) -> (width: Int, height: Int) {
        let k = Double(longEdge) / max(width, height, 1)
        return (max(4, Int((width * k).rounded())), max(4, Int((height * k).rounded())))
    }

    /// `rgba`: sRGB bytes, top row first.
    init?(rgba: [UInt8], width w: Int, height h: Int) {
        guard w >= 4, h >= 4, rgba.count >= w * h * 4 else { return nil }
        let table = (0..<256).map { Self.linear(Float($0) / 255) }
        var luma = [Float](repeating: 0, count: w * h)
        for i in 0..<w * h {
            let y = 0.2126 * table[Int(rgba[i * 4])] + 0.7152 * table[Int(rgba[i * 4 + 1])] + 0.0722 * table[Int(rgba[i * 4 + 2])]
            luma[i] = log2(max(y, Self.floorLuma))
        }
        let r = max(2, max(w, h) / 12)
        let mean = Self.box(luma, w, h, r)
        let square = Self.box(luma.map { $0 * $0 }, w, h, r)
        var a = [Float](repeating: 0, count: w * h), b = a
        for i in 0..<w * h {
            let v = max(0, square[i] - mean[i] * mean[i])
            a[i] = v / (v + Self.edge)
            b[i] = mean[i] * (1 - a[i])
        }
        a = Self.box(a, w, h, r)
        b = Self.box(b, w, h, r)
        coefficients = zip(a, b).map { SIMD2($0, $1) }

        // Mean and spread instead of percentiles: they move smoothly, so the viewfinder does not flicker
        var sum = 0.0, sum2 = 0.0
        for i in 0..<w * h {
            let base = Double(a[i] * luma[i] + b[i])
            sum += base
            sum2 += base * base
        }
        let n = Double(w * h), avg = sum / n
        uniforms.amount = Self.amount(spread: Float(max(0, sum2 / n - avg * avg).squareRoot()))
        uniforms.pivot = Self.pivot(mean: Float(avg))
        uniforms.fieldWidth = UInt32(w)
        uniforms.fieldHeight = UInt32(h)
    }

    /// A picture that already has a wide range of light (hard sun, RAW, global tone mapping) needs little help.
    static func amount(spread: Float) -> Float {
        let t = max(0, min(1, (spread - 1.2) / 1.4))
        return maxAmount * (1 - 0.8 * t * t * (3 - 2 * t))
    }

    /// The average keeps its brightness, leaning slightly to middle grey: night stays night and snow stays bright.
    static func pivot(mean: Float) -> Float { mean + max(-0.3, min(0.3, (log2(Float(0.18)) - mean) * 0.25)) }

    static func linear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }

    /// Box mean whose window shrinks at the borders.
    static func box(_ src: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
        var mid = [Float](repeating: 0, count: w * h), out = mid
        func run(_ input: [Float], _ output: inout [Float], count: Int, length: Int, step: Int, stride: Int) {
            for line in 0..<count {
                let o = line * stride
                var sum: Double = 0
                for i in 0..<min(r, length) { sum += Double(input[o + i * step]) }
                for i in 0..<length {
                    if i + r < length { sum += Double(input[o + (i + r) * step]) }
                    if i - r - 1 >= 0 { sum -= Double(input[o + (i - r - 1) * step]) }
                    output[o + i * step] = Float(sum / Double(min(length - 1, i + r) - max(0, i - r) + 1))
                }
            }
        }
        run(src, &mid, count: h, length: w, step: 1, stride: w)
        run(mid, &out, count: w, length: h, step: w, stride: 1)
        return out
    }
}

enum NativeLightShader {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct NativeLightUniforms {
        float amount;
        float pivot;
        float shadowLimit;
        float lightLimit;
        uint fieldWidth;
        uint fieldHeight;
    };

    inline float nl_to_linear(float v) {
        v = max(v, 0.0f);
        return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f);
    }
    inline float nl_to_srgb(float v) {
        v = max(v, 0.0f);
        return v <= 0.0031308f ? v * 12.92f : 1.055f * pow(v, 1.0f / 2.4f) - 0.055f;
    }

    kernel void native_light(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant NativeLightUniforms &u [[buffer(0)]],
        device const float2 *field [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        float4 px = inTex.read(gid);
        float3 lin = float3(nl_to_linear(px.x), nl_to_linear(px.y), nl_to_linear(px.z));
        float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
        float luma = min(dot(lin, weights), 1.0f);

        // Brightness of the surroundings, following edges
        int fw = int(u.fieldWidth);
        int fh = int(u.fieldHeight);
        float fx = clamp((float(gid.x) + 0.5f) / float(outTex.get_width()) * float(fw) - 0.5f, 0.0f, float(fw - 1));
        float fy = clamp((float(gid.y) + 0.5f) / float(outTex.get_height()) * float(fh) - 0.5f, 0.0f, float(fh - 1));
        int x0 = int(fx);
        int y0 = int(fy);
        int x1 = min(x0 + 1, fw - 1);
        int y1 = min(y0 + 1, fh - 1);
        float tx = fx - float(x0);
        float ty = fy - float(y0);
        float2 top = field[y0 * fw + x0] * (1.0f - tx) + field[y0 * fw + x1] * tx;
        float2 bottom = field[y1 * fw + x0] * (1.0f - tx) + field[y1 * fw + x1] * tx;
        float2 ab = top * (1.0f - ty) + bottom * ty;
        float base = ab.x * log2(max(luma, 1.0f / 1024.0f)) + ab.y;

        // Move it away from the pivot, with a soft limit in both directions
        float stops = u.amount * (base - u.pivot);
        float limit = stops < 0.0f ? u.shadowLimit : u.lightLimit;
        stops = stops / (1.0f + fabs(stops) / limit);

        // Exact gain in the shadows, easing off towards white: black and white stay where they are and nothing clips
        float gain = exp(stops * 0.69314718f);
        float ratio = gain / (1.0f + (gain - 1.0f) * luma);
        float3 rgb = lin * ratio;

        // Too bright for the screen: fade towards white instead of clipping one channel, which would shift the hue
        float y = luma * ratio;
        float top3 = max(rgb.x, max(rgb.y, rgb.z));
        if (top3 > 1.0f) {
            rgb = float3(y) + (rgb - float3(y)) * ((1.0f - y) / max(top3 - y, 1e-5f));
        }
        outTex.write(float4(nl_to_srgb(rgb.x), nl_to_srgb(rgb.y), nl_to_srgb(rgb.z), px.w), gid);
    }
    """
}
