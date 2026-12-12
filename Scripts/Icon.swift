import AppKit

/// Writes LogiBar.icns: PNGs at every size, drawn by Icons.drawAppIcon.
@main
struct Icon {
    static func main() throws {
        // Each ICNS element is a four-byte type, a big-endian length and a PNG.
        func chunk(_ type: String, _ payload: Data) -> Data {
            var length = UInt32(payload.count + 8).bigEndian
            return Data(type.utf8) + withUnsafeBytes(of: &length) { Data($0) } + payload
        }
        let sizes = [(16, "icp4"), (32, "icp5"), (64, "icp6"), (128, "ic07"), (256, "ic08"),
                     (512, "ic09"), (1024, "ic10"), (32, "ic11"), (64, "ic12"), (256, "ic13"), (512, "ic14")]
        var icon = Data()
        for (pixels, type) in sizes {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            Icons.drawAppIcon(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
            NSGraphicsContext.restoreGraphicsState()
            icon.append(chunk(type, bitmap.representation(using: .png, properties: [:])!))
        }
        try chunk("icns", icon).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    }
}
