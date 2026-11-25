#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#import <QuartzCore/CAMetalLayer.h>
#import <CoreGraphics/CoreGraphics.h>
#include "gfx_overlay.h"
#include <stdint.h>
#include <string.h>
#include <time.h>
static double timings[8];
static double now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1e6; }
double drive_metal_stat(int i) { return i>=0 && i<8 ? timings[i] : 0; }

// ABI version 1. Triangle records retain the Flow renderer's 16-word layout.
static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> pipeline;
static id<MTLDepthStencilState> depthState;
static id<MTLBuffer> records, fogBuffer, readback, detailBuffer;
static id<MTLBuffer> scaleInput, scaleOutput;
static id<MTLTexture> scaleTexture;
static id<MTLCommandBuffer> scaleCommandBuffer, scalePresentCommandBuffer;
static int scaleAsync;
static id<MTLBuffer> hazeDepthBuffer, hazeEnvBuffer, hazeLightsBuffer, hazeRectsBuffer;
static id<MTLBuffer> hazeOutputBuffer, hazeActiveBuffer;
static id<MTLComputePipelineState> hazePipeline;
static size_t hazeDepthCapacity, hazeCellCapacity;
static double hazeTimings[2];
static id<MTLComputePipelineState> scalePipeline;
static id<MTLComputePipelineState> detailPipeline;
static const uint32_t *detailSource;
static size_t rgbaStride, classStride, depthOffset, classOffset;
static id<MTLTexture> colorTex, inverseTex, classTex, depthTex, detailColorTex;
static int width, height;
static int scaleWidth, scaleHeight, scaleOutWidth, scaleOutHeight;
static NSUInteger scaleStride;
static id<MTLRenderPipelineState> presentPipeline;
static id<MTLBuffer> presentRgb[3], presentOverlay[3];
static uint64_t presentOverlayVersion[3] = { UINT64_MAX, UINT64_MAX, UINT64_MAX };
static int32_t presentOverlayBox[3][4];
static int presentWidth, presentHeight, presentAt;
// The scene pass kernel (scene.metal, turned into a C string by tools/build_metal.sh).
#include "scene_shader.h"
static id<MTLComputePipelineState> scenePipeline;
static id<MTLTexture> sceneTex;
static id<MTLBuffer> sceneParams, sceneLights, sceneMap0, sceneMap1;
static const float *sceneMap0Source, *sceneMap1Source;
static const float *sceneReqParams, *sceneReqLights, *sceneReqMap0, *sceneReqMap1;
static int sceneApplied;
// The shade triangles (shade.metal) and the overlay: a second render pass over the world image, after the sky
// and before the scene pass. The overlay is a shader the caller supplies (the car pass of the UI library).
#include "shade_shader.h"
static id<MTLRenderPipelineState> shadePipeline, overlayOpaquePipeline, overlayBlendPipeline;
static id<MTLDepthStencilState> depthOffState, depthReadState;
static id<MTLBuffer> shadeRecords, overlayBuffers[4], overlayParams;
static const float *shadeReqSrc; static const int32_t *shadeReqCounts; static int shadeReqThreads, shadeReqCap;
static const void *overlayReqData[4]; static size_t overlayReqBytes[4];
static const float *overlayReqParams; static int overlayReqParamCount, overlayReqOpaque, overlayReqBlend;
static int shadeApplied, overlayApplied, overlayRequested;
// The sky (sky.metal), painted before the readback into the pixels no triangle covered.
#include "sky_shader.h"
static id<MTLComputePipelineState> skyGridPipeline, skyPaintPipeline;
static id<MTLTexture> skyTex;
static id<MTLBuffer> skyParams, skySunLut, skyMoonLut, skyCloud, skyGridBuf;
static const float *skyReqParams, *skyReqSunLut, *skyReqMoonLut, *skyReqCloud;
static int skyApplied;
#define SKY_PARAMS 128
// The post pass and the antialias of the resolve (post.metal), run with the scale.
#include "post_shader.h"
static id<MTLComputePipelineState> postCompositePipeline, postAntialiasPipeline;
static id<MTLComputePipelineState> bloomDownPipeline, bloomBlurPipeline, bloomDown2Pipeline, bloomMergePipeline;
static id<MTLBuffer> bloomB0, bloomB1, bloomC0, bloomC1;
static id<MTLTexture> postTex, postAaTex;
static int postTexW, postTexH;
static id<MTLBuffer> postParams, postBloom, postTone8, postToneLut, postDirt, postSource;
static const uint32_t *postSourcePtr;
static size_t postSourceBytes;
static const float *postReqParams, *postReqBloom, *postReqTone8, *postReqToneLut, *postReqDirt;
static int postReqBloomFloats;
#define POST_PARAMS 32
#define SCENE_PARAMS 96
#define SCENE_MAP0 (768u * 768u * 4u)
#define SCENE_MAP1 (1024u * 1024u * 4u)
static const char *shader =
"#include <metal_stdlib>\nusing namespace metal;\n"
"struct U { float w,h,fogscale,detail; float4 horizon; };\n"
"struct V { float4 p [[position]]; float3 rgb [[center_no_perspective]]; float iw [[center_no_perspective]]; uint fade [[flat]]; uint cls [[flat]]; };\n"
"vertex V vs(uint id [[vertex_id]], device const uint *r [[buffer(0)]], constant U &u [[buffer(1)]]) { uint o=(id/3)*16+(id%3)*4; V v; float x=as_type<float>(r[o]), y=as_type<float>(r[o+1]); float z=as_type<float>(r[o+2]); v.p=float4(x/u.w*2-1,1-y/u.h*2,z*u.horizon.w,1); uint c=r[o+3]; v.rgb=float3(c&255,(c>>8)&255,(c>>16)&255); v.iw=z; v.fade=r[(id/3)*16+14]; v.cls=r[(id/3)*16+15]; return v; }\n"
"struct O { float4 color [[color(0)]]; float inverse [[color(1)]]; uint cls [[color(2)]]; };\n"
"fragment O fs(V v [[stage_in]], constant U &u [[buffer(1)]], device const float *fog [[buffer(2)]]) { if(v.iw<=0 || v.cls==8) discard_fragment(); if(v.fade!=0) { uint x=uint(v.p.x),y=uint(v.p.y),xr=(x^y)&3,yy=y&3; uint b=((yy&1)<<3)|((xr&1)<<2)|(((yy>>1)&1)<<1)|((xr>>1)&1); uint t=(v.fade&255)-1; if((v.fade&256)!=0 ? b<t : b>=t) discard_fragment(); } float z=1/v.iw; uint f=min(uint(z*u.fogscale),8191u); float3 k=float3(fog[f*3],fog[f*3+1],fog[f*3+2]); O o; o.color=float4(floor(clamp(mix(v.rgb,u.horizon.xyz,k),0.0,255.0))/255,1); o.inverse=v.iw; o.cls=(u.detail>0.5 && v.cls>0 && v.cls<8 && z<280)?v.cls:0; return o; }\n";
static const char *detailHelpers =
"#include <metal_stdlib>\nusing namespace metal;\n"
"struct D { uint w,h; float v[16]; };\n"
"inline float4 du(uint p) { return float4(p&255,(p>>8)&255,(p>>16)&255,(p>>24)&255)*(1.0f/255.0f); }\n"
"inline float4 db(device const uint *t,float u,float v) { float2 q=floor(float2(u,v)); int2 i=int2(q)&1023; int2 j=(i+1)&1023; float2 f=float2(u,v)-q; return round(mix(mix(du(t[i.y*1024+i.x]),du(t[i.y*1024+j.x]),f.x),mix(du(t[j.y*1024+i.x]),du(t[j.y*1024+j.x]),f.x),f.y)*255.0f)/255.0f; }\n";
static const char *materialKernel =
"kernel void materials(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::read> inverse [[texture(1)]], texture2d<uint, access::read> classes [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]], device const float *fog [[buffer(0)]], device const uint *table [[buffer(1)]], constant D &p [[buffer(2)]], uint2 id [[thread_position_in_grid]]) {\n"
" if(id.x>=p.w||id.y>=p.h)return; float4 c=src.read(id); uint cls=classes.read(id).r; float iw=inverse.read(id).r;\n"
" if(cls>=1&&cls<=7&&iw>0.0f) { float z=1.0f/iw, fp=z/p.v[2]; float fA=clamp((0.06f-fp)*28.6f,0.0f,1.0f)*clamp(p.v[0]-1.0f,0.0f,1.0f), fB=clamp((0.34f-fp)*4.55f,0.0f,1.0f), fC=clamp((1.4f-fp)*1.11f,0.0f,1.0f);\n"
"  float vy=((float(p.h)*0.5f-(float(id.y)+0.5f))/p.v[2]), vx=((float(id.x)+0.5f-float(p.w)*0.5f)/p.v[1]); float3 ray=float3(p.v[6],p.v[7],p.v[8])+vx*float3(p.v[12],p.v[13],p.v[14])+vy*float3(p.v[9],p.v[10],p.v[11]); float wx=p.v[3]+z*ray.x, wy=p.v[4]+z*ray.y, wz=p.v[5]+z*ray.z;\n"
"  float4 a=float4(0); if(fA>0.0f) a=z<5.0f?db(table,wx*114.0f,wz*114.0f):du(table[(int(wz*50.0f)&1023)*1024+(int(wx*50.0f)&1023)]); float4 b=du(2155905152u); if(fB>0.0f) b=z<12.0f?db(table,wx*6.2f+14.0f,wz*6.2f+38.0f):du(table[(int(wz*6.2f+38.0f)&1023)*1024+(int(wx*6.2f+14.0f)&1023)]); float4 d=du(table[(int(wz*0.68f+202.0f)&1023)*1024+(int(wx*0.68f+106.0f)&1023)]); float nA=a.x,gA=a.y,cB=b.z,nB=b.x,gB=b.y,rB=b.w,nC=d.x,rC=d.w; float3 m=float3(1.0f); float lum=1.0f;\n"
"  if(cls==1) { lum=1.0f+0.34f*(gA-0.5f)*fA+0.55f*(nB-0.5f)*fB+0.32f*(nC-0.5f)*fC+0.22f*(rB-0.5f)*fB; float dry=clamp((nC-0.55f)*3.3f,0.0f,1.0f)*fC; m=float3(lum*(1.0f+0.30f*dry+0.10f*(nB-0.5f)*fB),lum*(1.0f-0.04f*dry),lum*(1.0f-0.30f*dry)); }\n"
"  else if(cls==2) { float rip=sin((wx*0.8f+wz*0.5f)*7.0f+nB*6.0f)*0.5f; lum=1.0f+0.05f*rip*fB+0.16f*(gA-0.5f)*fA+0.10f*(nC-0.5f)*fC; m=float3(lum); }\n"
"  else if(cls==3||cls==4) { float peb=(gA-0.5f)*0.45f*fA+(cB-0.4f)*0.14f*fB; lum=1.0f+peb+0.30f*(nB-0.5f)*fB+0.20f*(nC-0.5f)*fC; m=float3(lum*(1.0f+0.05f*(rB-0.5f)),lum,lum*(1.0f-0.06f*(rB-0.5f))); }\n"
"  else if(cls==5) { float band=sin(wy*2.9f+(nC-0.5f)*9.0f)*0.5f+sin(wy*9.7f+(gB-0.5f)*7.0f)*0.28f+sin(wy*0.7f+nC*6.0f)*0.3f; float4 side=z<14.0f?db(table,wx*3.4f+wz*3.4f,wy*4.8f+10.0f):du(table[(int(wy*4.8f+10.0f)&1023)*1024+(int(wx*3.4f+wz*3.4f)&1023)]); float crack=clamp(1.0f-side.z*10.0f,0.0f,1.0f); lum=1.0f+0.17f*band*fB+0.30f*(side.x-0.5f)*fB+0.30f*(gA-0.5f)*fA+0.20f*(nC-0.5f)*fC-0.38f*crack*fB; m=float3(lum*(1.0f+0.05f*band*fC),lum,lum*(1.0f-0.05f*band*fC)); }\n"
"  else if(cls==6) { float ua=wx*1.8f+wz*0.9f, va=wz*5.2f-wx*2.4f; float4 snow=du(table[(int(va+62.0f)&1023)*1024+(int(ua+18.0f)&1023)]); float rv=snow.w; lum=1.0f+0.07f*(rv-0.5f)*fB+0.05f*(nC-0.5f)*fC+0.10f*(gA-0.5f)*fA; float sparkle=gA>0.97f?0.18f*fA:0.0f; m=float3(lum+sparkle-0.02f*(0.5f-rv)*fB,lum+sparkle,lum+sparkle+0.035f*(0.5f-rv)*fB); }\n"
"  else { float crack=clamp(1.0f-cB*20.0f,0.0f,1.0f)*clamp((nC-0.5f)*8.3f,0.0f,1.0f); lum=1.0f+0.24f*(gA-0.5f)*fA+0.12f*(nA-0.5f)*fA+0.10f*(nB-0.5f)*fB+0.12f*(nC-0.5f)*fC-0.45f*crack*fB; m=float3(lum,lum,lum*1.01f); }\n"
"  uint fi=min(uint(z*p.v[15]),8191u); float k=1.0f-fog[fi*3+1]; if(z>200.0f) k*=clamp((280.0f-z)*0.0125f,0.0f,1.0f); c.rgb=clamp(round(c.rgb*255.0f*(1.0f+(m-1.0f)*k)),0.0f,255.0f)/255.0f;\n"
" } dst.write(c,id); }\n";
static const char *scaleShader =
"#include <metal_stdlib>\nusing namespace metal;\n"
"struct P { uint sw,sh,dw,dh; };\n"
"kernel void scaleBilinear(texture2d<float, access::sample> src [[texture(0)]], device uchar *dst [[buffer(0)]], constant P &p [[buffer(1)]], uint2 id [[thread_position_in_grid]]) { if(id.x>=p.dw||id.y>=p.dh)return; constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::linear); float2 uv=(float2(id)+0.5f)/float2(p.dw,p.dh); float3 rgb=src.sample(s,uv).rgb*255.0f; uint o=(id.y*p.dw+id.x)*3; dst[o]=uchar(rgb.x+0.5f);dst[o+1]=uchar(rgb.y+0.5f);dst[o+2]=uchar(rgb.z+0.5f); }\n";
static const char *hazeShader =
"#include <metal_stdlib>\nusing namespace metal;\n"
"struct H { uint w,h,hw,hh,nlt; float rho,invx,invy; };\n"
"inline float hs(float a,float b,float x) { float t=clamp((x-a)/(b-a),0.0f,1.0f); return t*t*(3.0f-2.0f*t); }\n"
"kernel void haze(constant H &p [[buffer(0)]], device const float *depth [[buffer(1)]], device const float *env [[buffer(2)]], device const float *lights [[buffer(3)]], device const int *rects [[buffer(4)]], device float *out [[buffer(5)]], device uchar *active [[buffer(6)]], uint2 id [[thread_position_in_grid]]) {\n"
" if(id.x>=p.hw||id.y>=p.hh)return; uint gx=id.x,gy=id.y,cell=gy*p.hw+gx,o=cell*3; out[o]=0.0f;out[o+1]=0.0f;out[o+2]=0.0f;active[cell]=0; uint px=gx*4+2,py=gy*4+2; if(px>=p.w||py>=p.h)return;\n"
" bool rowLight=false,cellLight=false; for(uint li=0;li<p.nlt;li++){ uint lo=li*16,q=li*4; if(lights[lo]<0.5f)continue; if(int(py)>=rects[q+1]&&int(py)<=rects[q+3])rowLight=true; if(int(px)>=rects[q]&&int(px)<=rects[q+2])cellLight=true; } if(!rowLight||!cellLight)return;\n"
" float d=depth[py*p.w+px],zmax=d>0.0f?min(1.0f/d,90.0f):90.0f; float cx=float(p.w)*0.5f,cy=float(p.h)*0.5f; float vx=(float(px)+0.5f-cx)*p.invx,vy=-(float(py)+0.5f-cy)*p.invy;\n"
" float dx=env[6]+vx*env[0]+vy*env[3],dy=env[7]+vx*env[1]+vy*env[4],dz=env[8]+vx*env[2]+vy*env[5]; float il=1.0f/sqrt(dx*dx+dy*dy+dz*dz),rx=dx*il,ry=dy*il,rz=dz*il; float tmax=min(zmax/max(env[6]*rx+env[7]*ry+env[8]*rz,0.2f),90.0f); float jit=float((px*7+py*13)&7)*0.125f; float ar=0.0f,ag=0.0f,ab=0.0f;\n"
" for(uint li=0;li<p.nlt;li++){ uint lo=li*16; if(lights[lo]<0.5f)continue; float range=lights[lo+12],r2=range*range; for(uint s=0;s<8;s++){ float t=tmax*((float(s)+jit)*0.125f); float qx=rx*t-lights[lo+1],qy=ry*t-lights[lo+2],qz=rz*t-lights[lo+3],d2=qx*qx+qy*qy+qz*qz; if(d2<r2){ float il2=1.0f/sqrt(d2+1.0e-6f); float ca=(qx*lights[lo+4]+qy*lights[lo+5]+qz*lights[lo+6])*il2; if(ca>lights[lo+7]){ float cone=hs(lights[lo+7],lights[lo+8],ca); float ph=0.55f+0.45f*(rx*lights[lo+4]+ry*lights[lo+5]+rz*lights[lo+6]); float e=cone*ph/(d2+30.0f); ar+=e*lights[lo+9];ag+=e*lights[lo+10];ab+=e*lights[lo+11]; } } } }\n"
" float k=p.rho*tmax*0.125f*255.0f*0.03f,hr=ar*k,hg=ag*k,hb=ab*k; out[o]=hr/(1.0f+hr*0.012f);out[o+1]=hg/(1.0f+hg*0.012f);out[o+2]=hb/(1.0f+hb*0.012f); if(out[o]>0.0f||out[o+1]>0.0f||out[o+2]>0.0f)active[cell]=1; }\n";
static const char *presentShader =
"#include <metal_stdlib>\nusing namespace metal;\n"
"struct P { uint w,h,hasOverlay,pad; };\n"
"struct V { float4 position [[position]]; };\n"
"vertex V presentVertex(uint id [[vertex_id]]) { float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)}; V o; o.position=float4(p[id],0,1); return o; }\n"
"fragment float4 presentFragment(V in [[stage_in]], device const uchar *rgb [[buffer(0)]], device const uchar *overlay [[buffer(1)]], constant P &p [[buffer(2)]]) { uint x=min(uint(in.position.x),p.w-1), y=min(uint(in.position.y),p.h-1), i=y*p.w+x; float3 c=float3(rgb[i*3],rgb[i*3+1],rgb[i*3+2])/255.0f; if(p.hasOverlay!=0) { uint q=i*4; float a=float(overlay[q+3])/255.0f; c=float3(overlay[q],overlay[q+1],overlay[q+2])/255.0f+c*(1.0f-a); } return float4(c,1.0f); }\n";
static BOOL init(void);
// Asks the next drive_metal_raster call to run the scene pass on its image before the readback.
// params holds SCENE_PARAMS floats, lights 48 x 16 floats, map0 and map1 the two shadow maps
// (768 x 768 and 1024 x 1024 floats). The request lasts for one raster call.
void drive_metal_scene_request(const float *params, const float *lights, const float *map0, const float *map1) {
    sceneReqParams = params; sceneReqLights = lights; sceneReqMap0 = map0; sceneReqMap1 = map1;
}
// Asks the next drive_metal_raster call to draw the shade triangles (the records of rr_ovs, per thread).
void drive_metal_shade_request(const float *src, const int32_t *counts, int32_t threads, int32_t cap) {
    shadeReqSrc = src; shadeReqCounts = counts; shadeReqThreads = threads; shadeReqCap = cap;
}
// 1 when the last drive_metal_raster call drew the shade triangles.
int32_t drive_metal_shade_applied(void) { return shadeApplied; }

