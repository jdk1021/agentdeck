// Compiled with AgentDeckMark.swift by the packaging script.
import AppKit

@main
struct MakeIcon {
    static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for size in [16, 32, 128, 256, 512] {
            try render(size).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
            try render(size * 2).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
        }
        print("Wrote \(output.path)")
    }

    private static func render(_ pixels: Int) -> Data {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

        let size = CGFloat(pixels)
        let frame = NSRect(x: 0, y: 0, width: size, height: size)
        NSGraphicsContext.current?.cgContext.clear(frame)
        let tile = frame.insetBy(dx: size * 0.10, dy: size * 0.10)
        NSColor(white: 0.13, alpha: 1).setFill()
        NSBezierPath(roundedRect: tile, xRadius: size * 0.18, yRadius: size * 0.18).fill()

        NSColor(white: 0.98, alpha: 1).setFill()
        AgentDeckMark.path(in: frame.insetBy(dx: size * 0.21, dy: size * 0.27)).fill()
        return bitmap.representation(using: .png, properties: [:])!
    }
}
