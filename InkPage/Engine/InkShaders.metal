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
fragment float4 inkFragment(Raster in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
    float x = clamp(in.uv.x, 0.0f, in.shape.x);
    float radius = mix(in.shape.y,in.shape.z,x/max(in.shape.x,0.0001f));
    float d = length(in.uv-float2(x,0))-radius;
    float a = saturate(0.5f-d/max(fwidth(d),0.00001f));
    if (u.style.x > 0.5f) {
        float2 cell = floor(in.page*float2(3,7));
        float grain = fract(sin(dot(cell,float2(12.9898f,78.233f)))*43758.54f);
        a *= 1.0f-0.13f*grain;
    }
    return float4(u.color.rgb*a,a);
}