// Compiles the overlay shader. The source defines overlayVertex, overlayOpaque (writes colour and 1/z, with
// the depth test and write of the world) and overlayBlend (reads the colour behind it as [[color(0)]], depth
// test without write). Returns 1 when the overlay can be drawn.
int32_t drive_metal_overlay_shader(const char *source) {
 @autoreleasepool {
    overlayOpaquePipeline=nil; overlayBlendPipeline=nil;
    if(!source||!init()) return 0;
    NSError *err=nil;
    id<MTLLibrary> lib=[dev newLibraryWithSource:[NSString stringWithUTF8String:source] options:nil error:&err];
    if(!lib) { fprintf(stderr,"drive Metal overlay shader: %s\n",err.localizedDescription.UTF8String); return 0; }
    MTLRenderPipelineDescriptor *p=[MTLRenderPipelineDescriptor new];
    p.vertexFunction=[lib newFunctionWithName:@"overlayVertex"]; p.fragmentFunction=[lib newFunctionWithName:@"overlayOpaque"];
    p.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm; p.colorAttachments[1].pixelFormat=MTLPixelFormatR32Float;
    p.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;
    if(p.vertexFunction&&p.fragmentFunction) overlayOpaquePipeline=[dev newRenderPipelineStateWithDescriptor:p error:&err];
    p.fragmentFunction=[lib newFunctionWithName:@"overlayBlend"]; p.colorAttachments[1].writeMask=MTLColorWriteMaskNone;
    if(p.vertexFunction&&p.fragmentFunction) overlayBlendPipeline=[dev newRenderPipelineStateWithDescriptor:p error:&err];
    if(!overlayOpaquePipeline||!overlayBlendPipeline) { fprintf(stderr,"drive Metal overlay pipeline: %s\n",err.localizedDescription.UTF8String); overlayOpaquePipeline=nil; overlayBlendPipeline=nil; return 0; }
    return 1;
 }
}
// Asks the next drive_metal_raster call to draw the overlay: up to four buffers bound at 0 to 3 of both
// stages, paramCount floats bound at 8, then opaqueVerts vertices with overlayOpaque and blendVerts more with
// overlayBlend. The vertex function gets the running vertex number. The data must stay as it is until that call.
void drive_metal_overlay_request(const void *b0, int32_t n0, const void *b1, int32_t n1, const void *b2, int32_t n2, const void *b3, int32_t n3,
                                 const float *params, int32_t paramCount, int32_t opaqueVerts, int32_t blendVerts) {
    overlayReqData[0]=b0; overlayReqData[1]=b1; overlayReqData[2]=b2; overlayReqData[3]=b3;
    overlayReqBytes[0]=(size_t)n0; overlayReqBytes[1]=(size_t)n1; overlayReqBytes[2]=(size_t)n2; overlayReqBytes[3]=(size_t)n3;
    overlayReqParams=params; overlayReqParamCount=paramCount; overlayReqOpaque=opaqueVerts; overlayReqBlend=blendVerts; overlayRequested=1;
}
// 1 when the last drive_metal_raster call drew the overlay it was asked for.
int32_t drive_metal_overlay_applied(void) { return overlayApplied; }

