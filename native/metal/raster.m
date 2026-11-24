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
// Returns zero on failure so the caller can render the same frame on CPU.
int drive_metal_raster(int w,int h,const float *src,const int32_t *counts,int threads,int cap,uint32_t *color,float *depth,uint8_t *classes,const float *fog,const uint32_t *detail,const float *params,const float *detailParams) {
 @autoreleasepool {
    if(w<=0||h<=0||!init()) return 0;
    double t0=now_ms();
    size_t used=0;
    for(int t=0;t<threads;t++) used+=(size_t)counts[t*16];
    if(width!=w||height!=h) { width=w; height=h; colorTex=texture(MTLPixelFormatRGBA8Unorm,NO); inverseTex=texture(MTLPixelFormatR32Float,NO); classTex=texture(MTLPixelFormatR8Uint,NO); depthTex=texture(MTLPixelFormatDepth32Float,YES);
        MTLTextureDescriptor *dd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO]; dd.usage=MTLTextureUsageShaderWrite; dd.storageMode=MTLStorageModePrivate; detailColorTex=[dev newTextureWithDescriptor:dd];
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
    p.depthAttachment.texture=depthTex; p.depthAttachment.loadAction=MTLLoadActionClear; p.depthAttachment.storeAction=MTLStoreActionDontCare; p.depthAttachment.clearDepth=0;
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
    id<MTLBlitCommandEncoder> blit=[cb blitCommandEncoder];
    size_t strides[]={rgbaStride,rgbaStride,classStride}, offsets[]={0,depthOffset,classOffset};
    int attachmentCount = params[1] > 0.5f && !detailApplied ? 3 : 2;
    for(int i=0;i<attachmentCount;i++) [blit copyFromTexture:(i==0&&detailApplied?detailColorTex:ts[i]) sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(w,h,1) toBuffer:readback destinationOffset:offsets[i] destinationBytesPerRow:strides[i] destinationBytesPerImage:strides[i]*h];
    [blit endEncoding]; [cb commit]; double t2=now_ms(); [cb waitUntilCompleted]; double t3=now_ms();
    if(cb.status==MTLCommandBufferStatusError) { fprintf(stderr,"drive Metal: %s\n",cb.error.localizedDescription.UTF8String); return 0; }
    const uint8_t *pixels=readback.contents;
    for(int y=0;y<h;y++) {
        memcpy(color+(size_t)y*w,pixels+y*rgbaStride,w*4);
        memcpy(depth+(size_t)y*w,pixels+depthOffset+y*rgbaStride,w*4);
        if(params[1] > 0.5f && !detailApplied) memcpy(classes+(size_t)y*w,pixels+classOffset+y*classStride,w);
    }
    timings[0]=t1-t0; timings[1]=t2-t1; timings[2]=(cb.GPUEndTime-cb.GPUStartTime)*1000; timings[3]=t3-t2; timings[4]=now_ms()-t3;
    return detailApplied?2:1;
 }
}
