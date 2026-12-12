import AppKit

enum Icons {
    /// The menu bar icon. A mouse fills up with its charge; other devices
    /// show their symbol and a small level bar. A bolt while charging. A
    /// template image, so the menu bar tints it for any wallpaper.
    static func status(kind: Kind, percent: Int?, charging: Bool) -> NSImage {
        let symbol = kind == .mouse ? nil : NSImage(systemSymbolName: Self.symbol(kind), accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        let body = symbol.map { NSSize(width: ceil($0.size.width) + 7, height: 18) } ?? NSSize(width: 12, height: 18)
        let size = NSSize(width: body.width + (charging ? 7 : 0), height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.set()
            if let symbol {
                let box = NSRect(x: 0, y: (18 - symbol.size.height) / 2, width: symbol.size.width,
                                 height: symbol.size.height)
                symbol.draw(in: box)
                level(in: NSRect(x: body.width - 5, y: 2.5, width: 5, height: 13), percent: percent)
            } else {
                drawMouse(in: NSRect(x: 1, y: 1, width: 10, height: 16), percent: percent, lineWidth: 1.2)
            }
            if charging { bolt(in: NSRect(x: body.width + 1, y: 3.5, width: 5.5, height: 11)).fill() }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// SF Symbol of each kind of device.
    static func symbol(_ kind: Kind) -> String {
        switch kind {
        case .mouse: return "computermouse"
        case .keyboard: return "keyboard"
        case .headset: return "headphones"
        case .other: return "dot.radiowaves.left.and.right"
        }
    }

    /// A small upright bar that fills from the bottom.
    private static func level(in rect: NSRect, percent: Int?) {
        let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 1.5, yRadius: 1.5)
        outline.lineWidth = 1
        outline.stroke()
        guard let percent, percent > 0 else { return }
        let well = rect.insetBy(dx: 1.5, dy: 1.5)
        NSRect(x: well.minX, y: well.minY, width: well.width,
               height: max(1, well.height * CGFloat(min(percent, 100)) / 100)).fill()
    }

    /// The outline, the wheel, and a fill from the bottom up to the wheel.
    /// Draws in the current color; `rect` is the mouse's outer bounds.
    static func drawMouse(in rect: NSRect, percent: Int?, lineWidth: CGFloat) {
        let unit = rect.width / 10
        let shell = NSBezierPath(roundedRect: rect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2),
                                 xRadius: rect.width / 2 - lineWidth / 2, yRadius: rect.width / 2 - lineWidth / 2)
        shell.lineWidth = lineWidth
        shell.stroke()

        let wheel = NSRect(x: rect.midX - 0.6 * unit, y: rect.maxY - 5.6 * unit, width: 1.2 * unit, height: 3 * unit)
        NSBezierPath(roundedRect: wheel, xRadius: wheel.width / 2, yRadius: wheel.width / 2).fill()

        guard let percent, percent > 0 else { return }
        let inset = lineWidth + 1.1 * unit
        let well = NSRect(x: rect.minX + inset, y: rect.minY + inset,
                          width: rect.width - 2 * inset, height: wheel.minY - 1.2 * unit - rect.minY - inset)
        let level = well.height * CGFloat(min(percent, 100)) / 100
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: well, xRadius: well.width / 2, yRadius: well.width / 2).addClip()
        NSRect(x: well.minX, y: well.minY, width: well.width, height: max(level, unit)).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    static func bolt(in rect: NSRect) -> NSBezierPath {
        let points: [(CGFloat, CGFloat)] = [(0.62, 1), (0, 0.42), (0.45, 0.42), (0.34, 0), (1, 0.6), (0.55, 0.6)]
        let path = NSBezierPath()
        for (i, point) in points.enumerated() {
            let p = NSPoint(x: rect.minX + point.0 * rect.width, y: rect.minY + point.1 * rect.height)
            if i == 0 { path.move(to: p) } else { path.line(to: p) }
        }
        path.close()
        return path
    }

    /// The Finder icon: the same mouse, white on a dark green tile.
    static func drawAppIcon(in rect: NSRect) {
        let s = rect.width / 1024
        let tile = NSBezierPath(roundedRect: NSRect(x: rect.minX + 100 * s, y: rect.minY + 100 * s,
                                                    width: 824 * s, height: 824 * s),
                                xRadius: 185 * s, yRadius: 185 * s)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
        shadow.shadowBlurRadius = 24 * s
        shadow.shadowColor = NSColor(white: 0, alpha: 0.3)
        shadow.set()
        NSColor.black.setFill()
        tile.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(colors: [NSColor(srgbRed: 0.05, green: 0.13, blue: 0.16, alpha: 1),
                            NSColor(srgbRed: 0.06, green: 0.36, blue: 0.30, alpha: 1)])?
            .draw(in: tile, angle: 70)

        let mouse = NSRect(x: rect.midX - 190 * s, y: rect.minY + 208 * s, width: 380 * s, height: 608 * s)
        NSColor.white.set()
        drawMouse(in: mouse, percent: nil, lineWidth: 34 * s)
        NSColor(srgbRed: 0.36, green: 0.88, blue: 0.62, alpha: 1).set()
        let unit = mouse.width / 10
        let inset = 34 * s + 1.1 * unit
        let wheelBottom = mouse.maxY - 5.6 * unit
        let well = NSRect(x: mouse.minX + inset, y: mouse.minY + inset, width: mouse.width - 2 * inset,
                          height: wheelBottom - 1.2 * unit - mouse.minY - inset)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: well, xRadius: well.width / 2, yRadius: well.width / 2).addClip()
        NSRect(x: well.minX, y: well.minY, width: well.width, height: well.height * 0.72).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}