// Asks the next drive_metal_raster call to paint the sky before the readback. params is SKY_PARAMS floats
// (sky.metal lists them). The tables are 40 x 40 x 3, 40 x 40 x 3 and 256 x 256 floats, and any may be NULL.
void drive_metal_sky_request(const float *params, const float *sunLut, const float *moonLut, const float *cloud) {
    skyReqParams = params; skyReqSunLut = sunLut; skyReqMoonLut = moonLut; skyReqCloud = cloud;
}
// 1 when the last drive_metal_raster call painted the sky.
int32_t drive_metal_sky_applied(void) { return skyApplied; }
// 1 when the last drive_metal_raster call ran the scene pass.
int32_t drive_metal_scene_applied(void) { return sceneApplied; }
// A shadow map as a Metal buffer. Memory that is page aligned is shared with the GPU in place.
// Anything else is copied each frame.
static id<MTLBuffer> scene_map(id<MTLBuffer> have, const float **source, const float *map, size_t bytes) {
    if (have && *source == map && have.contents == (void *)map) return have;
    if (((uintptr_t)map & 16383u) == 0 && (bytes & 16383u) == 0) {
        id<MTLBuffer> shared = [dev newBufferWithBytesNoCopy:(void *)map length:bytes options:MTLResourceStorageModeShared deallocator:nil];
        if (shared) { *source = map; return shared; }
    }
    if (!have || have.length < bytes || have.contents == (void *)*source) have = [dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (have) { memcpy(have.contents, map, bytes); *source = NULL; }
    return have;
}
int32_t drive_metal_is_scale_output(const uint8_t *rgb, int32_t w, int32_t h);
static BOOL ensure_present_pipeline(void);

void drive_metal_set_scale_async(int32_t enabled) { scaleAsync = enabled != 0; }

static void wait_scale_commands(void) {
    if (scalePresentCommandBuffer && scalePresentCommandBuffer.status < MTLCommandBufferStatusCompleted) {
        [scalePresentCommandBuffer waitUntilCompleted];
    } else if (scaleCommandBuffer && scaleCommandBuffer.status < MTLCommandBufferStatusCompleted) {
        [scaleCommandBuffer waitUntilCompleted];
    }
    if (scaleCommandBuffer && scaleCommandBuffer.status == MTLCommandBufferStatusCompleted) {
        timings[5] = (scaleCommandBuffer.GPUEndTime - scaleCommandBuffer.GPUStartTime) * 1000.0;
    }
    scalePresentCommandBuffer = nil;
    scaleCommandBuffer = nil;
}

void drive_metal_scale_wait(void) { wait_scale_commands(); }

typedef void (*DriveWorkerFn)(void *);
typedef struct { DriveWorkerFn fn; uint8_t *args; size_t stride; } DriveApply;
static void drive_apply_worker(void *opaque, size_t index) {
    DriveApply *apply = (DriveApply *)opaque;
    apply->fn(apply->args + index * apply->stride);
}
int32_t drive_metal_apply(int32_t count, void *fn, void *args, int32_t stride) {
    if (count <= 0 || !fn || !args || stride <= 0) return 0;
    DriveApply apply = { (DriveWorkerFn)fn, (uint8_t *)args, (size_t)stride };
    dispatch_apply_f((size_t)count, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), &apply, drive_apply_worker);
    return 1;
}

