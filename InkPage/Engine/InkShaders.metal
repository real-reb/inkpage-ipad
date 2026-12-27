#include <metal_stdlib>
using namespace metal;
struct InkVertex { float4 xyuv; float4 shape; };
struct Uniforms { float4 transform; float4 color; float4 style; };
struct Raster { float4 position [[position]]; float2 uv; float4 shape; float2 page; };
vertex Raster inkVertex(uint i [[vertex_id]], device const InkVertex *v [[buffer(0)]],
                        constant Uniforms &u [[buffer(1)]]) {
    float2 p = v[i].xyuv.xy;
    return {float4(p*u.transform.xy + u.transform.zw, 0, 1), v[i].xyuv.zw, v[i].shape, p};
}
static inline float sdUnevenCapsuleExact(float2 p, float h, float r1, float r2) {
    if (h < 0.0005f) { return length(p) - max(r1, r2); }
    float b = (r1 - r2) / h;
    if (abs(b) >= 0.985f) {
        return min(length(p) - r1, length(p - float2(h, 0.0f)) - r2);
    }
    float2 q = float2(abs(p.y), p.x);
    float a = sqrt(max(1.0f - b * b, 0.0f));
    float k = dot(q, float2(-b, a));
    if (k < 0.0f) return length(q) - r1;
    if (k > a * h) return length(q - float2(0.0f, h)) - r2;
    return dot(q, float2(a, b)) - r1;
}

fragment float4 inkFragment(Raster in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
    // Exact uneven-capsule SDF + Euclidean L2 screen-space pixel width so live Metal strokes match
    // CoreGraphics static CGPath coverage 1:1 with zero L1 outer-edge bloat or shrink on pen lift.
    float d = sdUnevenCapsuleExact(in.uv, in.shape.x, in.shape.y, in.shape.z);
    float px = max(length(float2(dfdx(d), dfdy(d))), 0.00001f);
    float a = smoothstep(0.75f * px, -0.75f * px, d);
    if (a <= 0.001f) { discard_fragment(); }
    if (u.style.x > 0.5f) {
        float2 cell = floor(in.page*float2(3,7));
        float grain = fract(sin(dot(cell,float2(12.9898f,78.233f)))*43758.54f);
        a *= 1.0f-0.13f*grain;
    }
    return float4(u.color.rgb*a,a);
}

static inline float sdUnevenCapsuleLaser(float2 p, float h, float r1, float r2) {
    if (h < 0.0001f) { return length(p) - max(r1, r2); }
    float b = (r1 - r2) / h;
    if (abs(b) >= 0.999f) {
        return min(length(p) - r1, length(p - float2(h, 0.0f)) - r2);
    }
    float2 q = float2(abs(p.y), p.x);
    float a = sqrt(max(1.0f - b * b, 0.0f));
    float k = dot(q, float2(-b, a));
    if (k < 0.0f) return length(q) - r1;
    if (k > a * h) return length(q - float2(0.0f, h)) - r2;
    return dot(q, float2(a, b)) - r1;
}

// Single-pass analytic SDF laser bloom (GoodNotes-style wide Gaussian halo + neon rim + 0.35x pure white core).
// Strictly monotonically non-increasing in distance d across all 4 premultiplied channels so .max blending
// yields an exact min(d) SDF union across adjacent capsules and stroke self-intersections with zero offscreen blur.
fragment float4 laserFragment(Raster in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
    float r = max(mix(in.shape.y, in.shape.z, clamp(in.uv.x / max(in.shape.x, 0.0001f), 0.0f, 1.0f)), 0.0001f);
    float signedD = sdUnevenCapsuleLaser(in.uv, in.shape.x, in.shape.y, in.shape.z);
    float dist = signedD + r; // distance from centerline (>= 0)
    float dNorm = dist / r;

    // Wide airy outer bloom + tight inner luminous aura
    float wide = exp(-0.34f * pow(max(0.0f, dNorm - 0.65f), 1.85f)) * 0.46f;
    float near = exp(-1.55f * pow(max(0.0f, dNorm - 0.85f), 2.0f)) * 0.50f;
    float cutoff = 1.0f - smoothstep(2.8f, 4.1f, dNorm);
    float bloomA = clamp((wide + near) * cutoff, 0.0f, 0.92f);

    // Saturated neon rim
    float rimMask = 1.0f - smoothstep(0.88f, 1.12f, dNorm);
    float rimA = max(bloomA, rimMask * 0.97f);

    // Tight pure-white hot core (0.35x rim radius)
    float coreMask = 1.0f - smoothstep(0.25f, 0.42f, dNorm);
    float outA = max(rimA, coreMask * 0.99f);
    float3 rimRGB = u.color.rgb * rimA;
    float3 outRGB = mix(rimRGB, float3(1.0f, 1.0f, 1.0f) * outA, coreMask);
    return float4(outRGB, outA);
}
