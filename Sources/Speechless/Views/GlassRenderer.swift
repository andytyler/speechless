import Foundation
import CoreGraphics
import Metal

protocol GlassRendering {
    func render(_ pose: SIMD4<Float>, _ state: SIMD4<Float>) -> CGImage?
}

/// Render into a shared RGBA buffer. Only one frame is ever in flight.
/// The droplet profile and reflected studio lights are procedural.
final class GlassRenderer: GlassRendering {
    private let kernel: MTLComputePipelineState
    private let queue: MTLCommandQueue
    private let buffer: MTLBuffer
    private let width = 456, height = 222
    enum Problem: Error { case unavailable }
    init() throws {
        guard let device=MTLCreateSystemDefaultDevice(),let q=device.makeCommandQueue(),
              let output=device.makeBuffer(length:width*height*4,options:.storageModeShared) else { throw Problem.unavailable }
        buffer=output
        queue=q
        let library=try device.makeLibrary(source:Self.shader,options:nil)
        guard let function=library.makeFunction(name:"glass") else {throw Problem.unavailable}
        kernel=try device.makeComputePipelineState(function:function)
    }
    func render(_ pose: SIMD4<Float>, _ state: SIMD4<Float>) -> CGImage? {
        guard let cmd=queue.makeCommandBuffer(),let enc=cmd.makeComputeCommandEncoder() else {return nil}
        var p=pose, s=state
        enc.setComputePipelineState(kernel)
        enc.setBuffer(buffer,offset:0,index:0)
        enc.setBytes(&p,length:16,index:1)
        enc.setBytes(&s,length:16,index:2)
        enc.dispatchThreads(.init(width:width,height:height,depth:1),threadsPerThreadgroup:.init(width:16,height:8,depth:1))
        enc.endEncoding()
        // A stalled GPU must not block every subsequent capture. The caller
        // discards this renderer (including its buffer) after any failure.
        let done = DispatchSemaphore(value: 0)
        cmd.addCompletedHandler { _ in done.signal() }
        cmd.commit()
        guard done.wait(timeout: .now()+1) == .success, cmd.status == .completed,
              let provider=CGDataProvider(data:Data(bytes:buffer.contents(),count:width*height*4) as CFData) else {return nil}
        return CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
    }
    private static let shader = #"""
    #include <metal_stdlib>
    using namespace metal;