int32_t drive_metal_present(void *layerPtr, const uint8_t *rgb, const uint8_t *overlay,
                            int32_t w, int32_t h, uint64_t overlayVersion, int32_t hasOverlay,
                            int32_t overlayX0, int32_t overlayY0, int32_t overlayX1, int32_t overlayY1) {
 @autoreleasepool {
    if (!layerPtr || !rgb || w <= 0 || h <= 0 || !init()) return 0;
    timings[7] = -1.0;
    CAMetalLayer *layer = (__bridge CAMetalLayer *)layerPtr;
    if (!ensure_present_pipeline()) return 0;
    if (presentWidth != w || presentHeight != h) {
        presentWidth = w; presentHeight = h;
        presentAt = 0;
        for (int i = 0; i < 3; i++) {
            presentRgb[i] = [dev newBufferWithLength:(size_t)w * h * 3 options:MTLResourceStorageModeShared];
            presentOverlay[i] = [dev newBufferWithLength:(size_t)w * h * 4 options:MTLResourceStorageModeShared];
            if (!presentRgb[i] || !presentOverlay[i]) return 0;
            memset(presentOverlay[i].contents, 0, (size_t)w * h * 4);
            presentOverlayVersion[i] = UINT64_MAX;
            memset(presentOverlayBox[i], 0, sizeof(presentOverlayBox[i]));
        }
    }
    layer.device = dev;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.presentsWithTransaction = NO;
    if (layer.drawableSize.width != w || layer.drawableSize.height != h) layer.drawableSize = CGSizeMake(w, h);
    int slot = presentAt;
    presentAt = (presentAt + 1) % 3;
    BOOL resolvedBuffer = drive_metal_is_scale_output(rgb, w, h) != 0;
    id<MTLBuffer> base = resolvedBuffer ? scaleOutput : presentRgb[slot];
    id<MTLBuffer> over = presentOverlay[slot];
    double copyStart = now_ms();
    if (!resolvedBuffer) memcpy(base.contents, rgb, (size_t)w * h * 3);
    if (presentOverlayVersion[slot] != overlayVersion) {
        int32_t current[4] = { overlayX0, overlayY0, overlayX1, overlayY1 };
        if (!hasOverlay) memset(current, 0, sizeof(current));
        flow_gfx_overlay_patch(over.contents, overlay, w, h, presentOverlayBox[slot], current);
        memcpy(presentOverlayBox[slot], current, sizeof(current));
        presentOverlayVersion[slot] = overlayVersion;
    }
    timings[7] = now_ms() - copyStart;
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable) return 0;
    struct { uint32_t w, h, hasOverlay, pad; } params = {(uint32_t)w, (uint32_t)h, hasOverlay ? 1u : 0u, 0u};
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
    [enc setRenderPipelineState:presentPipeline];
    [enc setFragmentBuffer:base offset:0 atIndex:0];
    [enc setFragmentBuffer:over offset:0 atIndex:1];
    [enc setFragmentBytes:&params length:sizeof(params) atIndex:2];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cb presentDrawable:drawable];
    [cb commit];
    if (resolvedBuffer) scalePresentCommandBuffer = cb;
    return 1;
 }
}

int32_t drive_metal_is_scale_output(const uint8_t *rgb, int32_t w, int32_t h) {
    return scaleOutput && scaleOutput.contents == rgb && scaleOutWidth == w && scaleOutHeight == h;
}

static BOOL init(void) {
    if(pipeline) return YES;
    dev=MTLCreateSystemDefaultDevice(); if(!dev) return NO;
    queue=[dev newCommandQueue]; NSError *err=nil;
    id<MTLLibrary> lib=[dev newLibraryWithSource:[NSString stringWithUTF8String:shader] options:nil error:&err];
    if(!lib) { fprintf(stderr,"drive Metal shader: %s\n",err.localizedDescription.UTF8String); return NO; }
    MTLRenderPipelineDescriptor *p=[MTLRenderPipelineDescriptor new];
    p.vertexFunction=[lib newFunctionWithName:@"vs"]; p.fragmentFunction=[lib newFunctionWithName:@"fs"];
    p.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    p.colorAttachments[1].pixelFormat=MTLPixelFormatR32Float;
    p.colorAttachments[2].pixelFormat=MTLPixelFormatR8Uint;
    p.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;
    pipeline=[dev newRenderPipelineStateWithDescriptor:p error:&err];
    if(!pipeline) { fprintf(stderr,"drive Metal pipeline: %s\n",err.localizedDescription.UTF8String); return NO; }
    id<MTLLibrary> scaleLib=[dev newLibraryWithSource:[NSString stringWithUTF8String:scaleShader] options:nil error:&err];
    if(scaleLib) {
        id<MTLFunction> scaleFn=[scaleLib newFunctionWithName:@"scaleBilinear"];
        scalePipeline=[dev newComputePipelineStateWithFunction:scaleFn error:&err];
    }
    if(!scalePipeline) fprintf(stderr,"drive Metal scale unavailable, using CPU resolve: %s\n",err.localizedDescription.UTF8String);
    id<MTLLibrary> hazeLib=[dev newLibraryWithSource:[NSString stringWithUTF8String:hazeShader] options:nil error:&err];
    if(hazeLib) hazePipeline=[dev newComputePipelineStateWithFunction:[hazeLib newFunctionWithName:@"haze"] error:&err];
    if(!hazePipeline) fprintf(stderr,"drive Metal haze unavailable, using CPU haze: %s\n",err.localizedDescription.UTF8String);
    NSString *materialSource=[NSString stringWithFormat:@"%s%s",detailHelpers,materialKernel];
    id<MTLLibrary> detailLib=[dev newLibraryWithSource:materialSource options:nil error:&err];
    if(detailLib) detailPipeline=[dev newComputePipelineStateWithFunction:[detailLib newFunctionWithName:@"materials"] error:&err];
    if(!detailPipeline) fprintf(stderr,"drive Metal material detail unavailable, using CPU detail: %s\n",err.localizedDescription.UTF8String);
    id<MTLLibrary> shadeLib=[dev newLibraryWithSource:[NSString stringWithUTF8String:shadeShader] options:nil error:&err];
    if(shadeLib) {
        MTLRenderPipelineDescriptor *sp=[MTLRenderPipelineDescriptor new];
        sp.vertexFunction=[shadeLib newFunctionWithName:@"shadeVertex"]; sp.fragmentFunction=[shadeLib newFunctionWithName:@"shadeFragment"];
        sp.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        sp.colorAttachments[1].pixelFormat=MTLPixelFormatR32Float; sp.colorAttachments[1].writeMask=MTLColorWriteMaskNone;
        sp.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;
        shadePipeline=[dev newRenderPipelineStateWithDescriptor:sp error:&err];
    }
    if(!shadePipeline) fprintf(stderr,"drive Metal shade pass unavailable, using CPU shade triangles: %s\n",err.localizedDescription.UTF8String);
    MTLDepthStencilDescriptor *off=[MTLDepthStencilDescriptor new]; off.depthCompareFunction=MTLCompareFunctionAlways; off.depthWriteEnabled=NO;
    depthOffState=[dev newDepthStencilStateWithDescriptor:off];
    MTLDepthStencilDescriptor *ro=[MTLDepthStencilDescriptor new]; ro.depthCompareFunction=MTLCompareFunctionGreater; ro.depthWriteEnabled=NO;
    depthReadState=[dev newDepthStencilStateWithDescriptor:ro];
    id<MTLLibrary> skyLib=[dev newLibraryWithSource:[NSString stringWithUTF8String:skyShader] options:nil error:&err];
    if(skyLib) {
        skyGridPipeline=[dev newComputePipelineStateWithFunction:[skyLib newFunctionWithName:@"skyGrid"] error:&err];
        skyPaintPipeline=[dev newComputePipelineStateWithFunction:[skyLib newFunctionWithName:@"skyPaint"] error:&err];
    }
    if(!skyGridPipeline||!skyPaintPipeline) fprintf(stderr,"drive Metal sky unavailable, using CPU sky: %s\n",err.localizedDescription.UTF8String);
    id<MTLLibrary> postLib=[dev newLibraryWithSource:[NSString stringWithUTF8String:postShader] options:nil error:&err];
    if(postLib) {
        postCompositePipeline=[dev newComputePipelineStateWithFunction:[postLib newFunctionWithName:@"postComposite"] error:&err];
        postAntialiasPipeline=[dev newComputePipelineStateWithFunction:[postLib newFunctionWithName:@"postAntialias"] error:&err];
        bloomDownPipeline=[dev newComputePipelineStateWithFunction:[postLib newFunctionWithName:@"bloomDown"] error:&err];
        bloomBlurPipeline=[dev newComputePipelineStateWithFunction:[postLib newFunctionWithName:@"bloomBlur"] error:&err];
        bloomDown2Pipeline=[dev newComputePipelineStateWithFunction:[postLib newFunctionWithName:@"bloomDown2"] error:&err];
        bloomMergePipeline=[dev newComputePipelineStateWithFunction:[postLib newFunctionWithName:@"bloomMerge"] error:&err];
    }
    if(!postCompositePipeline||!postAntialiasPipeline) fprintf(stderr,"drive Metal post pass unavailable, using CPU post: %s\n",err.localizedDescription.UTF8String);
    id<MTLLibrary> sceneLib=[dev newLibraryWithSource:[NSString stringWithUTF8String:sceneShader] options:nil error:&err];
    if(sceneLib) scenePipeline=[dev newComputePipelineStateWithFunction:[sceneLib newFunctionWithName:@"scene"] error:&err];
    if(!scenePipeline) fprintf(stderr,"drive Metal scene pass unavailable, using CPU scene pass: %s\n",err.localizedDescription.UTF8String);
    MTLDepthStencilDescriptor *d=[MTLDepthStencilDescriptor new]; d.depthCompareFunction=MTLCompareFunctionGreater; d.depthWriteEnabled=YES;
    depthState=[dev newDepthStencilStateWithDescriptor:d];
    fogBuffer=[dev newBufferWithLength:8192*3*4 options:MTLResourceStorageModeShared];
    fprintf(stderr,"drive renderer: Metal (%s)\n",dev.name.UTF8String); return YES;
}

static BOOL ensure_present_pipeline(void) {
    if (presentPipeline) return YES;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:presentShader] options:nil error:&err];
    if (!lib) { fprintf(stderr, "drive Metal present shader: %s\n", err.localizedDescription.UTF8String); return NO; }
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:@"presentVertex"];
    desc.fragmentFunction = [lib newFunctionWithName:@"presentFragment"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    presentPipeline = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
    if (!presentPipeline) { fprintf(stderr, "drive Metal present pipeline: %s\n", err.localizedDescription.UTF8String); return NO; }
    return YES;
}

