import simd

struct Params {
    var vp = matrix_identity_float4x4, sweep = matrix_identity_float4x4
    var point = SIMD4<Float>.zero, wire = SIMD4<Float>.zero
    var effect = SIMD4<Float>.zero, timing = SIMD4<Float>.zero
    var mode = SIMD4<Float>.zero, crop = SIMD4<Float>.zero
    var eye = SIMD4<Float>.zero, spectrum = SIMD4<Float>.zero
    var optics = SIMD4<Float>.zero
    var layers = SIMD4<Float>.zero, gain = SIMD4<Float>.zero, color = SIMD4<Float>.zero
}

// Compiled once with MTLDevice.makeLibrary(source:options:) on each launch.
let metalSource = """
#include <metal_stdlib>
using namespace metal;
struct Sample { float3 position; float time; };
struct Params {
    float4x4 vp, sweep;
    float4 point, wire, effect, timing, mode, crop, eye, spectrum, optics, layers, gain, color;
};
struct Pixel {
    float4 position [[position]];
    float3 bary;
    float3 coord;
    float age;
    float2 scan;
    float depth;
    float size [[point_size]];
};
vertex Pixel geometryVertex(uint id [[vertex_id]], device const Sample* samples [[buffer(0)]],
    device const uint* indices [[buffer(1)]], constant Params& u [[buffer(2)]]) {
    Pixel o;
    bool face = u.mode.x > 0.5 && u.mode.x < 3.5;
    uint index = face ? indices[id] : id;
    Sample s = samples[index];
    float4 p = float4(s.position,1);
    o.position = u.vp*p;
    o.coord = s.position;
    o.depth = o.position.w;
    o.age = u.timing.x-s.time;
    float4 projected = u.sweep*p;
    o.scan = projected.xy/max(0.01f,projected.w);
    o.bary = float3(0);
    o.bary[id%3] = 1;
    o.size = u.point.w * clamp(1.4f/sqrt(max(0.2f,o.depth)),0.65f,1.7f);
    if (u.mode.x==0 && (fract(float(index)*0.618034f) > u.mode.y || !isfinite(s.position.z)))
        o.position = float4(2,2,2,1);
    return o;
}
// Radial metres keep the hue of a fixed object stable when the phone rotates.
float3 spectrumColor(float t) {
    float3 rgb = saturate(abs(fract(t * 0.735f + float3(0, 2.0/3.0, 1.0/3.0))*6-3)-1);
    return mix(rgb, float3(0.81,0.78,1), smoothstep(0.82f,1.0f,t));
}
float3 tint(Pixel i,constant Params& u, float3 base) {
    if (i.depth > u.effect.x) discard_fragment();
    float bright = u.effect.y*(u.mode.z==0 ? u.gain.x : u.gain.y);
    if (u.mode.z==2) {
        float t = i.age*u.timing.y;
        float2 xy = clamp(i.scan,-1.0f,1.0f);
        float threshold = 0;
        if (u.timing.z==1) threshold = length(xy)*0.7;
        if (u.timing.z==2) threshold = xy.x*0.5+0.5;
        if (u.timing.z==3) threshold = -xy.y*0.5+0.5;
        if (u.timing.z==4) threshold = atan2(xy.y,xy.x)*0.159155+0.5;
        if (t<threshold*0.45) discard_fragment();
        float fresh = saturate(1-(t-threshold*0.45)*1.6)*u.gain.w;
        base = mix(base,float3(0.9,1,0.95),fresh);
        bright *= 0.64+0.8*fresh;
    }
    if (u.spectrum.y > 0) {
        float radius = distance(i.coord,u.eye.xyz);
        float t = saturate((radius-u.spectrum.x)/max(0.01f,u.spectrum.y-u.spectrum.x));
        base = spectrumColor(t);
        bright *= (1+u.color.z*0.38f*(1-smoothstep(0.0f,0.27f,t))) *
                  (1-u.color.w*smoothstep(0.15f,1.0f,t));
    } else if (u.mode.z!=3) {
        bright *= 1.0-u.color.w*smoothstep(0.3f,u.effect.x,i.depth);
        base = mix(base,float3(1,0.8,0.28),u.color.z*(1-smoothstep(0.32f,0.60f,i.depth)));
    }
    float luma = dot(base,float3(0.213,0.715,0.072));
    return mix(float3(luma),base,u.color.x)*bright;
}
// This is a material on measured faces only. World-space lines stay aligned
// across scans and across right-angle folds. Attenuate subpixel intervals.
float gridInk(float2 uv, float thickness, float glow) {
    float3 q = float3(uv,uv.x+uv.y);
    float3 width = max(fwidth(q),float3(0.00001));
    float3 d = abs(fract(q+0.5f)-0.5f)/width;
    float3 ink = 1-smoothstep(float3(thickness*0.18f),float3(thickness*0.58f+0.52f),d);
    ink = (ink+exp2(-d*1.15f)*glow)*(1-smoothstep(0.18f,0.52f,width));
    return max(ink.x,max(ink.y,ink.z));
}
fragment float4 meshFragment(Pixel i [[stage_in]], constant Params& u [[buffer(2)]]) {
    float3 w = i.bary/max(fwidth(i.bary),float3(0.00001));
    float edge = min(w.x,min(w.y,w.z));
    float thickness = u.wire.w*mix(1.0f,0.55f,saturate(i.depth/5.0f));
    float ink = 1-smoothstep(thickness*0.22f,thickness*0.65f+0.52f,edge);
    float halo = exp2(-edge*0.95f)*u.effect.z;
    float3 n = normalize(cross(dfdx(i.coord),dfdy(i.coord)));
    float lines = ink+halo;
    if (u.spectrum.z > 0 && u.mode.x != 2) {
        float3 q = i.coord / max(0.001f,u.spectrum.w);
        float3 axes = n*n;
        axes *= axes;
        axes /= max(0.00001f,axes.x+axes.y+axes.z);
        float3 lattice = float3(gridInk(q.zy,thickness,u.effect.z),
                                gridInk(q.xz,thickness,u.effect.z),
                                gridInk(q.xy,thickness,u.effect.z));
        lines = mix(lines,dot(axes,lattice),u.spectrum.z);
    }
    float shade = 0.14+0.59*abs(dot(n,float3(0.37,0.78,0.50)));
    float3 col = tint(i,u,u.wire.rgb);
    float lum = u.mode.x==2 ? shade : lines+(u.mode.x==3 ? shade*0.29 : 0);
    // Store premultiplied color plus actual ink coverage. Interior pixels
    // still occlude surfaces behind them but do not paint over the camera.
    return float4(col*lum, u.mode.x==2 ? 1.0f : saturate(lum));
}
fragment float4 dotFragment(Pixel i [[stage_in]], constant Params& u [[buffer(2)]],float2 uv [[point_coord]]) {
    float r = length(uv-0.5)*2;
    if (r>1) discard_fragment();
    float3 col = tint(i,u,u.point.rgb);
    float alpha = 1-smoothstep(0.55f,1.0f,r);
    return float4(col*(1+u.effect.z*(1-r))*alpha,alpha);
}
struct Film { float4 position [[position]]; float2 uv; };
vertex Film filmVertex(uint id [[vertex_id]],constant Params& u [[buffer(2)]]) {
    float2 p = float2(id==1?3:-1,id==2?3:-1);
    float2 xy = float2(u.crop.x*p.x+u.crop.y*p.y,u.crop.z*p.x+u.crop.w*p.y);
    return {float4(p,1,1), xy*float2(0.5,-0.5)+0.5};
}
fragment float4 filmFragment(Film i [[stage_in]],constant Params& u [[buffer(2)]],
                texture2d<float> yTex [[texture(0)]], texture2d<float> cTex [[texture(1)]],
                constant float* radial [[buffer(3)]]) {
    constexpr sampler linearFilter(filter::linear, address::clamp_to_edge);
    float2 uv = i.uv;
    if (u.timing.w > 1) {
        float2 center = u.optics.xy, dims = u.optics.zw;
        float2 p = uv*dims-center;
        float r = saturate(length(p)/length(max(center,dims-center))) * (u.timing.w-1);
        uint j = min(uint(r),uint(u.timing.w)-2);
        float scale = 1 + mix(radial[j],radial[j+1],r-float(j));
        uv = (center+p*scale)/dims;
        if (any(uv < 0) || any(uv > 1)) return float4(0,0,0,1);
    }
    float y = yTex.sample(linearFilter,uv).r;
    float2 c = cTex.sample(linearFilter,uv).rg-0.5;
    return float4((y+float3(1.402*c.y,-0.344*c.x-0.714*c.y,1.772*c.x))*u.effect.w,1);
}
// Render live and accumulated geometry in independent depth buffers.
// A confidence band in metres prevents near-coincident surfaces from
// alternately winning the depth test as real sensor noise changes sign.
vertex Film composeVertex(uint id [[vertex_id]]) {
    float2 xy=float2(id==1?3:-1,id==2?3:-1);
    return {float4(xy,0,1),xy*float2(0.5,-0.5)+0.5};
}
float metres(float z) { return 35.0f / max(0.035f,1000.0f-z*999.965f); }
fragment float4 composeFragment(Film i [[stage_in]],constant Params& u [[buffer(2)]],
                  texture2d<float,access::read> live [[texture(0)]],
                  depth2d<float,access::read> liveZ [[texture(1)]],
                  texture2d<float,access::read> model [[texture(2)]],
                  depth2d<float,access::read> modelZ [[texture(3)]]) {
    uint2 p = min(uint2(i.position.xy),uint2(live.get_width()-1,live.get_height()-1));
    float a = u.layers.x>0 ? liveZ.read(p) : 1.0f;
    float b = u.layers.y>0 ? modelZ.read(p) : 1.0f;
    if (a>=1 && b>=1) discard_fragment();
    float weight = b>=1 ? 0.0f : 1.0f;
    if (a<1 && b<1) {
        float delta = metres(a)-metres(b);
        float band = max(0.001f,u.layers.w);
        // In night vision a measured return supersedes a conflicting
        // historical surface, including a nearer object that has moved.
        float outside = u.gain.z > 0.5f ? 0.0f : step(0.0f,delta);
        weight = mix(u.layers.z,outside,smoothstep(band,2.0f*band,abs(delta)));
    }
    float4 result = live.read(p)*(1-weight)*u.layers.x + model.read(p)*weight*u.layers.y;
    // Premultiplied alpha is composited once, irrespective of mesh overdraw.
    return result*(1-u.effect.w*u.color.y);
}
struct Trace { float4 position [[position]]; float4 color; float size [[point_size]]; };
vertex Trace traceVertex(uint id [[vertex_id]], device const float4* points [[buffer(0)]],constant Params& u [[buffer(2)]]) {
    float4 p = points[id];
    return {u.vp*float4(p.xyz,1), p.w==3 ? float4(0.14,0.85,1,1) : p.w==2 ? float4(0.97,0.99,1,1) : float4(1,0.64,0.11,1), p.w>0 ? 19.0f : 5.0f};
}
fragment float4 traceFragment(Trace i [[stage_in]]) { return i.color; }
"""
