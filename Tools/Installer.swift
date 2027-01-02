// Logical points match the Finder window in dmg.py. Finder draws icons and filenames.
import AppKit

let canvas = NSSize(width: 640, height: 400)
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1280, pixelsHigh: 800,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
bitmap.size = canvas
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
func color(_ rgb: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16)/255, green: CGFloat(rgb >> 8 & 255)/255,
            blue: CGFloat(rgb & 255)/255, alpha: alpha)
}
let cream = color(0xfff1db), amber = color(0xff952d)
let bounds = NSRect(origin: .zero, size: canvas)
NSGradient(starting: color(0x162e4b), ending: color(0x091426))!.draw(in: bounds, angle: -90)
func label(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ ink: NSColor) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [
        .font: NSFont.systemFont(ofSize:size,weight:weight), .foregroundColor: ink])
}
func bars(_ x: CGFloat, _ y: CGFloat, _ heights: [CGFloat], _ ink: NSColor) {
    ink.setFill()
    for (i,h) in heights.enumerated() {
        NSBezierPath(roundedRect: NSRect(x:x+CGFloat(i)*7,y:y-h/2,width:4,height:h),
                     xRadius:2,yRadius:2).fill()
    }
}
let title = label("GameDub", 33, .bold, cream)
let left = (640-title.size().width)/2
title.draw(at:NSPoint(x:left,y:341-title.size().height/2))
let levels:[CGFloat] = [4,9,16,8,22,34,18,12,24,10,5]
bars(left-94,340,levels,color(0x58d8f9))
bars(640-left+20,340,levels.reversed(),amber)
for x:CGFloat in [155,485] {
    let area=NSRect(x:x-91,y:102,width:182,height:185)
    let card=NSBezierPath(roundedRect:area,xRadius:30,yRadius:30)
    color(0x77b5ed,0.085).setFill()
    card.fill()
    color(0xbfe5ff,0.18).setStroke()
    card.stroke()
    // Midtone preserves contrast for both black and white Finder text.
    color(0x8798a9).setFill()
    NSBezierPath(roundedRect:NSRect(x:x-78,y:109,width:156,height:30),xRadius:13,yRadius:13).fill()
}
let arrow=NSBezierPath()
arrow.move(to:NSPoint(x:278,y:197))
arrow.line(to:NSPoint(x:362,y:197))
arrow.move(to:NSPoint(x:342,y:217))
arrow.line(to:NSPoint(x:362,y:197))
arrow.line(to:NSPoint(x:342,y:177))
arrow.lineCapStyle = .round
arrow.lineJoinStyle = .round
arrow.lineWidth = 7
amber.setStroke()
arrow.stroke()
let hint=label("Перетащите GameDub в папку «Программы»",18,.medium,cream)
hint.draw(at:NSPoint(x:(640-hint.size().width)/2,y:52))
for i in 0..<106 {
    let t=Double(i)
    let h=5+abs(sin(t*0.24)*cos(t*0.083))*26
    let ink=i<53 ? color(0x3fd5ff,0.4) : color(0xff9428,0.46)
    bars(3+t*6,12,[h],ink)
}
try bitmap.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