int32_t drive_metal_warm(void) {
    @autoreleasepool {
        return init() && ensure_present_pipeline() ? 1 : 0;
    }
}

uint8_t *drive_metal_scale(const uint32_t *src,int sw,int sh,int dw,int dh) {
 @autoreleasepool {
    if(!src||sw<=0||sh<=0||dw<=0||dh<=0||!init()||!scalePipeline) return NULL;
    timings[7]=-1.0;
    double t0=now_ms();
    wait_scale_commands();
    if(scaleWidth!=sw||scaleHeight!=sh) { scaleWidth=sw; scaleHeight=sh; scaleStride=((NSUInteger)sw*4+255)&~(NSUInteger)255; scaleInput=[dev newBufferWithLength:scaleStride*sh options:MTLResourceStorageModeShared]; scaleTexture=nil; }
    if(scaleOutWidth!=dw||scaleOutHeight!=dh) { scaleOutWidth=dw; scaleOutHeight=dh; scaleOutput=[dev newBufferWithLength:(size_t)dw*dh*3 options:MTLResourceStorageModeShared]; }
    if(!scaleInput||!scaleOutput) return NULL;
    if(!scaleTexture) { MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:sw height:sh mipmapped:NO]; td.usage=MTLTextureUsageShaderRead; td.storageMode=MTLStorageModeShared; scaleTexture=[scaleInput newTextureWithDescriptor:td offset:0 bytesPerRow:scaleStride]; }
    if(!scaleTexture) return NULL;
    for(int y=0;y<sh;y++) memcpy((uint8_t*)scaleInput.contents+(size_t)y*scaleStride,src+(size_t)y*sw,(size_t)sw*4);
    struct { uint32_t sw,sh,dw,dh; } p={(uint32_t)sw,(uint32_t)sh,(uint32_t)dw,(uint32_t)dh};
    id<MTLCommandBuffer> cb=[queue commandBuffer];
    id<MTLComputeCommandEncoder> e=[cb computeCommandEncoder];
    [e setComputePipelineState:scalePipeline]; [e setTexture:scaleTexture atIndex:0]; [e setBuffer:scaleOutput offset:0 atIndex:0]; [e setBytes:&p length:sizeof(p) atIndex:1];
    MTLSize threads=MTLSizeMake(16,16,1), groups=MTLSizeMake((dw+15)/16,(dh+15)/16,1);
    [e dispatchThreadgroups:groups threadsPerThreadgroup:threads]; [e endEncoding];
    scaleCommandBuffer=cb;
    [cb commit];
    if(!scaleAsync) {
        [cb waitUntilCompleted];
        if(cb.status==MTLCommandBufferStatusError) { fprintf(stderr,"drive Metal scale: %s\n",cb.error.localizedDescription.UTF8String); return NULL; }
        timings[5]=(cb.GPUEndTime-cb.GPUStartTime)*1000.0;
        scaleCommandBuffer=nil;
    }
    timings[6]=now_ms()-t0;
    return scaleOutput.contents;
 }
}
// 1 when the post pass can run on the GPU.
int32_t drive_metal_post_available(void) { return init() && postCompositePipeline && postAntialiasPipeline && scalePipeline && bloomDownPipeline && bloomBlurPipeline && bloomDown2Pipeline && bloomMergePipeline; }

