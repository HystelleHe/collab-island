// 生成 App 图标（不用任何厂商 logo）：深色圆角方块 + 顶部"刘海" + 三颗由发光线串起来的光点
import AppKit
let out = CommandLine.arguments[1]
func draw(_ s: CGFloat) -> NSImage {
    let img = NSImage(size: NSSize(width: s, height: s)); img.lockFocus()
    let ctx = NSGraphicsContext.current!.cgContext
    let r = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    let tile = NSBezierPath(roundedRect: r, xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(colors: [NSColor(white: 0.16, alpha: 1), NSColor(white: 0.03, alpha: 1)])!.draw(in: tile, angle: -90)
    // 刘海
    NSColor.black.setFill()
    NSBezierPath(roundedRect: NSRect(x: s * 0.36, y: s * 0.72, width: s * 0.28, height: s * 0.1), xRadius: s * 0.04, yRadius: s * 0.04).fill()
    let ys = s * 0.45
    let pts: [(CGFloat, NSColor)] = [(0.3, NSColor(red: 0.78, green: 0.49, blue: 1, alpha: 1)), (0.5, NSColor(red: 0.91, green: 0.53, blue: 0.37, alpha: 1)), (0.7, NSColor(white: 0.92, alpha: 1))]
    // 发光连线
    ctx.saveGState(); ctx.setShadow(offset: .zero, blur: s * 0.04, color: NSColor(white: 1, alpha: 0.6).cgColor)
    let line = NSBezierPath(); line.move(to: NSPoint(x: s * 0.3, y: ys)); line.line(to: NSPoint(x: s * 0.7, y: ys)); line.lineWidth = s * 0.012
    NSColor(white: 1, alpha: 0.55).setStroke(); line.stroke(); ctx.restoreGState()
    for (x, c) in pts {
        ctx.saveGState(); ctx.setShadow(offset: .zero, blur: s * 0.08, color: c.cgColor)
        c.setFill(); let d = x == 0.5 ? s * 0.11 : s * 0.08
        NSBezierPath(ovalIn: NSRect(x: s * x - d / 2, y: ys - d / 2, width: d, height: d)).fill(); ctx.restoreGState()
    }
    img.unlockFocus(); return img
}
let set = out + ".iconset"
try? FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for (px, name) in [(16,"16x16"),(32,"16x16@2x"),(32,"32x32"),(64,"32x32@2x"),(128,"128x128"),(256,"128x128@2x"),(256,"256x256"),(512,"256x256@2x"),(512,"512x512"),(1024,"512x512@2x")] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(CGFloat(px)).draw(in: NSRect(x: 0, y: 0, width: px, height: px)); NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(set)/icon_\(name).png"))
}
print("ok")
