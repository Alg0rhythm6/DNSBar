import AppKit

// 用法：make-icon <iconset 目录> <预览图>
func bitmap(_ width: Int, _ height: Int, _ draw: (CGContext) -> Void) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    draw(context)
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}
let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        try bitmap(pixels, pixels) { Brand.drawAppIcon($0, size: CGFloat(pixels)) }
            .write(to: output.appendingPathComponent("icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"))
    }
}
// 预览：大图、小尺寸，以及放大的菜单栏图标。
try bitmap(900, 420) { context in
    context.setFillColor(CGColor(gray: 0.93, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 900, height: 420))
    context.saveGState(); context.translateBy(x: 10, y: 10); Brand.drawAppIcon(context, size: 400); context.restoreGState()
    for (x, size) in [(430, 128), (570, 64), (650, 32), (700, 16)] {
        context.saveGState(); context.translateBy(x: CGFloat(x), y: 260); Brand.drawAppIcon(context, size: CGFloat(size)); context.restoreGState()
    }
    for (x, icon) in [(440, Brand.idleMenuIcon), (600, Brand.activeMenuIcon)] { icon.draw(in: NSRect(x: x, y: 60, width: 130, height: 130)) }
    for (x, icon) in [(760, Brand.idleMenuIcon), (810, Brand.activeMenuIcon)] { icon.draw(in: NSRect(x: x, y: 110, width: 36, height: 36)) }
}.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