static id<MTLBuffer> bloom_level(id<MTLBuffer> have, size_t cells) {
    size_t bytes=cells*3*sizeof(float); if(bytes==0) bytes=16;
    if(!have||have.length<bytes) have=[dev newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
    return have;
}
static void bloom_blur(id<MTLComputeCommandEncoder> e, id<MTLBuffer> in, id<MTLBuffer> out, int w, int h, int r, int vertical) {
    struct { uint32_t w,h; int32_t r; uint32_t vertical; } p={(uint32_t)w,(uint32_t)h,r,(uint32_t)vertical};
    [e setComputePipelineState:bloomBlurPipeline]; [e setBuffer:in offset:0 atIndex:0]; [e setBuffer:out offset:0 atIndex:1]; [e setBytes:&p length:sizeof(p) atIndex:2];
    [e dispatchThreadgroups:MTLSizeMake((w+15)/16,(h+15)/16,1) threadsPerThreadgroup:MTLSizeMake(16,16,1)];
}

// Hands the next drive_metal_post_resolve call the post pass of the frame: POST_PARAMS floats (post.metal
// lists them), the bloom grid (bloomFloats floats), the two tone tables (256 and 1024 floats) and the lens
// dirt (64 x 64 floats). The data must stay as it is until that call returns.
void drive_metal_post_request(const float *params, const float *bloom, int32_t bloomFloats, const float *tone8, const float *toneLut, const float *dirt) {
    postReqParams=params; postReqBloom=bloom; postReqBloomFloats=bloomFloats; postReqTone8=tone8; postReqToneLut=toneLut; postReqDirt=dirt;
}

static id<MTLBuffer> post_fill(id<MTLBuffer> have, const void *data, size_t bytes) {
    if(bytes==0) bytes=16;
    if(!have||have.length<bytes) have=[dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if(have&&data) memcpy(have.contents,data,bytes);
    return have;
}

// The whole end of a frame on the GPU: post composite and flare ghosts, antialias and sharpen (when fxaa
// is not 0), then the scale to dw x dh RGB8. src is the sw x sh image. It is read in place when it is page
// aligned and srcBytes is a whole number of pages, and copied otherwise. Returns the output image, or NULL
// when there is no request or the pass cannot run, and the caller then resolves on the CPU. With the
// asynchronous scale on, the image is complete after drive_metal_scale_wait.
uint8_t *drive_metal_post_resolve(const uint32_t *src,size_t srcBytes,int sw,int sh,int dw,int dh,int fxaa,float sharp) {
 @autoreleasepool {
    const float *req=postReqParams; postReqParams=NULL;
    if(!req||!src||sw<=0||sh<=0||dw<=0||dh<=0||!drive_metal_post_available()) return NULL;
    timings[7]=-1.0;
    double t0=now_ms();
    wait_scale_commands();
    if(postTexW!=sw||postTexH!=sh||!postTex) {
        MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:sw height:sh mipmapped:NO];
        td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite; td.storageMode=MTLStorageModePrivate;
        postTex=[dev newTextureWithDescriptor:td]; postAaTex=[dev newTextureWithDescriptor:td];
        postTexW=sw; postTexH=sh;
    }
    if(scaleOutWidth!=dw||scaleOutHeight!=dh||!scaleOutput) { scaleOutWidth=dw; scaleOutHeight=dh; scaleOutput=[dev newBufferWithLength:(size_t)dw*dh*3 options:MTLResourceStorageModeShared]; }
    if(!postTex||!postAaTex||!scaleOutput) return NULL;
    size_t pixels=(size_t)sw*sh*4;
    if(((uintptr_t)src&16383u)==0 && (srcBytes&16383u)==0 && srcBytes>=pixels) {
        if(postSourcePtr!=src||postSourceBytes!=srcBytes||!postSource) {
            postSource=[dev newBufferWithBytesNoCopy:(void *)src length:srcBytes options:MTLResourceStorageModeShared deallocator:nil];
            postSourcePtr=src; postSourceBytes=srcBytes;
        }
    } else {
        if(postSourcePtr||!postSource||postSource.length<pixels) postSource=[dev newBufferWithLength:pixels options:MTLResourceStorageModeShared];
        postSourcePtr=NULL;
        if(postSource) memcpy(postSource.contents,src,pixels);
    }
    postParams=post_fill(postParams,NULL,POST_PARAMS*sizeof(float));
    // The bloom grid: built here by the bloom kernels (req[22]), or copied from the CPU chain.
    BOOL bloomHere=req[22]>0.5f && req[4]>0.5f;
    int bw=(int)req[5], bh=(int)req[6], cw=(int)req[20], ch=(int)req[21];
    if(bloomHere) {
        if(bw<=0||bh<=0||cw<=0||ch<=0) return NULL;
        postBloom=post_fill(postBloom,NULL,(size_t)bw*bh*3*sizeof(float));
        bloomB0=bloom_level(bloomB0,(size_t)bw*bh); bloomB1=bloom_level(bloomB1,(size_t)bw*bh);
        bloomC0=bloom_level(bloomC0,(size_t)cw*ch); bloomC1=bloom_level(bloomC1,(size_t)cw*ch);
        if(!bloomB0||!bloomB1||!bloomC0||!bloomC1) return NULL;
    } else {
        postBloom=post_fill(postBloom,postReqBloom,(size_t)postReqBloomFloats*sizeof(float));
    }
    postTone8=post_fill(postTone8,postReqTone8,256*sizeof(float));
    postToneLut=post_fill(postToneLut,postReqToneLut,1024*sizeof(float));
    postDirt=post_fill(postDirt,postReqDirt,64*64*sizeof(float));
    if(!postSource||!postParams||!postBloom||!postTone8||!postToneLut||!postDirt) return NULL;
    float *q=(float *)postParams.contents;
    memcpy(q,req,POST_PARAMS*sizeof(float));
    q[0]=(float)sw; q[1]=(float)sh; q[18]=sharp;
    id<MTLCommandBuffer> cb=[queue commandBuffer];
    MTLSize threads=MTLSizeMake(16,16,1), groups=MTLSizeMake((sw+15)/16,(sh+15)/16,1);
    id<MTLComputeCommandEncoder> e=[cb computeCommandEncoder];
    if(bloomHere) {
        MTLSize bg=MTLSizeMake((bw+15)/16,(bh+15)/16,1), cg=MTLSizeMake((cw+15)/16,(ch+15)/16,1);
        [e setComputePipelineState:bloomDownPipeline]; [e setBuffer:postSource offset:0 atIndex:0]; [e setBuffer:postParams offset:0 atIndex:1]; [e setBuffer:bloomB0 offset:0 atIndex:2];
        [e dispatchThreadgroups:bg threadsPerThreadgroup:threads];
        bloom_blur(e,bloomB0,bloomB1,bw,bh,4,0); bloom_blur(e,bloomB1,bloomB0,bw,bh,4,1);
        [e setComputePipelineState:bloomDown2Pipeline]; [e setBuffer:bloomB0 offset:0 atIndex:0]; [e setBuffer:bloomC0 offset:0 atIndex:1]; [e setBuffer:postParams offset:0 atIndex:2];
        [e dispatchThreadgroups:cg threadsPerThreadgroup:threads];
        bloom_blur(e,bloomC0,bloomC1,cw,ch,3,0); bloom_blur(e,bloomC1,bloomC0,cw,ch,3,1);
        [e setComputePipelineState:bloomMergePipeline]; [e setBuffer:bloomB0 offset:0 atIndex:0]; [e setBuffer:bloomC0 offset:0 atIndex:1]; [e setBuffer:postBloom offset:0 atIndex:2]; [e setBuffer:postParams offset:0 atIndex:3];
        [e dispatchThreadgroups:bg threadsPerThreadgroup:threads];
    }
    [e setComputePipelineState:postCompositePipeline];
    [e setBuffer:postSource offset:0 atIndex:0]; [e setBuffer:postParams offset:0 atIndex:1]; [e setBuffer:postBloom offset:0 atIndex:2];
    [e setBuffer:postTone8 offset:0 atIndex:3]; [e setBuffer:postToneLut offset:0 atIndex:4]; [e setBuffer:postDirt offset:0 atIndex:5];
    [e setTexture:postTex atIndex:0];
    [e dispatchThreadgroups:groups threadsPerThreadgroup:threads];
    id<MTLTexture> last=postTex;
    if(fxaa!=0) {
        [e setComputePipelineState:postAntialiasPipeline];
        [e setTexture:postTex atIndex:0]; [e setTexture:postAaTex atIndex:1]; [e setBuffer:postParams offset:0 atIndex:0];
        [e dispatchThreadgroups:groups threadsPerThreadgroup:threads];
        last=postAaTex;
    }
    struct { uint32_t sw,sh,dw,dh; } p={(uint32_t)sw,(uint32_t)sh,(uint32_t)dw,(uint32_t)dh};
    [e setComputePipelineState:scalePipeline]; [e setTexture:last atIndex:0]; [e setBuffer:scaleOutput offset:0 atIndex:0]; [e setBytes:&p length:sizeof(p) atIndex:1];
    MTLSize outGroups=MTLSizeMake((dw+15)/16,(dh+15)/16,1);
    [e dispatchThreadgroups:outGroups threadsPerThreadgroup:threads]; [e endEncoding];
    scaleCommandBuffer=cb;
    [cb commit];
    if(!scaleAsync) {
        [cb waitUntilCompleted];
        if(cb.status==MTLCommandBufferStatusError) { fprintf(stderr,"drive Metal post: %s\n",cb.error.localizedDescription.UTF8String); return NULL; }
        timings[5]=(cb.GPUEndTime-cb.GPUStartTime)*1000.0;
        scaleCommandBuffer=nil;
    }
    timings[6]=now_ms()-t0;
    return scaleOutput.contents;
 }
}

double drive_metal_haze_stat(int32_t i) { return i >= 0 && i < 2 ? hazeTimings[i] : 0.0; }

int32_t drive_metal_haze(int32_t w, int32_t h, int32_t hw, int32_t hh, int32_t nlt, float rho,
                         const float *depth, const float *env, const float *lights, const int32_t *rects,
                         float *out, uint8_t *active) {
 @autoreleasepool {
    if (w <= 0 || h <= 0 || hw <= 0 || hh <= 0 || nlt < 0 || nlt > 48 || !depth || !env || !lights || !rects || !out || !active || !init() || !hazePipeline) return 0;
    double t0 = now_ms();
    size_t pixels = (size_t)w * (size_t)h;
    size_t cells = (size_t)hw * (size_t)hh;
    if (!hazeDepthBuffer || hazeDepthCapacity < pixels) {
        hazeDepthBuffer = [dev newBufferWithLength:pixels * sizeof(float) options:MTLResourceStorageModeShared];
        hazeDepthCapacity = hazeDepthBuffer ? pixels : 0;
    }
    if (!hazeEnvBuffer) hazeEnvBuffer = [dev newBufferWithLength:64 * sizeof(float) options:MTLResourceStorageModeShared];
    if (!hazeLightsBuffer) hazeLightsBuffer = [dev newBufferWithLength:48 * 16 * sizeof(float) options:MTLResourceStorageModeShared];
    if (!hazeRectsBuffer) hazeRectsBuffer = [dev newBufferWithLength:48 * 4 * sizeof(int32_t) options:MTLResourceStorageModeShared];
    if (!hazeOutputBuffer || hazeCellCapacity < cells) {
        hazeOutputBuffer = [dev newBufferWithLength:cells * 3 * sizeof(float) options:MTLResourceStorageModeShared];
        hazeActiveBuffer = [dev newBufferWithLength:cells options:MTLResourceStorageModeShared];
        hazeCellCapacity = hazeOutputBuffer && hazeActiveBuffer ? cells : 0;
    }
    if (!hazeDepthBuffer || !hazeEnvBuffer || !hazeLightsBuffer || !hazeRectsBuffer || !hazeOutputBuffer || !hazeActiveBuffer) return 0;
    memcpy(hazeDepthBuffer.contents, depth, pixels * sizeof(float));
    memcpy(hazeEnvBuffer.contents, env, 64 * sizeof(float));
    memcpy(hazeLightsBuffer.contents, lights, 48 * 16 * sizeof(float));
    memcpy(hazeRectsBuffer.contents, rects, 48 * 4 * sizeof(int32_t));
    struct { uint32_t w, h, hw, hh, nlt; float rho, invx, invy; } p = {
        (uint32_t)w, (uint32_t)h, (uint32_t)hw, (uint32_t)hh, (uint32_t)nlt,
        rho, 1.0f / env[11], 1.0f / env[12]
    };
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:hazePipeline];
    [e setBytes:&p length:sizeof(p) atIndex:0];
    [e setBuffer:hazeDepthBuffer offset:0 atIndex:1];
    [e setBuffer:hazeEnvBuffer offset:0 atIndex:2];
    [e setBuffer:hazeLightsBuffer offset:0 atIndex:3];
    [e setBuffer:hazeRectsBuffer offset:0 atIndex:4];
    [e setBuffer:hazeOutputBuffer offset:0 atIndex:5];
    [e setBuffer:hazeActiveBuffer offset:0 atIndex:6];
    MTLSize threads = MTLSizeMake(8, 8, 1);
    MTLSize groups = MTLSizeMake((hw + 7) / 8, (hh + 7) / 8, 1);
    [e dispatchThreadgroups:groups threadsPerThreadgroup:threads];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status == MTLCommandBufferStatusError) {
        fprintf(stderr, "drive Metal haze: %s\n", cb.error.localizedDescription.UTF8String);
        hazeTimings[1] = now_ms() - t0;
        return 0;
    }
    hazeTimings[0] = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    memcpy(out, hazeOutputBuffer.contents, cells * 3 * sizeof(float));
    memcpy(active, hazeActiveBuffer.contents, cells);
    hazeTimings[1] = now_ms() - t0;
    return 1;
 }
}

