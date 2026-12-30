import AppKit
let dst=URL(fileURLWithPath:CommandLine.arguments[1])
for n in [16,32,128,256,512] {
    for scale in [1,2] {
        let x=n*scale
        let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:x,pixelsHigh:x,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:rep)
        let factor=CGFloat(x)/1024
        NSGraphicsContext.current!.cgContext.scaleBy(x:factor,y:factor)
        let bg=NSBezierPath(roundedRect:NSRect(x:86,y:86,width:852,height:852),xRadius:191,yRadius:191)
        NSGradient(starting:NSColor(srgbRed:0.14,green:0.70,blue:0.66,alpha:1),ending:NSColor(srgbRed:0.01,green:0.30,blue:0.40,alpha:1))!.draw(in:bg,angle:295)
        for (r,opacity) in [(CGRect(x:221,y:284,width:254,height:456),1.0),(CGRect(x:523,y:284,width:280,height:204),0.6),(CGRect(x:523,y:536,width:280,height:204),0.9)] {
            NSColor.white.withAlphaComponent(opacity).setFill()
            NSBezierPath(roundedRect:r,xRadius:41,yRadius:41).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        try rep.representation(using:.png,properties:[:])!.write(to:dst.appendingPathComponent("icon_\(n)x\(n)"+(scale==2 ? "@2x":"")+".png"))
    }
}
