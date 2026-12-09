// Animated SDR test target. The ridges move at independent rates, with fine
// treetops, a hard solar edge, water highlights and smooth sky gradients.
#include <metal_stdlib>
using namespace metal;

inline float hash1(float n) {
    float x = fract(n * .1031f);
    x *= x + 33.33f;
    return fract((x+x)*x);
}
inline float noise1(float x) {
    float i = floor(x);
    return mix(hash1(i), hash1(i+1), smoothstep(0.f, 1.f, fract(x)));
}
inline float ridge(float x) {
    return noise1(x)*.50 + noise1(x*2.17)*.26 + noise1(x*5.38)*.135
         + noise1(x*12.7)*.061 + noise1(x*28.2)*.03 + noise1(x*70.2)*.014;
}
inline float trees(float x, float seed) {
    float k = floor(x);
    float h = .40f+.60f*hash1(k+seed);
    float u = abs(fract(x)-.5f) * 2.f;
    return h * max(0.f,1.f-u) * (.9f+.1f*cos(20.f*u));
}
inline float3 viewAt(float2 st, float t) {
    float x = st.x, y = st.y;
    float2 v = float2((x-.636)*1.77778,y-.37);
    float r = length(v);
    float3 sky = mix(float3(.095,.20,.33), float3(.66,.52,.52), smoothstep(-.16f,.39f,y));
    sky = mix(sky, float3(1,.655,.382),smoothstep(.20f,.59f,y));
    float3 color = sky + float3(.54,.26,.066) * exp(-3.7f*r);
    float cloud = ridge(3.f*x+2.f*y - t*.013f) + .28*noise1(y*66+x*4) + .13*noise1(y*170+x*7);
    color += float3(.24,.152,.08)*smoothstep(.69f,.94f,cloud)*smoothstep(.51f,.18f,y);
    color = mix(color, float3(1,.962,.736), 1-smoothstep(.092f,.093f,r));
    float water = .659f;
    float dy = max(0.f,y-water);
    float line = noise1(y*850.f+t*.8f);
    float u = x + dy*.046f*(line-.5f);
    float b = y < water ? y : water-dy*.76f+dy*.049f*(noise1(y*600.f+t)-.5f);
    float glow = exp(-abs(u-.636f)*4.4f);
    for (int k=0;k<5;k++) {
        float f = float(k);
        float h = ridge(6.1f*u+19.2f*f+t*(.016f+.013f*f));
        float level = .493f+f*.051f-.253f*h + (.067f+.011f*f)*glow;
        level -= .11f*abs(u-.56f);
        if (k >= 3) level -= .009f*trees(460.f*u+f*24.f+t*4.f, 2.f);
        float3 col = mix(float3(.69,.378,.31), float3(.10,.202,.267),f*.25f);
        col += float3(.30,.13,.026)*glow*(1.f-f*.14f);
        col += float3(.156,.12,.085)*min(1.f,max(0.f,b-level)*6.f);
        color = mix(color,col,smoothstep(level-.0006f,level+.0006f,b));
    }
    if (y >= water) {
        float sh = line * noise1(46*u+14.f*y+t);
        float glint = exp(-abs(u-.636f+.11f*(sh-.25f))*(23.f+sh*32.f));
        color = mix(color*float3(.93,.95,1), float3(.10,.31,.396), .24f+dy*1.3f);
        color += float3(.95,.53,.22)*glint*(.36f+1.4f*smoothstep(.36f,.85f,sh));
        color += (sh-.3f)*.063f;
    }
    for (int j=0;j<2;j++) {
        float f = float(j), p = x+t*(.019f+.009f*f);
        float edge = .692f+f*.205f+.15f*sin(u*4.62f-.89f)-.134f*ridge(7.6f*p+23*f);
        edge += .20f*glow;
        edge -= (.042f+f*.058f)*trees(p*(145.f-f*80.f),f*31.f);
        float3 pine = mix(float3(.055,.159,.204),float3(.018,.071,.102),f);
        pine += float3(.011,.024,.022)*noise1(250.f*p);
        color = mix(color, pine, smoothstep(edge-.0007f,edge+.0007f,y));
    }
    // A small flock provides a reproducible foreground motion reference.
    for (int j=0;j<5;j++) {
        float f = float(j);
        float2 q = float2((x-(fract(.25f+t*.037f+f*.024f)*1.24f-.12f))*1.77778f,
                          y-(.288f-.018f*f+.018f*sin(f*2.5f+t*.5f)));
        float wing = abs(q.x);
        float w = .020f-.0018f*f;
        float d = abs(q.y+wing*.48f*(.72f+.40f*sin(f+t*4.f))-wing*wing*17.f);
        float mask = (1-smoothstep(w*.54f,w,wing))*(1-smoothstep(.0006f,.0020f,d));
        color = mix(color, float3(.05,.09,.14), mask);
    }
    return saturate(color);
}
kernel void valley(texture2d<float,access::write> luma [[texture(0)]],
                   texture2d<float,access::write> chroma [[texture(1)]],
                   constant float &time [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    if (xy.x>=chroma.get_width() || xy.y>=chroma.get_height()) return;
    float2 size = float2(luma.get_width(),luma.get_height());
    float2 uv = 0;
    for (uint i=0;i<4;i++) {
        uint2 px = xy*2 + uint2(i&1,i>>1);
        float3 color = viewAt((float2(px)+.5f)/size,time);
        float y = dot(color,float3(.2126,.7152,.0722));
        luma.write(float4((16.f+219.f*y)/255.f), px);
        uv += float2((color.b-y)/1.8556f,(color.r-y)/1.5748f);
    }
    chroma.write(float4((128.f+56.f*uv)/255.f,0,1),xy);
}
