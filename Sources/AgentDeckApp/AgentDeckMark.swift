import AppKit

enum AgentDeckMark {
    static func usageColors(dark: Bool) -> [NSColor] {
        let shades = dark ? [129, 160, 185, 208] : [105, 76, 53, 36]
        return shades.map {
            let gray = CGFloat($0) / 255
            return NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1)
        }
    }

    static func path(in rect: NSRect) -> NSBezierPath {
        // Coordinates match the selected AD mark. The two inner contours cut out the letters.
        let contours: [[(CGFloat, CGFloat)]] = [
            [(4, 51), (4, 30), (19, 13), (43, 13), (59, 26), (59, 39), (44, 51), (28, 51), (28, 41), (14, 41), (14, 51)],
            [(16, 33), (28, 33), (28, 23), (25, 23)],
            [(38, 22), (38, 42), (41, 42), (50, 35), (50, 30), (41, 22)]
        ]
        let scale = min(rect.width / 55, rect.height / 38)
        let mark = NSBezierPath()
        mark.windingRule = .evenOdd
        for contour in contours {
            for (index, point) in contour.enumerated() {
                let position = NSPoint(x: rect.midX + (point.0 - 31.5) * scale,
                                       y: rect.midY + (32 - point.1) * scale)
                if index == 0 { mark.move(to: position) } else { mark.line(to: position) }
            }
            mark.close()
        }
        return mark
    }

    static func menuImage(usage: Double?, dark: Bool, stale: Bool) -> NSImage {
        let level = min(1, max(0, usage ?? 0))
        let image = NSImage(size: NSSize(width: 19, height: 16), flipped: false) { rect in
            let body = stale ? NSRect(x: rect.minX, y: rect.minY, width: 16, height: rect.height) : rect
            let mark = path(in: body.insetBy(dx: 1, dy: 1))
            let ink = level > 0 && dark ? NSColor.white : NSColor.black
            ink.setFill()
            mark.fill()
            if level > 0 {
                let bounds = mark.bounds
                NSGraphicsContext.saveGraphicsState()
                mark.addClip()
                NSBezierPath(rect: NSRect(x: bounds.minX, y: bounds.minY,
                                         width: bounds.width, height: bounds.height * level)).addClip()
                NSGradient(colors: usageColors(dark: dark))?.draw(from: NSPoint(x: bounds.midX, y: bounds.minY),
                                                                  to: NSPoint(x: bounds.midX, y: bounds.maxY), options: [])
                NSGraphicsContext.restoreGraphicsState()
            }
            if stale {
                ink.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 3, y: rect.minY + 2, width: 2.5, height: 2.5)).fill()
            }
            return true
        }
        image.isTemplate = level == 0
        image.accessibilityDescription = "AgentDeck"
        return image
    }
}
