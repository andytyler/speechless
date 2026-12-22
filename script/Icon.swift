import AppKit
// A single mercury drop reflects the ceiling lights and a dark studio horizon.
// Generate one antialiased master, then let Core Graphics resample each icon size.
func droplet() -> CGImage {
    let side=800
    var pixels=[UInt8](repeating:0,count:side*side*2)
    func clamp(_ x:Double) -> Double { min(1,max(0,x)) }
    func band(_ x:Double,_ w:Double) -> Double { exp(-x*x/(w*w)) }
    func smooth(_ x:Double) -> Double { let a=clamp(x); return a*a*(3-2*a) }
    for j in 0..<side {
        for i in 0..<side {
            let x=(Double(i)+0.5-400)/302, y=(Double(j)+0.5-400)/302
            // Distort the surface in the image plane. Use its Jacobian for normals.
            let u=x + 0.14*x*y + 0.07*(x*x-y*y)
            let v=y + 0.078*(x*x-y*y) - 0.12*x*y + 0.07*x
            let depth=1-u*u-v*v
            if depth <= 0 {continue}
            let z=sqrt(depth)
            let nx=u*(1+0.14*y+0.14*x)+v*(0.156*x-0.12*y+0.07)
            let ny=u*(0.14*x-0.14*y)+v*(1-0.156*y-0.12*x)
            let k=2*z/(nx*nx+ny*ny+depth)
            let rx=k*nx, ry=k*ny, rz=k*z-1
            let h=ry+0.25*sin(rx*3.5+rz*1.7)+0.28*rx-0.08
            var l=0.042+0.52*smooth(-h*2.3)+0.61*smooth((h-0.18)*1.65)
            l+=0.47*band(h+0.24,0.135)+0.54*band(h+0.12,0.014)
            l+=0.42*band(h-0.52,0.048)+0.32*band(h-0.42,0.019)
            l*=1-0.84*band(rx+0.84,0.17)
            l+=0.76*band(rx-0.86,0.1)+0.68*band(rx+0.96,0.05)
            l+=0.68*band(ry+0.75-0.14*rx,0.12)*smooth(0.6-rx)
            l+=0.79*band(z-0.13,0.07)+0.22*band(z-0.30,0.032)
            let index=(j*side+i)*2
            let alpha=clamp(depth*151)
            pixels[index]=UInt8(255*clamp(l)*alpha)
            pixels[index+1]=UInt8(255*alpha)
        }
    }
    return CGImage(width:side,height:side,bitsPerComponent:8,bitsPerPixel:16,
                   bytesPerRow:side*2,space:CGColorSpaceCreateDeviceGray(),
                   bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider:CGDataProvider(data:Data(pixels) as CFData)!,decode:nil,
                   shouldInterpolate:true,intent:.defaultIntent)!
}
let silver=droplet()
let folder=URL(fileURLWithPath:CommandLine.arguments[1])
if CommandLine.arguments.contains("--installer") {
    try NSBitmapImageRep(cgImage:silver).representation(using:.png,properties:[:])!
        .write(to:folder.appendingPathComponent("silver.png"))
    exit(0)
}
for n in [16,32,128,256,512] {
    for m in [1,2] {
        let size=n*m
        let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:size,pixelsHigh:size,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:bitmap)
        let ctx=NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x:CGFloat(size)/1024,y:CGFloat(size)/1024)
        let bg=NSBezierPath(roundedRect:NSRect(x:90,y:90,width:844,height:844),xRadius:191,yRadius:191)
        let shadow=NSShadow()
        shadow.shadowColor=NSColor.black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius=CGFloat(size)*0.026
        shadow.shadowOffset=NSSize(width:0,height:-CGFloat(size)*0.015)
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        NSColor.black.setFill();bg.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting:NSColor(white:0.205,alpha:1),ending:NSColor(white:0.042,alpha:1))!.draw(in:bg,angle:-90)
        bg.lineWidth=5
        NSColor.white.withAlphaComponent(0.15).setStroke();bg.stroke()
        ctx.interpolationQuality = .high
        ctx.setShadow(offset: CGSize(width:0,height:-CGFloat(size)*0.038),
                      blur:CGFloat(size)*0.036,color:NSColor.black.withAlphaComponent(0.90).cgColor)
        ctx.draw(silver,in:CGRect(x:142,y:154,width:740,height:740))
        NSGraphicsContext.restoreGraphicsState()
        try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent("icon_\(n)x\(n)\(m==2 ? "@2x" : "").png"))
    }
}
