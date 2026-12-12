import AppKit

/// One row of the menu: a device with its name, link, charge and when it was
/// measured, or a message while there is no device. Every state uses the same
/// fixed layout, so nothing moves when a device falls asleep.
final class DeviceView: NSView {
    enum Content: Equatable {
        case device(Device)
        case message(title: String, detail: String)
    }

    static let width: CGFloat = 280

    var content: Content {
        didSet {
            guard content != oldValue else { return }
            setFrameSize(NSSize(width: Self.width, height: Self.height(of: content)))
            needsDisplay = true
            updateAccessibility()
        }
    }
    /// The clock for the footer; set when the menu opens.
    var now = Date() {
        didSet {
            needsDisplay = true
            updateAccessibility()
        }
    }

    private let inset: CGFloat = 14

    init(_ content: Content) {
        self.content = content
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.height(of: content)))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        updateAccessibility()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var allowsVibrancy: Bool { true }

    private static func height(of content: Content) -> CGFloat {
        if case .device = content { return 86 }
        return 58
    }

    override func draw(_ dirtyRect: NSRect) {
        switch content {
        case .device(let device): draw(device)
        case let .message(title, detail):
            Self.draw(title, font: .systemFont(ofSize: 13, weight: .semibold), color: .labelColor,
                      baseline: 26, x: inset, width: bounds.width - 2 * inset)
            Self.draw(detail, font: .systemFont(ofSize: 11), color: .secondaryLabelColor,
                      baseline: 44, x: inset, width: bounds.width - 2 * inset)
        }
    }

    private func draw(_ device: Device) {
        let stale = device.isStale(at: now)
        let right = bounds.width - inset

        // Charge, right-aligned, on the baseline of the second line.
        let numberFont = Self.rounded(26, .medium)
        let number = NSMutableAttributedString(
            string: device.battery.map { String($0.percent) } ?? "–",
            attributes: [.font: numberFont, .foregroundColor: stale ? NSColor.secondaryLabelColor : .labelColor])
        if device.battery != nil {
            number.append(NSAttributedString(string: " %", attributes: [
                .font: Self.rounded(15, .medium), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        let numberWidth = ceil(number.size().width)
        number.draw(at: NSPoint(x: right - numberWidth, y: 44 - numberFont.ascender))

        // Kind, name and link on the left, cut short before the number.
        let textWidth = right - numberWidth - 10 - inset
        let nameFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        var nameX = inset
        if let glyph = Self.glyph(device.kind) {
            // A fixed slot, so every name starts at the same place.
            let size = glyph.size
            let slot: CGFloat = 18
            glyph.draw(in: NSRect(x: inset + (slot - size.width) / 2, y: 26 - nameFont.capHeight / 2 - size.height / 2,
                                  width: size.width, height: size.height))
            nameX = inset + slot + 4
        }
        Self.draw(device.name, font: nameFont, color: .labelColor,
                  baseline: 26, x: nameX, width: textWidth - (nameX - inset))
        let subtitleFont = NSFont.systemFont(ofSize: 11)
        let dot = NSRect(x: inset, y: 44 - subtitleFont.xHeight / 2 - 3, width: 6, height: 6)
        device.dotColor.setFill()
        NSBezierPath(ovalIn: dot).fill()
        Self.draw(device.subtitle, font: subtitleFont, color: .secondaryLabelColor,
                  baseline: 44, x: dot.maxX + 6, width: textWidth - 12)

        // The gauge.
        let track = NSRect(x: inset, y: 54, width: right - inset, height: 6)
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
        if let battery = device.battery {
            var fill = track
            fill.size.width = max(track.height, track.width * CGFloat(min(battery.percent, 100)) / 100)
            (stale ? NSColor.tertiaryLabelColor : device.levelColor).setFill()
            NSBezierPath(roundedRect: fill, xRadius: 3, yRadius: 3).fill()
        }

        Self.draw(device.footer(at: now), font: .systemFont(ofSize: 11), color: .tertiaryLabelColor,
                  baseline: 76, x: inset, width: right - inset)
    }

    private func updateAccessibility() {
        switch content {
        case .device(let device): setAccessibilityLabel(device.summary + ". " + device.footer(at: now))
        case let .message(title, detail): setAccessibilityLabel(title + ". " + detail)
        }
    }

    /// The kind's symbol, tinted like secondary text.
    private static func glyph(_ kind: Kind) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
            .applying(.init(paletteColors: [.secondaryLabelColor]))
        return NSImage(systemSymbolName: Icons.symbol(kind), accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }

    private static func draw(_ text: String, font: NSFont, color: NSColor, baseline: CGFloat,
                             x: CGFloat, width: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let string = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: style])
        let height = ceil(font.ascender - font.descender + font.leading)
        string.draw(with: NSRect(x: x, y: baseline - font.ascender, width: max(width, 0), height: height),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private static func rounded(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: descriptor, size: size) ?? base
    }
}
