import AppKit

/// App 和菜单栏共用的标志：盾牌里一个查询分成两条线路。坐标为 100×100，原点在左下。
enum Brand {
    static var shield: CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 50, y: 97))
        path.addCurve(to: CGPoint(x: 89, y: 83), control1: CGPoint(x: 61, y: 89), control2: CGPoint(x: 74, y: 84))
        path.addLine(to: CGPoint(x: 89, y: 52))
        path.addCurve(to: CGPoint(x: 50, y: 3), control1: CGPoint(x: 89, y: 28), control2: CGPoint(x: 73, y: 11))
        path.addCurve(to: CGPoint(x: 11, y: 52), control1: CGPoint(x: 27, y: 11), control2: CGPoint(x: 11, y: 28))
        path.addLine(to: CGPoint(x: 11, y: 83))
        path.addCurve(to: CGPoint(x: 50, y: 97), control1: CGPoint(x: 26, y: 84), control2: CGPoint(x: 39, y: 89))
        path.closeSubpath()
        return path
    }

    static func drawFork(_ context: CGContext, line: CGFloat, node: CGFloat) {
        let start = CGPoint(x: 28, y: 54), ends = [CGPoint(x: 70, y: 70), CGPoint(x: 70, y: 38)]
        context.setLineWidth(line)
        context.setLineCap(.round)
        for end in ends {
            context.move(to: start)
            context.addCurve(to: end, control1: CGPoint(x: 52, y: start.y), control2: CGPoint(x: 44, y: end.y))
        }
        context.strokePath()
        for point in [start] + ends {
            context.fillEllipse(in: CGRect(x: point.x - node, y: point.y - node, width: node * 2, height: node * 2))
        }
    }

    /// 模板图像，由系统按菜单栏的明暗着色。
    private static func menuIcon(filled: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: rect.width / 100, y: rect.height / 100)
            // 给描边留出边距，避免顶部被裁掉。
            context.translateBy(x: 50, y: 50); context.scaleBy(x: 0.92, y: 0.92); context.translateBy(x: -50, y: -50)
            context.addPath(shield)
            if filled {
                context.fillPath()
                context.setBlendMode(.clear)
                drawFork(context, line: 8, node: 9.5)
            } else {
                context.setLineWidth(7)
                context.setLineJoin(.round)
                context.strokePath()
                context.translateBy(x: 50, y: 54); context.scaleBy(x: 0.82, y: 0.82); context.translateBy(x: -50, y: -54)
                drawFork(context, line: 8, node: 9.5)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
    static let activeMenuIcon = menuIcon(filled: true)
    static let idleMenuIcon = menuIcon(filled: false)

    /// 按 macOS 图标网格绘制：1024 画布，824 的圆角底板。
    static func drawAppIcon(_ context: CGContext, size: CGFloat) {
        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor { CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1) }
        let deep = color(22, 62, 158)
        context.saveGState()
        context.scaleBy(x: size / 1024, y: size / 1024)
        context.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil))
        context.clip()
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color(38, 190, 214), color(35, 98, 214), deep] as CFArray, locations: [0, 0.6, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: 260, y: 924), end: CGPoint(x: 764, y: 100), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.translateBy(x: 232, y: 226)
        context.scaleBy(x: 5.6, y: 5.6)
        context.setFillColor(color(255, 255, 255))
        context.addPath(shield)
        context.fillPath()
        context.setFillColor(deep)
        context.setStrokeColor(deep)
        drawFork(context, line: 6.5, node: 8.5)
        context.restoreGState()
    }
}
