import AppKit

/// Иконка приложения (видна только в Finder и «Объектах входа»): графитовая плитка, белое облачко-реплика,
/// внутри — терминальный курсор «›». Координаты в системе «y вниз» (NSImage flipped).
enum AppIcon {
    static func bubble(in rect: CGRect) -> CGPath {
        let w = rect.width, h = rect.height, x = rect.minX, y = rect.minY
        let body = CGPath(
            roundedRect: CGRect(x: x + w * 0.06, y: y + h * 0.06, width: w * 0.88, height: h * 0.74),
            cornerWidth: w * 0.36, cornerHeight: h * 0.33, transform: nil
        )
        // Хвостик реплики снизу слева. Объединяем с телом, иначе на стыке остаётся щель.
        let tail = CGMutablePath()
        tail.move(to: CGPoint(x: x + w * 0.20, y: y + h * 0.64))
        tail.addQuadCurve(to: CGPoint(x: x + w * 0.11, y: y + h * 0.96), control: CGPoint(x: x + w * 0.22, y: y + h * 0.86))
        tail.addQuadCurve(to: CGPoint(x: x + w * 0.52, y: y + h * 0.74), control: CGPoint(x: x + w * 0.36, y: y + h * 0.92))
        tail.closeSubpath()
        return body.union(tail, using: .winding)
    }

    static func image(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let tile = rect.insetBy(dx: size * 0.1, dy: size * 0.1)
            ctx.addPath(CGPath(roundedRect: tile, cornerWidth: tile.width * 0.225, cornerHeight: tile.width * 0.225, transform: nil))
            ctx.setFillColor(NSColor(white: 0.13, alpha: 1).cgColor)
            ctx.fillPath()

            let glyph = tile.insetBy(dx: tile.width * 0.2, dy: tile.width * 0.2)
            ctx.addPath(bubble(in: glyph))
            ctx.setFillColor(NSColor(white: 0.94, alpha: 1).cgColor)
            ctx.fillPath()

            // «›» внутри облачка.
            let c = CGPoint(x: glyph.minX + glyph.width * 0.5, y: glyph.minY + glyph.height * 0.43)
            let r = glyph.width * 0.14
            ctx.setStrokeColor(NSColor(white: 0.13, alpha: 1).cgColor)
            ctx.setLineWidth(glyph.width * 0.075)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: c.x - r * 0.6, y: c.y - r))
            ctx.addLine(to: CGPoint(x: c.x + r * 0.6, y: c.y))
            ctx.addLine(to: CGPoint(x: c.x - r * 0.6, y: c.y + r))
            ctx.strokePath()
            return true
        }
    }
}
