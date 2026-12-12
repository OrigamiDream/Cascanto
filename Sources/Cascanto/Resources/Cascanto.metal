#include <metal_stdlib>
using namespace metal;
struct Item { float4 rect, color, edge, params; };
struct View { float2 size; float strike; float split; };
struct Varying {
    float4 position [[position]];
    float2 uv;
    float2 size [[flat]];
    float4 color [[flat]], edge [[flat]], params [[flat]];
};

vertex Varying trailVertex(uint v [[vertex_id]], uint i [[instance_id]],
                           const device Item* items [[buffer(0)]], constant View& view [[buffer(1)]]) {
    float2 uv = float2(v & 1, v >> 1);
    Item b = items[i];
    float2 xy = (b.rect.xy + uv * b.rect.zw) / view.size;
    return {float4(xy * float2(2,-2) + float2(-1,1),0,1),uv,b.rect.zw,b.color,b.edge,b.params};
}

float hash21(float2 p) {
    float3 a = fract(p.xyx * float3(0.1031,0.1030,0.0973));
    a += dot(a,a.yzx+33.33);
    return fract((a.x+a.y)*a.z);
}
float noise(float2 p) {
    float2 i = floor(p), f=fract(p); f=f*f*(3-2*f);
    return mix(mix(hash21(i),hash21(i+float2(1,0)),f.x),
               mix(hash21(i+float2(0,1)),hash21(i+1),f.x),f.y);
}
fragment float4 trailFragment(Varying in [[stage_in]], constant View& view [[buffer(1)]],
                             texture2d<float> paper [[texture(0)]], texture2d<float> masks [[texture(1)]]) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv=in.uv, size=in.size;
    float2 p=(uv-0.5)*2.0;
    float4 c=in.color;
    int kind=int(in.params.x);
    float amp=in.params.y;
    if(kind==0) return float4(c.rgb*c.a,c.a);
    if(kind==1) return float4(paper.sample(linearSampler,uv));
    if(kind==2) {
        float m = 1 - masks.sample(linearSampler, in.edge.xy + uv * in.edge.zw).r;
        float2 at = in.position.xy / float2(view.size.x, view.split);
        float3 printed = paper.sample(linearSampler, at).rgb;
        // After blending this replaces just the glyph ink: printed + m * (highlight - ink).
        // Painting the mask over black a second time would darken antialiased edges.
        return float4(m * (printed + c.rgb - amp), m);
    }
    if(in.position.y < view.split) discard_fragment();
    if(kind==3) {
        float y = pow(uv.y,3.0);
        return float4(c.rgb+y*float3(0.011,0.008,0.017),1);
    }
    if(kind==4 || kind==5) {
        if(in.position.y > view.strike+0.5) discard_fragment();
        float2 halfSize=size*0.5;
        float2 d = min(uv,1-uv)*size;
        // Continuous superelliptic corners, capped by the smaller dimension
        // even for staccato bars. Shading never changes the silhouette.
        float corner = min(halfSize.x,halfSize.y)*in.params.w;
        float2 v = max(corner-d,0.0);
        float2 v2 = v*v;
        float dist = min(min(d.x,d.y),corner-sqrt(sqrt(dot(v2,v2))));
        float edge = 1-smoothstep(in.params.z-0.6,in.params.z+0.6,dist);
        if(in.params.z==0) edge=0;
        float3 color=c.rgb;
        if(kind==4) {
            float facet = saturate(1.0 - dist/max(1.0,halfSize.x*0.43));
            float gleam = pow(saturate(1-abs(uv.y-0.26+0.12*p.x)*3.3),3.0);
            float bevel = 0.24 + 0.40*uv.x + 0.25*(1-uv.y);
            color *= 0.83+0.24*uv.y+0.14*p.x;
            color += facet*bevel*in.edge.rgb*0.55 + (0.13+facet*0.66)*gleam*in.edge.rgb;
        }
        color=mix(color*amp,in.edge.rgb*(kind==4 ? 0.97 : 1.0),edge);
        float alpha = smoothstep(-0.28,0.72,dist);
        return float4(color*alpha,alpha);
    }
    if(kind==6 || kind==7) {
        bool black=kind==7;
        float side = min(uv.x,1-uv.x)*size.x;
        float base = (1-uv.y)*size.y;
        float lip=black?0.075:0.048;
        float gray=black ? 0.043+0.048*uv.y+0.07*pow(uv.y,5.0) :
                           0.955-0.23*exp(-uv.y*12.0)-0.045*uv.y;
        float3 key=float3(gray,gray,gray+(black?0.018:0.008));
        if(amp>0) key=mix(key,c.rgb*(1.32-0.5*uv.y),black?0.98:0.85);
        if(uv.y>1-lip) key*=black ? 0.40 : 0.74;
        else if(uv.y>1-lip-0.018) key+=black?0.17:0.05;
        if(black) key+=0.075*exp(-side*0.64);
        float mask=smoothstep(0.0,1.4,min(side,base+min(0.0,side-1.8)));
        return float4(mix(float3(0.04),key,mask),1);
    }
    // Additive light uses zero source alpha with premultiplied blending.
    if(kind==8) {
        float2 q=max(abs(p)-in.params.zw,0.0)/max(float2(0.01),1-in.params.zw);
        return float4(c.rgb*exp(-dot(q,q)*4.3)*amp,0);
    }
    if(kind==9) {
        float r=dot(p,p);
        float star=exp(-abs(p.y)*30.0-abs(p.x)*4.0);
        float halo=exp(-r*5.2);
        return float4((c.rgb*(halo+star)*0.86+float3(exp(-r*42.0)*1.65))*amp,0);
    }
    float age=in.params.z, seed=in.params.w;
    float2 q=float2(p.x+0.32*p.y,p.y);
    float wisps=noise(q*float2(3,1.8)+float2(seed,age*2.5));
    float f=noise(q*float2(7,3)+float2(seed*3,age*3.5));
    q.x+=0.38*(wisps-0.5);
    float t=exp(-dot(q,q)*3.4)*smoothstep(0.34,0.92,wisps*0.69+f*0.51);
    return float4(c.rgb*t*amp,0);
}