static id<MTLTexture> texture(MTLPixelFormat format, BOOL depth) {
    MTLTextureDescriptor *d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    d.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead; d.storageMode=MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
// The colour and depth buffers of the caller as Metal buffers, when they are page aligned: the readback then
// writes them directly and nothing is copied on the CPU.
static id<MTLBuffer> directColor, directDepth;
static int depth0Valid;
static const void *directColorPtr, *directDepthPtr;
static size_t directColorBytes, directDepthBytes;
void drive_metal_readback_buffers(const void *color, size_t colorBytes, const void *depth, size_t depthBytes) {
    if(!init()) return;
    BOOL ok=color && depth && ((uintptr_t)color&16383u)==0 && ((uintptr_t)depth&16383u)==0 && (colorBytes&16383u)==0 && (depthBytes&16383u)==0;
    if(!ok) { directColor=nil; directDepth=nil; directColorPtr=NULL; directDepthPtr=NULL; return; }
    if(directColorPtr==color && directDepthPtr==depth && directColorBytes==colorBytes && directDepthBytes==depthBytes && directColor && directDepth) return;
    directColor=[dev newBufferWithBytesNoCopy:(void *)color length:colorBytes options:MTLResourceStorageModeShared deallocator:nil];
    directDepth=[dev newBufferWithBytesNoCopy:(void *)depth length:depthBytes options:MTLResourceStorageModeShared deallocator:nil];
    directColorPtr=color; directDepthPtr=depth; directColorBytes=colorBytes; directDepthBytes=depthBytes;
}
// Returns zero on failure so the caller can render the same frame on CPU.
int drive_metal_raster(int w,int h,const float *src,const int32_t *counts,int threads,int cap,uint32_t *color,float *depth,uint8_t *classes,const float *fog,const uint32_t *detail,const float *params,const float *detailParams) {
 @autoreleasepool {
    if(w<=0||h<=0||!init()) return 0;
    double t0=now_ms();
    size_t used=0;
    for(int t=0;t<threads;t++) used+=(size_t)counts[t*16];
    if(width!=w||height!=h) { width=w; height=h; colorTex=texture(MTLPixelFormatRGBA8Unorm,NO); inverseTex=texture(MTLPixelFormatR32Float,NO); classTex=texture(MTLPixelFormatR8Uint,NO); depthTex=texture(MTLPixelFormatDepth32Float,YES);
        MTLTextureDescriptor *dd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO]; dd.usage=MTLTextureUsageShaderWrite|MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget; dd.storageMode=MTLStorageModePrivate; detailColorTex=[dev newTextureWithDescriptor:dd];
        sceneTex=[dev newTextureWithDescriptor:dd];
        skyTex=[dev newTextureWithDescriptor:dd];
        rgbaStride=((size_t)w*4+255)&~255; classStride=((size_t)w+255)&~255;
        depthOffset=rgbaStride*h; classOffset=depthOffset*2;
        readback=[dev newBufferWithLength:classOffset+classStride*h options:MTLResourceStorageModeShared];
    }
    if(!colorTex||!inverseTex||!classTex||!depthTex||!readback) return 0;
    memcpy(fogBuffer.contents,fog,8192*3*4);
    struct { float w,h,fogscale,detail; float horizon[4]; } u={w,h,params[0],params[1],{params[2],params[3],params[4],params[5]}};
    double t1=now_ms();
    MTLRenderPassDescriptor *p=[MTLRenderPassDescriptor renderPassDescriptor];
    id<MTLTexture> ts[]={colorTex,inverseTex,classTex};
    for(int i=0;i<3;i++) { p.colorAttachments[i].texture=ts[i]; p.colorAttachments[i].loadAction=MTLLoadActionClear; p.colorAttachments[i].storeAction=MTLStoreActionStore; }
    p.depthAttachment.texture=depthTex; p.depthAttachment.loadAction=MTLLoadActionClear; p.depthAttachment.storeAction=MTLStoreActionStore; p.depthAttachment.clearDepth=0;
    id<MTLCommandBuffer> cb=[queue commandBuffer]; id<MTLRenderCommandEncoder> e=[cb renderCommandEncoderWithDescriptor:p];
    [e setRenderPipelineState:pipeline]; [e setDepthStencilState:depthState]; [e setCullMode:MTLCullModeNone];
    [e setVertexBytes:&u length:sizeof(u) atIndex:1]; [e setFragmentBytes:&u length:sizeof(u) atIndex:1]; [e setFragmentBuffer:fogBuffer offset:0 atIndex:2];
    if(used>0) {
        size_t required=used*64;
        if(!records||records.length<required) {
            size_t capacity=65536;
            while(capacity<required) capacity*=2;
            records=[dev newBufferWithLength:capacity options:MTLResourceStorageModeShared];
        }
        if(!records) return 0;
        size_t offset=0;
        for(int t=0;t<threads;t++) {
            int count=counts[t*16]; if(count<=0) continue;
            size_t bytes=(size_t)count*64;
            memcpy((uint8_t *)records.contents+offset,src+(size_t)t*cap*16,bytes);
            offset+=bytes;
        }
        [e setVertexBuffer:records offset:0 atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:(NSUInteger)(used*3)];
    }
    [e endEncoding];
    BOOL detailApplied=NO;
    if(detailPipeline && detailColorTex && detail && detailParams && params[1]>0.5f && detailParams[0]>0.5f) {
        if(detailSource!=detail) { if(!detailBuffer || detailBuffer.length<1024u*1024u*4u) detailBuffer=[dev newBufferWithLength:1024u*1024u*4u options:MTLResourceStorageModeShared]; if(detailBuffer) { memcpy(detailBuffer.contents,detail,1024u*1024u*4u); detailSource=detail; } }
        if(detailBuffer) {
            struct { uint32_t w,h; float v[16]; } dp={(uint32_t)w,(uint32_t)h,{0}};
            memcpy(dp.v,detailParams,sizeof(dp.v));
            id<MTLComputeCommandEncoder> de=[cb computeCommandEncoder];
            [de setComputePipelineState:detailPipeline]; [de setTexture:colorTex atIndex:0]; [de setTexture:inverseTex atIndex:1]; [de setTexture:classTex atIndex:2]; [de setTexture:detailColorTex atIndex:3]; [de setBuffer:fogBuffer offset:0 atIndex:0]; [de setBuffer:detailBuffer offset:0 atIndex:1]; [de setBytes:&dp length:sizeof(dp) atIndex:2];
            MTLSize dt=MTLSizeMake(16,16,1), dg=MTLSizeMake((w+15)/16,(h+15)/16,1); [de dispatchThreadgroups:dg threadsPerThreadgroup:dt]; [de endEncoding]; detailApplied=YES;
        }
    }
    id<MTLTexture> colorSource=detailApplied?detailColorTex:colorTex;
    // The sky, into the pixels no triangle covered.
    skyApplied=0;
    if(skyReqParams && skyGridPipeline && skyPaintPipeline && skyTex) {
        int gs=(int)skyReqParams[2]; if(gs<2) gs=2; if(gs>8) gs=8;
        int gcols=(w-1)/gs+2, grows=(h-1)/gs+2;
        size_t gridBytes=(size_t)gcols*grows*6*sizeof(float);
        if(!skyParams) skyParams=[dev newBufferWithLength:SKY_PARAMS*sizeof(float) options:MTLResourceStorageModeShared];
        if(!skySunLut) skySunLut=[dev newBufferWithLength:40*40*3*sizeof(float) options:MTLResourceStorageModeShared];
        if(!skyMoonLut) skyMoonLut=[dev newBufferWithLength:40*40*3*sizeof(float) options:MTLResourceStorageModeShared];
        if(!skyCloud) skyCloud=[dev newBufferWithLength:256*256*sizeof(float) options:MTLResourceStorageModeShared];
        if(!skyGridBuf||skyGridBuf.length<gridBytes) skyGridBuf=[dev newBufferWithLength:gridBytes options:MTLResourceStorageModePrivate];
        if(skyParams && skySunLut && skyMoonLut && skyCloud && skyGridBuf) {
            float *sp=(float *)skyParams.contents;
            memcpy(sp,skyReqParams,SKY_PARAMS*sizeof(float));
            sp[0]=(float)w; sp[1]=(float)h; sp[2]=(float)gs; sp[27]=(float)gcols;
            sp[24]=skyReqSunLut?1.0f:0.0f; sp[25]=skyReqMoonLut?1.0f:0.0f; sp[26]=skyReqCloud?1.0f:0.0f;
            if(skyReqSunLut) memcpy(skySunLut.contents,skyReqSunLut,40*40*3*sizeof(float));
            if(skyReqMoonLut) memcpy(skyMoonLut.contents,skyReqMoonLut,40*40*3*sizeof(float));
            if(skyReqCloud) memcpy(skyCloud.contents,skyReqCloud,256*256*sizeof(float));
            id<MTLComputeCommandEncoder> ke=[cb computeCommandEncoder];
            [ke setBuffer:skyParams offset:0 atIndex:0]; [ke setBuffer:skySunLut offset:0 atIndex:1]; [ke setBuffer:skyMoonLut offset:0 atIndex:2]; [ke setBuffer:skyCloud offset:0 atIndex:3]; [ke setBuffer:skyGridBuf offset:0 atIndex:4];
            MTLSize kt=MTLSizeMake(16,16,1);
            [ke setComputePipelineState:skyGridPipeline];
            [ke dispatchThreadgroups:MTLSizeMake((gcols+15)/16,(grows+15)/16,1) threadsPerThreadgroup:kt];
            [ke setComputePipelineState:skyPaintPipeline]; [ke setTexture:colorSource atIndex:0]; [ke setTexture:inverseTex atIndex:1]; [ke setTexture:skyTex atIndex:2];
            [ke dispatchThreadgroups:MTLSizeMake((w+15)/16,(h+15)/16,1) threadsPerThreadgroup:kt]; [ke endEncoding];
            colorSource=skyTex; skyApplied=1;
        }
    }
    skyReqParams=NULL;
    // The shade triangles and the overlay, drawn over the image with the depth of the world.
    shadeApplied=0; overlayApplied=0;
    size_t shadeUsed=0;
    if(shadeReqSrc && shadePipeline) for(int t=0;t<shadeReqThreads;t++) shadeUsed+=(size_t)shadeReqCounts[t*16];
    BOOL wantShade=shadeReqSrc && shadePipeline, wantOverlay=overlayRequested && overlayOpaquePipeline && overlayBlendPipeline;
    // Glass over the sky needs the sky behind it. With the sky left to the CPU the overlay stays there too.
    // The shade triangles come before it too, so they do not darken its glass.
    if(!skyApplied||!wantShade) wantOverlay=NO;
    if(wantOverlay) {
        for(int i=0;i<4;i++) {
            size_t n=overlayReqBytes[i]?overlayReqBytes[i]:16;
            if(!overlayBuffers[i]||overlayBuffers[i].length<n) { size_t cap=65536; while(cap<n) cap*=2; overlayBuffers[i]=[dev newBufferWithLength:cap options:MTLResourceStorageModeShared]; }
            if(!overlayBuffers[i]) { wantOverlay=NO; break; }
            if(overlayReqData[i]&&overlayReqBytes[i]) memcpy(overlayBuffers[i].contents,overlayReqData[i],overlayReqBytes[i]);
        }
        size_t pn=(size_t)(overlayReqParamCount>0?overlayReqParamCount:4)*sizeof(float);
        if(!overlayParams||overlayParams.length<pn) overlayParams=[dev newBufferWithLength:pn options:MTLResourceStorageModeShared];
        if(!overlayParams) wantOverlay=NO;
        else if(overlayReqParams) memcpy(overlayParams.contents,overlayReqParams,(size_t)overlayReqParamCount*sizeof(float));
    }
    if(shadeUsed>0) {
        size_t required=shadeUsed*64;
        if(!shadeRecords||shadeRecords.length<required) { size_t cap=65536; while(cap<required) cap*=2; shadeRecords=[dev newBufferWithLength:cap options:MTLResourceStorageModeShared]; }
        if(!shadeRecords) wantShade=NO;
        else { size_t offset=0; for(int t=0;t<shadeReqThreads;t++) { int count=shadeReqCounts[t*16]; if(count<=0) continue; memcpy((uint8_t *)shadeRecords.contents+offset,shadeReqSrc+(size_t)t*shadeReqCap*16,(size_t)count*64); offset+=(size_t)count*64; } }
    }
    if((wantShade && shadeUsed>0) || (wantOverlay && overlayReqOpaque+overlayReqBlend>0)) {
        MTLRenderPassDescriptor *p2=[MTLRenderPassDescriptor renderPassDescriptor];
        p2.colorAttachments[0].texture=colorSource; p2.colorAttachments[1].texture=inverseTex;
        for(int i=0;i<2;i++) { p2.colorAttachments[i].loadAction=MTLLoadActionLoad; p2.colorAttachments[i].storeAction=MTLStoreActionStore; }
        p2.depthAttachment.texture=depthTex; p2.depthAttachment.loadAction=MTLLoadActionLoad; p2.depthAttachment.storeAction=MTLStoreActionDontCare;
        id<MTLRenderCommandEncoder> e2=[cb renderCommandEncoderWithDescriptor:p2];
        [e2 setCullMode:MTLCullModeNone];
        if(wantShade && shadeUsed>0) {
            struct { float w,h; } su={(float)w,(float)h};
            [e2 setRenderPipelineState:shadePipeline]; [e2 setDepthStencilState:depthOffState];
            [e2 setVertexBuffer:shadeRecords offset:0 atIndex:0]; [e2 setVertexBytes:&su length:sizeof(su) atIndex:1];
            [e2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:(NSUInteger)(shadeUsed*3)];
        }
        if(wantOverlay && overlayReqOpaque+overlayReqBlend>0) {
            for(int i=0;i<4;i++) { [e2 setVertexBuffer:overlayBuffers[i] offset:0 atIndex:i]; [e2 setFragmentBuffer:overlayBuffers[i] offset:0 atIndex:i]; }
            [e2 setVertexBuffer:overlayParams offset:0 atIndex:8]; [e2 setFragmentBuffer:overlayParams offset:0 atIndex:8];
            if(overlayReqOpaque>0) {
                [e2 setRenderPipelineState:overlayOpaquePipeline]; [e2 setDepthStencilState:depthState];
                [e2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:(NSUInteger)overlayReqOpaque];
            }
            if(overlayReqBlend>0) {
                [e2 setRenderPipelineState:overlayBlendPipeline]; [e2 setDepthStencilState:depthReadState];
                [e2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:(NSUInteger)overlayReqOpaque vertexCount:(NSUInteger)overlayReqBlend];
            }
        }
        [e2 endEncoding];
    }
    if(wantShade) shadeApplied=1;
    if(wantOverlay) overlayApplied=1;
    shadeReqSrc=NULL; overlayRequested=0;
    // The scene pass, when the effects asked for it for this frame: shadows, lights, moon and snow on the
    // image before it is read back.
    sceneApplied=0;
    if(sceneReqParams && scenePipeline && sceneTex) {
        if(!sceneParams) sceneParams=[dev newBufferWithLength:SCENE_PARAMS*sizeof(float) options:MTLResourceStorageModeShared];
        if(!sceneLights) sceneLights=[dev newBufferWithLength:48*16*sizeof(float) options:MTLResourceStorageModeShared];
        sceneMap0=scene_map(sceneMap0,&sceneMap0Source,sceneReqMap0,SCENE_MAP0);
        sceneMap1=scene_map(sceneMap1,&sceneMap1Source,sceneReqMap1,SCENE_MAP1);
        if(sceneParams && sceneLights && sceneMap0 && sceneMap1) {
            memcpy(sceneParams.contents,sceneReqParams,SCENE_PARAMS*sizeof(float));
            ((float *)sceneParams.contents)[36]=(float)w; ((float *)sceneParams.contents)[37]=(float)h;
            memcpy(sceneLights.contents,sceneReqLights,48*16*sizeof(float));
            id<MTLComputeCommandEncoder> se=[cb computeCommandEncoder];
            [se setComputePipelineState:scenePipeline]; [se setTexture:colorSource atIndex:0]; [se setTexture:inverseTex atIndex:1]; [se setTexture:sceneTex atIndex:2];
            [se setBuffer:sceneParams offset:0 atIndex:0]; [se setBuffer:sceneLights offset:0 atIndex:1]; [se setBuffer:sceneMap0 offset:0 atIndex:2]; [se setBuffer:sceneMap1 offset:0 atIndex:3]; [se setBuffer:fogBuffer offset:0 atIndex:4];
            MTLSize st=MTLSizeMake(16,16,1), sg=MTLSizeMake((w+15)/16,(h+15)/16,1); [se dispatchThreadgroups:sg threadsPerThreadgroup:st]; [se endEncoding];
            colorSource=sceneTex; sceneApplied=1;
        }
    }
    sceneReqParams=NULL;
    id<MTLBlitCommandEncoder> blit=[cb blitCommandEncoder];
    size_t strides[]={rgbaStride,rgbaStride,classStride}, offsets[]={0,depthOffset,classOffset};
    int attachmentCount = params[1] > 0.5f && !detailApplied ? 3 : 2;
    size_t tight=(size_t)w*4;
    BOOL direct=directColor && directDepth && directColorPtr==color && directDepthPtr==depth && directColorBytes>=tight*h && directDepthBytes>=tight*h;
    for(int i=0;i<attachmentCount;i++) {
        id<MTLTexture> from=(i==0?colorSource:ts[i]);
        if(direct && i<2) {
            [blit copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(w,h,1) toBuffer:(i==0?directColor:directDepth) destinationOffset:0 destinationBytesPerRow:tight destinationBytesPerImage:tight*h];
            // the scene pass of the caller compares its depth with the depth as it came back
            if(i==0 || !sceneApplied) continue;
        }
        [blit copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(w,h,1) toBuffer:readback destinationOffset:offsets[i] destinationBytesPerRow:strides[i] destinationBytesPerImage:strides[i]*h];
    }
    [blit endEncoding]; [cb commit]; double t2=now_ms(); [cb waitUntilCompleted]; double t3=now_ms();
    if(cb.status==MTLCommandBufferStatusError) { fprintf(stderr,"drive Metal: %s\n",cb.error.localizedDescription.UTF8String); sceneApplied=0; skyApplied=0; shadeApplied=0; overlayApplied=0; return 0; }
    const uint8_t *pixels=readback.contents;
    BOOL wantClasses=params[1] > 0.5f && !detailApplied;
    if(!direct || wantClasses) for(int y=0;y<h;y++) {
        if(!direct) {
            memcpy(color+(size_t)y*w,pixels+y*rgbaStride,w*4);
            memcpy(depth+(size_t)y*w,pixels+depthOffset+y*rgbaStride,w*4);
        }
        if(wantClasses) memcpy(classes+(size_t)y*w,pixels+classOffset+y*classStride,w);
    }
    depth0Valid=sceneApplied || !direct;
    timings[0]=t1-t0; timings[1]=t2-t1; timings[2]=(cb.GPUEndTime-cb.GPUStartTime)*1000; timings[3]=t3-t2; timings[4]=now_ms()-t3;
    return detailApplied?2:1;
 }
}

// The depth of the last raster pass as it came back from the GPU, before the caller drew over its own
// copy: row y starts at the returned pointer plus y times *strideBytes. NULL before the first frame.
const float *drive_metal_depth0(int32_t *strideBytes) {
    if(!readback || !depth0Valid) return NULL;
    if(strideBytes) *strideBytes=(int32_t)rgbaStride;
    return (const float *)((const uint8_t *)readback.contents+depthOffset);
}
