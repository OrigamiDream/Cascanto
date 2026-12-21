#include <metal_stdlib>
using namespace metal;
struct Item { float4 rect, color, edge, params; };
struct View { float2 size; float strike; float split; };
struct Backdrop { float4 videoX, videoY; float videoOpacity, blurRadius, rollOpacity, rollFade; };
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
    float2 xy = b.rect.xy + uv * b.rect.zw;
    if (b.params.x == 11) xy.x += (uv.y - 0.5) * b.rect.w * b.params.z;
    xy /= view.size;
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

// Signed inset from the superelliptic silhouette, shared by the bar and
// its bloom. The same corner cap also works for very short notes.
float barInset(float2 d, float2 halfSize, float rounding) {
    float corner = min(halfSize.x,halfSize.y)*rounding;
    float2 v = max(corner-d,0.0);
    float2 v2 = v*v;
    return min(min(d.x,d.y),corner-sqrt(sqrt(dot(v2,v2))));
}

// Integrate a separable Gaussian over the bar using a smooth approximation
// of the normal CDF. Short notes naturally contribute less light.
float blurredBar(float2 offset, float2 halfBar, float sigma) {
    // Beyond four sigmas the tails are below 8-bit precision. Keep fast tanh finite
    // even for the far end of a sustained, narrow note.
    float4 x = clamp(float4(halfBar-offset,halfBar+offset)/sigma,-4.0,4.0);
    float4 cdf = 0.5+0.5*tanh(0.797885*x*(1.0+0.044715*x*x));
    float2 coverage = cdf.xy+cdf.zw-1.0;
    return coverage.x*coverage.y;
}

