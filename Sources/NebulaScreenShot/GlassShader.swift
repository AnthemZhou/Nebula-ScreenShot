// SPDX-License-Identifier: GPL-3.0-only
// Optical functions below are adapted under MIT from Liquid Glass Engineering
// (Rokas Rudzianskas), Glass HQ and Liquid Glass UI (Bilal Abdullah Gürşen).
// See THIRD_PARTY_NOTICES.md for the source and license of each adaptation.
enum GlassShader {
    static let source = #"""
// Units are points, y down. Source colors are sRGB and output is premultiplied.
#include <metal_stdlib>
using namespace metal;

constant float3 LG_LUMA = float3(0.213, 0.715, 0.072);
inline float lgSat(float x) { return clamp(x, 0.0, 1.0); }

// Circular rounded rectangle, with the normal and distance evaluated together.
// The bevel ends before the normal can flip at a corner's medial axis.
inline float3 glassField(float2 p, float2 size, float radius) {
    float2 q = abs(p) - (size * 0.5 - radius);
    float2 arc = max(q, 0.0);
    float r = length(arc);
    float2 n = r > 0.0001 ? arc / r : (q.x > q.y ? float2(1, 0) : float2(0, 1));
    return float3(r + min(max(q.x, q.y), 0.0) - radius, n * sign(p));
}

inline float3 lgClearTone(float3 v, float dark, float nested) {
    float lift = mix(0.18, 0.15, dark);
    float rolloff = mix(0.0, 0.2, dark);
    float3 inv = 1.0 - v;
    float3 tone = v + lift * inv * inv * inv - rolloff * v * v * v;
    float3 veil = mix(0.78 * v + 0.26, 0.38 * v + 0.2, dark);
    float weight = mix(0.06, 0.14, dark);
    float3 layerLight = dark * nested * 0.08 * inv;
    return clamp((1.0 - weight) * tone + weight * veil + layerLight, 0.0, 1.0);
}

struct NebulaGlassUniforms {
    float4 viewport; // size in points, backing scale, shade opacity
    float4 canvas;   // toolbar origin in canvas, canvas size
    float4 crop;
    float4 row;
    float4 hint;
    float4 radii;    // row, hint, crop, refraction multiplier
};
struct NebulaGlassVertex { float4 position [[position]]; float2 uv; };

vertex NebulaGlassVertex nebulaGlassVertex(uint id [[vertex_id]]) {
    const float2 vertices[6] = {float2(-1, 1), float2(-1, -1), float2(1, 1),
                               float2(1, 1), float2(-1, -1), float2(1, -1)};
    float2 p = vertices[id];
    return {float4(p, 0, 1), float2((p.x + 1) * 0.5, (1 - p.y) * 0.5)};
}

// Match the frozen canvas shade, including when a short screen places the
// toolbar over the crop. Sampling is from the existing capture, never the screen.
inline float3 nebulaBackdrop(texture2d<float> image, float2 p,
                             constant NebulaGlassUniforms &u) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float3 rgb = image.sample(linearSampler, p / u.canvas.zw).rgb;
    float2 q = abs(p - u.crop.xy - u.crop.zw * 0.5) - (u.crop.zw * 0.5 - u.radii.z);
    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - u.radii.z;
    float outside = smoothstep(-0.5 / u.viewport.z, 0.5 / u.viewport.z, d);
    return rgb * (1.0 - u.viewport.w * outside);
}

// The bevel reads a tighter patch than the face. Bias the red/blue weights
// of the same nine samples along the normal for slight edge dispersion, so
// monochrome pixels stay neutral and the center never gets a color fringe.
inline float3 frostedGlass(texture2d<float> image, float2 q, float2 n, float bend,
                           constant NebulaGlassUniforms &u) {
    float blur = mix(2.35, 0.9, bend);
    // Keep the blur grid fixed across the face. Rotating a sparse kernel
    // with the corner normal would show a seam where it meets the face.
    float2 a = float2(blur, 0), b = float2(0, blur);
    float3 right = nebulaBackdrop(image, q + a, u) * 0.12
                + (nebulaBackdrop(image, q + a + b, u) + nebulaBackdrop(image, q + a - b, u)) * 0.08;
    float3 left = nebulaBackdrop(image, q - a, u) * 0.12
               + (nebulaBackdrop(image, q - a + b, u) + nebulaBackdrop(image, q - a - b, u)) * 0.08;
    float3 bottom = nebulaBackdrop(image, q + b, u);
    float3 top = nebulaBackdrop(image, q - b, u);
    float3 middle = nebulaBackdrop(image, q, u) * 0.20 + (bottom + top) * 0.12;
    float3 gradient = (right - left) * n.x + (bottom - top) * (0.28 * n.y);
    return middle + right + left + gradient * float3(0.32, 0.0, -0.32) * bend;
}