    float gauss(float x, float w) { float u=x/w; return exp(-u*u); }
    float2 rot(float2 p,float a){ float c=cos(a),s=sin(a);return float2(c*p.x-s*p.y,s*p.x+c*p.y); }
    float smin(float a,float b,float radius) {
        float d=max(0.0,radius-abs(a-b));
        return min(a,b)-d*d/(4.0*radius);
    }
    // All dimensions in points. A sheet along the bezel, the meniscus, and
    // the lower lobe share a single smooth surface and reflection field.
    float surface(float2 p, float4 pose, float4 state) {
        float t=pose.w, k=pose.z, u=state.z;
        // A wide film of metal collects at the rim before gravity draws
        // the centre out. Its shoulders narrow as the drop gains depth.
        float film=1.0-smoothstep(0.11,0.59,u);
        p.x*=1.0-0.54*film;
        float advance=smoothstep(0.0,0.79,u);
        float stretch=sin(u*3.141593);
        float drop=advance*(32.0+5.4*pose.y+1.15*sin(t*1.72)+2.2*k)
                  +4.5*sin(6.283185*u-3.141593)*advance;
        float x=(26.0*pose.x+1.2*sin(t*1.4))*advance;
        // Pinch at the narrowest part of the neck, then let the free drop
        // rebound. At full separation the bezel cannot affect its silhouette.
        float split=state.w;
        float free=smoothstep(0.25,1.0,split);
        float rest=37.5+4.4*pose.y+1.65*sin(1.72*t)+0.8*k;
        drop=mix(drop,rest,free)+2.7*sin(split*3.141593);
        float2 q=p-float2(x,drop);
        float theta=atan2(q.y,q.x);
        float radius=(19.6+2.8*k)*smoothstep(-0.16,0.74,u);
        radius*=1.0+smoothstep(1.0,21.0,length(q))*((0.068+0.065*k)*sin(3.0*theta+t*1.52+pose.x)
                    +(0.042+0.029*k)*cos(2.0*theta-t*1.23)
                    +0.023*sin(5.0*theta-0.88*t));
        q.x*=1.0+0.18*stretch;
        float lobe=length(q)-radius;
        float a=saturate(p.y/max(1.0,drop));
        float stem=x*mix(0.24,1.0,smoothstep(0.0,0.98,a));
        float throat=8.4+1.7*sin(t*1.46)+2.9*k+7.0*stretch;
        float2 axis=float2(p.x-stem,max(0.0,p.y-drop));
        float neck=sqrt(dot(axis,axis)+49.0)-sqrt(throat*throat+49.0);
        float pinch=gauss(p.y-6.0,7.1);
        neck+=split*(7.0+14.0*pinch)+26.0*free;
        float body=smin(neck,lobe,10.0);
        // The flat top blends into the hardware and widens around the neck.
        float sheet=p.y+1.35+0.006*pow(abs(p.x-x*0.24),2.0);
        sheet+=free*18.0;
        float dist=smin(sheet,body,mix(32.0+13.0*stretch,2.0,split));
        dist=mix(dist,lobe,free);
        dist+=max(0.0,1.0-u*4.0)*17.0;
        float radial=saturate(1.0+dist/20.0);
        float z=sqrt(1.0-radial*radial);
        return z*(1.0+0.082*sin(0.19*p.x+t+pose.x)*cos(p.y*0.16-t*0.76));
    }
    float3 radiance(float2 p,float4 pose,float4 state,float z){
        float t=pose.w;
        float2 lean=pose.xy;
        float dx=surface(p+float2(0.16,0),pose,state)-surface(p-float2(0.16,0),pose,state);
        float dy=surface(p+float2(0,0.16),pose,state)-surface(p-float2(0,0.16),pose,state);
        float3 n=normalize(float3(-dx,-dy,0.016));
        float3 eye=normalize(float3(lean*0.43,1.0));
        float3 r=reflect(-eye,n);
        float fres=pow(1.0-saturate(dot(n,eye)),2.1);
        // A black studio with a curved white cyclorama and two narrow softboxes.
        // Offset the horizon independently of the shell as the viewer moves.
        float2 v=rot(r.xy,0.24+lean.x*0.24+sin(t*0.52)*0.13);
        float h=v.y+0.23*sin(3.3*v.x+0.6*t+lean.x)-0.22*r.z+0.14*lean.y;
        float light=0.055+0.095*(1.0-z);
        light+=0.75*smoothstep(0.0,0.11,-h)*(0.54+0.46*cos(6.0*h+1.45));
        light+=0.25*gauss(h+0.09,0.09);
        light+=0.65*gauss(h-0.68,0.26);
        light+=0.28*gauss(h-0.5,0.045);
        light*=1.0-0.79*smoothstep(0.26,0.32,v.x)*(1.0-smoothstep(0.55,0.67,v.x))*smoothstep(0.0,0.3,-h);
        light+=0.95*gauss(v.x+0.84,0.092)*smoothstep(-0.42,0.0,r.z);
        light+=0.91*gauss(v.x-0.81,0.055)*smoothstep(-0.2,0.22,r.z);
        light+=0.78*gauss(r.z+0.66,0.09);
        light+=0.75*gauss(z-0.19,0.10);
        light+=0.47*fres;
        light+=0.08*state.x;
        light*=mix(smoothstep(0.6,11.5,p.y),1.0,state.w);
        return float3(min(light,0.90)+0.10*(1.0-exp(-max(light-0.9,0.0)*10.0)));
    }
    kernel void glass(device uchar4 *out [[buffer(0)]], constant float4 &pose [[buffer(1)]],
                      constant float4 &state [[buffer(2)]], uint2 gid [[thread_position_in_grid]]){
        float2 p=(float2(gid)+0.5)/3.0-float2(76.0,0.0);
        float z=surface(p,pose,state);
        float alpha=smoothstep(0.0,0.16,z)*smoothstep(0.0,0.10,state.z);
        float3 rgb=alpha>0.0 ? radiance(p,pose,state,z):float3(0.0);
        // A red strip light sweeps down the chrome once, preserving the
        // darkest reflections and the white specular highlights.
        float age=state.y;
        if (age>0.0 && alpha>0.0) {
            float beam=gauss(p.y+0.25*p.x-mix(5.0,64.0,smoothstep(0.0,0.94,age)),16.0);
            float pulse=smoothstep(0.0,0.12,age)*(1.0-smoothstep(0.28,1.0,age));
            float l=rgb.r;
            float shine=smoothstep(0.74,1.0,l);
            float3 fire=float3(l+(1.0-l)*smoothstep(0.035,0.34,l),
                               l*(0.10+0.86*shine), l*(0.08+0.87*shine));
            rgb=mix(rgb,fire,pulse*(0.52+0.48*beam));
        }
        out[gid.y*456+gid.x]=uchar4(saturate(float4(rgb*alpha,alpha))*255.0+0.5);
    }
    """#
}