// A continuous mip level gives the blur a resolution-independent radius.
// Filter across neighboring texels as well to soften the mip grid on bright bars.
float4 softenedLayer(texture2d<float> layer, float2 uv, float2 size, float radius) {
    constexpr sampler mip(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    if (radius < 0.01) return layer.sample(mip,uv,level(0.0));
    float lod = log2(1.0 + radius);
    float2 step = radius * 0.7 / size;
    float4 c = layer.sample(mip,uv,level(lod)) * 0.25;
    for (int i = -1; i <= 1; i += 2) {
        c += layer.sample(mip,uv+float2(i,0)*step,level(lod)) * 0.125;
        c += layer.sample(mip,uv+float2(0,i)*step,level(lod)) * 0.125;
        c += layer.sample(mip,uv+float2(i,1)*step,level(lod)) * 0.0625;
        c += layer.sample(mip,uv+float2(i,-1)*step,level(lod)) * 0.0625;
    }
    return c;
}

fragment float4 trailFragment(Varying in [[stage_in]], constant View& view [[buffer(1)]],
                             constant Backdrop& bg [[buffer(2)]],
                             texture2d<float> paper [[texture(0)]], texture2d<float> masks [[texture(1)]],
                             texture2d<float> roll [[texture(2)]], texture2d<float> video [[texture(3)]],
                             texture2d<float> scoreEdge [[texture(4)]],
                             texture2d<float> filteredScore [[texture(5)]]) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv=in.uv, size=in.size;
    float2 p=(uv-0.5)*2.0;
    float4 c=in.color;
    int kind=int(in.params.x);
    float amp=in.params.y;
    if(kind==0) return float4(c.rgb*c.a,c.a);
    if(kind==12) {
        // Keep the playhead one width all the way to the divider.
        if (bg.blurRadius > 0) {
            float span = min(view.split * 0.22, view.size.y * 0.095);
            float fade = min(span, bg.blurRadius * 6.0) * bg.rollFade;
            c.a *= smoothstep(0.0, max(1.0,fade), view.split - in.position.y);
        }
        return float4(c.rgb*c.a,c.a);
    }
    if(kind==1) {
        float4 printed = paper.sample(linearSampler,uv);
        if(in.params.z == 0) return printed;
        // Recover antialiased coverage from the engraved page's red channel.
        // Both staves and text share the same paper and ink as the noteheads.
        float coverage = saturate((0.977 - printed.r) / (0.977 - amp));
        return float4(coverage);
    }
    if(kind==2) {
        float m = 1 - masks.sample(linearSampler, in.edge.xy + uv * in.edge.zw).r;
        if(in.params.z != 0) return float4(m * c.rgb, m);
        float2 at = in.position.xy / float2(view.size.x, view.split);
        float3 printed = paper.sample(linearSampler, at).rgb;
        // After blending this replaces just the glyph ink: printed + m * (highlight - ink).
        // Painting the mask over black a second time would darken antialiased edges.
        return float4(m * (printed + c.rgb - amp), m);
    }
    if(kind==3) {
        float y = pow(uv.y,3.0);
        float3 base = c.rgb+y*float3(0.011,0.008,0.017);
        if(bg.videoOpacity > 0) {
            float3 p = float3(uv,1);
            float2 v = float2(dot(bg.videoX.xyz,p), dot(bg.videoY.xyz,p));
            if(all(v >= 0) && all(v <= 1)) base = mix(base,video.sample(linearSampler,v).rgb,bg.videoOpacity);
        }
        if(bg.blurRadius >= 0) {
            float band = min(view.split,view.size.y*0.095);
            float depth = 1-smoothstep(view.split-band,view.split+band*0.45,in.position.y);
            float4 layer = softenedLayer(roll,uv,view.size,depth*bg.blurRadius);
            // Keep motion visible through the glass, with enough contrast for the score.
            float visibility = mix(1.0,bg.rollOpacity,depth) * smoothstep(0.0,1.0,bg.rollFade);
            base = base*(1-layer.a*visibility) + layer.rgb*visibility;

            // Blend in a single fixed-sigma Gaussian at the lower edge.
            // No notation is sampled or painted on the far side of the split.
            float stripHeight = float(scoreEdge.get_height());
            float distance = view.split - in.position.y;
            if (stripHeight > 1 && distance > 0 && distance < stripHeight) {
                float2 edgeUV = float2(uv.x, 1.0 - distance / stripHeight);
                float amount = (1.0 - smoothstep(0.35, 0.92, distance / stripHeight)) * bg.rollFade;
                float4 ink = mix(scoreEdge.sample(linearSampler,edgeUV),
                                 filteredScore.sample(linearSampler,edgeUV),amount);
                ink *= smoothstep(0.0, max(1.0, bg.blurRadius * bg.rollFade), distance);
                base = base*(1-ink.a) + ink.rgb;
            }
        }
        return float4(base,1);
    }
    if(kind==4 || kind==5) {
        if(in.position.y > view.strike+0.5) discard_fragment();
        float2 halfSize=size*0.5;
        float2 d = min(uv,1-uv)*size;
        float dist = barInset(d, halfSize, in.params.w);
        float edge = 1-smoothstep(in.params.z-0.6,in.params.z+0.6,dist);
        if(in.params.z==0) edge=0;
        float3 color=c.rgb;
        if(kind==4) {
            float facet = saturate(1.0 - dist/max(1.0,halfSize.x*0.43));
            // Reflections slide across the facets as the bar falls.
            float band = (in.position.y-view.strike+0.38*in.position.x)/size.x;
            float gleam = pow(0.5+0.5*cos(1.3*band+0.9*p.x+1.45*uv.y),5.0);
            float bevel = 0.24 + 0.40*uv.x + 0.25*(1-uv.y);
            color *= 0.78+0.20*uv.y+0.12*p.x;
            color += facet*bevel*in.edge.rgb*0.48 + (0.28+facet*0.56)*gleam*in.edge.rgb;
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
        float pad = in.params.z;
        if(pad==0) {
            float line = 0.58*exp(-p.y*p.y*6.5) + 0.42*exp(-abs(p.y)*14.0);
            return float4(c.rgb*line*amp,0);
        }
        float2 halfBar = size*0.5-pad;
        float2 offset = abs(p)*size*0.5;
        float r = max(0.0,-barInset(halfBar-offset,halfBar,in.params.w))/pad;
        float rim = exp(-r*12.0)*saturate(halfBar.y*8.0/pad);
        float bloom = 0.36*rim + 0.64*blurredBar(offset,halfBar,pad*0.31);
        return float4(c.rgb*bloom*amp,0);
    }
    if(kind==9) {
        // Light spreads up the roll and along the rail, with a shorter
        // reflection on the key below the contact point.
        float2 q = float2(p.x, p.y*(p.y>0 ? 1.7 : 1.0));
        float r = dot(q,q);
        float halo = 0.50*exp(-r*5.8) + 0.86*exp(-r*26.0);
        float streak = exp(-abs(p.y)*38.0-p.x*p.x*5.4);
        float core = exp(-r*65.0);
        return float4((c.rgb*(halo+streak*0.62)+core*1.8)*amp,0);
    }
    if(kind==11) {
        float r = dot(p,p);
        float spark = exp(-r*mix(6.0,16.0,in.params.w));
        float3 light = c.rgb*exp(-r*4.8)*0.56 + mix(c.rgb,float3(1),0.7)*spark;
        return float4(light*amp,0);
    }
    float age=in.params.z, seed=in.params.w;
    // Warp a pair of noise bands in the moving plume's local coordinates.
    // The envelope goes to zero before the edge of the instance.
    float2 q = float2(p.x+(fract(seed)-0.5)*1.6*p.y,p.y);
    float2 flow = float2(seed,age*1.8);
    float curl = noise(q*1.9+flow)-0.5;
    q.x += 0.48*curl;
    float mist = noise(q*float2(3.6,1.9)+flow);
    float threads = noise(q*float2(9,3.2)+flow*1.7);
    float envelope = pow(saturate(1.0-dot(p,p)),2.0);
    float vapor = smoothstep(0.28,0.93,mist*0.7+threads*0.5);
    return float4(c.rgb*amp*envelope*(0.08+0.86*vapor),0);
}