fragment float4 nebulaGlassFragment(NebulaGlassVertex v [[stage_in]],
                                    texture2d<float> image [[texture(0)]],
                                    constant NebulaGlassUniforms &u [[buffer(0)]]) {
    float2 p = v.uv * u.viewport.xy;
    bool inRow = p.y <= u.row.y + u.row.w + 1.0;
    float4 rect = inRow ? u.row : u.hint;
    float radius = inRow ? u.radii.x : u.radii.y;
    float2 size = rect.zw;
    float2 local = p - rect.xy - size * 0.5;
    radius = min(radius, min(size.x, size.y) * 0.5);
    float3 field = glassField(local, size, radius);
    float pixel = 1.0 / u.viewport.z;
    float cover = lgSat(0.5 - field.x / pixel);
    if (cover <= 0.0) return float4(0);

    // Scale the convex lens to each row. All optics stay inside its silhouette.
    float2 n = field.yz;
    float d = max(0.0, -field.x);
    float bevel = max(pixel, min(radius, size.y * 0.36));
    float x = lgSat(d / bevel);
    float bend = 1.0 - sqrt(x * (2.0 - x));
    float2 at = u.canvas.xy + p;
    float2 q = at - n * (bend * bevel * 1.38 * u.radii.w);
    float3 src = frostedGlass(image, q, n, bend * lgSat(u.radii.w), u);

    // Charcoal tint with a soft shoulder on bright windows, even when the
    // toolbar has to sit inside an undimmed crop. Open up the curved rim.
    float3 tone = lgClearTone(src, 1.0, 0.0);
    float lum = dot(tone, LG_LUMA);
    float transmission = 0.46 / (1.0 + 0.94 * lum);
    float3 glass = float3(0.027, 0.030, 0.038)
                 + (lum + (tone - lum) * 1.34) * (transmission + 0.25 * bend);

    // Liquid Glass UI's curved height profile, with an analytic normal.
    // A broad soft reflection sits behind a fine, directional specular line.
    // Use a diagonal key and a weaker counter-light so both ends have depth.
    float t = pow(x, 1.0 / 1.4);
    float height = sqrt(t * (2.0 - t));
    float slope = 0.74 * (1.0 - t) * t / max(x * height, 0.0001);
    float facing = x > 0.0 ? rsqrt(1.0 + slope * slope) : 0.0;
    float fresnel = pow(1.0 - facing, 3.0);
    float key = dot(n, float2(-0.78, -0.62578));
    float shine = key * key * (key > 0.0 ? 1.0 : 0.76);
    float side = n.x * n.x;
    float line = 1.0 - smoothstep(0.18, 1.24 + 0.22 * pixel, d);
    float along = local.x / max(size.x * 0.5, 1.0);
    float pool = 0.5 + 0.5 * along * n.y;
    float intensity = 0.62 + 0.38 * pool;
    float channel = (x - 0.39) / 0.23;
    glass *= 1.0 - 0.24 * exp(-channel * channel);
    float3 light = mix(float3(1.0, 0.956, 0.91), float3(0.94, 0.975, 1.0), 0.5 - 0.5 * n.y);
    float reflection = (0.038 + 0.15 * shine + 0.24 * side) * (1.0 - height);
    reflection += (0.055 + 0.56 * shine + 0.055 * side) * line * intensity + 0.09 * fresnel;
    // A narrow reflection of nearby colors rolls around both ends. It uses
    // the frozen backdrop, never toolbar content, and vanishes on a flat field.
    if (x < 0.65) {
        float reach = 1.0 - smoothstep(0.0, 0.65, x);
        float2 look = at + n * (d + reach * bevel * 1.25);
        float2 tangent = float2(-n.y, n.x) * 2.5;
        float3 seen = 0.5 * nebulaBackdrop(image, look, u)
                    + 0.25 * (nebulaBackdrop(image, look + tangent, u)
                            + nebulaBackdrop(image, look - tangent, u));
        glass += (seen - src) * (0.26 * reach * (0.4 + 0.6 * side));
    }
    glass += light * reflection;
    glass += float3(1.0, 0.92, 0.84) * (0.044 * max(n.y, 0.0) * bend);
    return float4(saturate(glass) * cover, cover);
}
"""#
}
