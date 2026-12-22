import AppKit

// Finder draws the two real icons and their labels over the image. The preview
// is a separate QA file and is never put on the disk image.
let directory = URL(fileURLWithPath:CommandLine.arguments[1])
let app = URL(fileURLWithPath:CommandLine.arguments[2])
let width = 680, height = 414
let scale1 = NSSize(width:width,height:height)
let drop = NSImage(contentsOf:directory.appendingPathComponent("silver.png"))!
let appIcon = NSImage(contentsOf:app.appendingPathComponent("Contents/Resources/Speechless.icns"))!
let folderIcon = NSWorkspace.shared.icon(forFile:"/Applications")
func render(_ scale:Int, _ preview:Bool) throws {
    let image = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:width*scale,pixelsHigh:height*scale,
        bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,
        bytesPerRow:0,bitsPerPixel:0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:image)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x:CGFloat(scale),y:CGFloat(scale))
    ctx.interpolationQuality = .high
    let canvas = CGRect(origin:.zero,size:scale1)
    NSGradient(colors:[.white,NSColor(white:0.967,alpha:1),NSColor(white:0.895,alpha:1)])!
        .draw(in:canvas,relativeCenterPosition:NSPoint(x:-0.1,y:0.25))
    func text(_ s:String, x:CGFloat=340, top:CGFloat, size:CGFloat, weight:NSFont.Weight, ink:CGFloat, kern:CGFloat) {
        let string=NSAttributedString(string:s,attributes:[.font:NSFont.systemFont(ofSize:size,weight:weight),
                                    .foregroundColor:NSColor(white:ink,alpha:1),.kern:kern])
        string.draw(at:NSPoint(x:x-string.size().width/2,y:414-top-string.size().height))
    }
    func metal(x:CGFloat,y:CGFloat,side:CGFloat,turn:CGFloat,stretch:CGFloat=1) {
        ctx.saveGState()
        ctx.translateBy(x:x,y:414-y)
        ctx.rotate(by:turn)
        ctx.scaleBy(x:stretch,y:1)
        ctx.setShadow(offset:CGSize(width:0,height:-side*CGFloat(scale)*0.046),
                      blur:side*CGFloat(scale)*0.055,color:NSColor.black.withAlphaComponent(0.22).cgColor)
        drop.draw(in:NSRect(x:-side/2,y:-side/2,width:side,height:side))
        ctx.restoreGState()
    }
    metal(x:646,y:5,side:257,turn:0.18,stretch:1.23)
    metal(x:550,y:102,side:33,turn:1.12)
    metal(x:592,y:112,side:13,turn:2.3)
    metal(x:17,y:392,side:219,turn:-2.64,stretch:1.26)
    metal(x:116,y:308,side:27,turn:0.76)
    metal(x:66,y:287,side:11,turn:-1.2)
    text("Speechless",top:40,size:43,weight:.bold,ink:0.045,kern:-1.95)
    text("Drag Speechless into Applications.",top:101,size:17,weight:.regular,ink:0.25,kern:-0.28)
    let line=NSBezierPath()
    line.move(to:NSPoint(x:301,y:201));line.line(to:NSPoint(x:379,y:201))
    line.move(to:NSPoint(x:362,y:218));line.line(to:NSPoint(x:379,y:201));line.line(to:NSPoint(x:362,y:184))
    line.lineWidth=4.0
    line.lineCapStyle = .round
    line.lineJoinStyle = .round
    NSColor(white:0.17,alpha:1).setStroke()
    line.stroke()
    text("Open Speechless and allow access when prompted.",top:348,size:15,weight:.medium,ink:0.34,kern:-0.12)
    if preview {
        for (x,icon,name) in [(CGFloat(184),appIcon,"Speechless"),(CGFloat(496),folderIcon,"Applications")] {
            icon.draw(in:NSRect(x:x-60,y:141,width:120,height:120))
            text(name,x:x,top:277,size:14,weight:.medium,ink:0.1,kern:0)
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    image.size = scale1
    let name = preview ? "Preview.png" : scale==2 ? "Install@2x.png" : "Install.png"
    try image.representation(using:.png,properties:[:])!.write(to:directory.appendingPathComponent(name))
}
try render(1,false)
try render(2,false)
try render(2,true)
