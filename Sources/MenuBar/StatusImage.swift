import AppKit

extension Indicator {
    var ink: NSColor {
        switch self {
        case .idle: return NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        case .applied: return NSColor(srgbRed: 1, green: 0.84, blue: 0.04, alpha: 1)
        case .yielded: return NSColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1)
        }
    }

    // 合成非模板图，避免系统对浅色菜单栏自动改成黑色。阴影保证浅背景上仍可辨识。
    func statusImage(_ text: String, warning: Bool = false) -> NSImage {
        let icon: String
        if self == .yielded {
            icon = "shield.lefthalf.filled"
        } else if warning {
            icon = "exclamationmark.triangle.fill"
        } else {
            icon = self == .applied ? "bolt.shield.fill" : "gauge.with.dots.needle.50percent"
        }
        let symbol =
            NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "bolt.circle", accessibilityDescription: nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let label = NSAttributedString(string: text, attributes: attrs)
        let height: CGFloat = 20
        let size = NSSize(width: ceil(label.size().width) + (text.isEmpty ? 19 : 21), height: height)
        let mask = NSImage(size: size, flipped: false) { rect in
            if let symbol {
                let w = symbol.size.width
                let h = symbol.size.height
                let scale = 16 / max(w, h, 1)
                let buttonRect = NSRect(
                    x: (19 - w * scale) / 2, y: (height - h * scale) / 2, width: w * scale, height: h * scale)
                symbol.draw(in: buttonRect, from: .zero, operation: .sourceOver, fraction: 1)
            }
            label.draw(at: NSPoint(x: 20, y: floor((height - label.size().height) / 2)))
            self.ink.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        let result = NSImage(size: size, flipped: false) { rect in
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.94)
            shadow.shadowOffset = NSSize(width: 0, height: -0.4)
            shadow.shadowBlurRadius = 1.45
            shadow.set()
            mask.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        result.isTemplate = false
        result.accessibilityDescription = "MacPower，" + rawValue + " " + text
        return result
    }
}
