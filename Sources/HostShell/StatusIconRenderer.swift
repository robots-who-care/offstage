import AppKit

/// An icon ready for the status item's button.
public struct StatusIcon {
    public let image: NSImage
    /// True when AppKit should dim the button (the no-sessions state), on top of the image.
    public let appearsDisabled: Bool
}

/// Draws the five states from the two spotlight glyphs (assets/menubar/README.md).
///
/// Template images carry only alpha, so AppKit tints them for light, dark and tinted menubars.
/// The needs-you state is the one exception: it is orange, so it is not a template. The slash of
/// the paused or error state is drawn here, over the outline, with a gap cut around it.
public struct StatusIconRenderer {
    /// The outline at 18 pt, on the 24 pt bar.
    nonisolated public static let pointSize = StatusGlyph.pointSize
    /// The slashed state's opacity.
    nonisolated public static let slashedAlpha: CGFloat = 0.75

    /// A glyph captured by drawing handlers, which AppKit may run on any thread. The images are
    /// never mutated after loading.
    private struct Glyph: @unchecked Sendable {
        let image: NSImage
    }

    private let outline: Glyph
    private let filled: Glyph

    public init(outline: NSImage, filled: NSImage) {
        self.outline = Glyph(image: outline)
        self.filled = Glyph(image: filled)
    }

    /// The renderer for the glyphs bundled in the app; nil when either is missing.
    @MainActor
    public static func bundled(in bundle: Bundle = .main) -> StatusIconRenderer? {
        guard let outline = StatusGlyph.load(named: StatusGlyph.resourceName, from: bundle),
              let filled = StatusGlyph.load(named: StatusGlyph.filledResourceName, from: bundle) else { return nil }
        return StatusIconRenderer(outline: outline, filled: filled)
    }

    public func icon(for state: StatusIconState) -> StatusIcon {
        switch state {
        case .noSessions: StatusIcon(image: template(draw: drawOutline), appearsDisabled: true)
        case .waiting: StatusIcon(image: template(draw: drawOutline), appearsDisabled: false)
        case .acting: StatusIcon(image: template(draw: drawFilled), appearsDisabled: false)
        case .needsYou: StatusIcon(image: orangeImage(), appearsDisabled: false)
        case .pausedOrError: StatusIcon(image: template(draw: drawSlashed), appearsDisabled: false)
        }
    }

    // MARK: Drawing

    private func template(draw: @escaping @Sendable (NSRect) -> Void) -> NSImage {
        let image = NSImage(size: Self.pointSize, flipped: false) { rect in
            draw(rect)
            return true
        }
        image.isTemplate = true
        return image
    }

    private func orangeImage() -> NSImage {
        let glyph = filled
        let image = NSImage(size: Self.pointSize, flipped: false) { rect in
            glyph.image.draw(in: rect)
            NSColor.systemOrange.set()
            rect.fill(using: .sourceIn)
            Self.drawBadge(in: rect)
            return true
        }
        image.isTemplate = false
        return image
    }

    /// The needs-you badge: a dot in the top right corner, where the spotlight leaves the box empty,
    /// with a gap cut out of the glyph around it. The dot and the gap change the alpha mask, so the
    /// state differs from "acting" in shape and not only in colour. Drawn in the current colour
    /// (orange), after the glyph has been tinted.
    nonisolated private static func drawBadge(in rect: NSRect) {
        guard let context = NSGraphicsContext.current else { return }
        let center = NSPoint(x: rect.maxX - badgeInset, y: rect.maxY - badgeInset)
        context.saveGraphicsState()
        context.compositingOperation = .destinationOut
        NSColor.black.setFill()
        NSBezierPath(ovalIn: circle(center, badgeRadius + badgeGap)).fill()
        context.compositingOperation = .sourceOver
        NSColor.systemOrange.setFill()
        NSBezierPath(ovalIn: circle(center, badgeRadius)).fill()
        context.restoreGraphicsState()
    }

    /// The badge dot's radius, the clear gap around it and how far its centre sits from the corner, in points at 18 pt.
    nonisolated public static let badgeRadius: CGFloat = 3
    nonisolated public static let badgeGap: CGFloat = 1.1
    nonisolated public static let badgeInset: CGFloat = 3.75

    nonisolated private static func circle(_ center: NSPoint, _ radius: CGFloat) -> NSRect {
        NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    private var drawOutline: @Sendable (NSRect) -> Void {
        let glyph = outline
        return { rect in glyph.image.draw(in: rect) }
    }

    private var drawFilled: @Sendable (NSRect) -> Void {
        let glyph = filled
        return { rect in glyph.image.draw(in: rect) }
    }

    private var drawSlashed: @Sendable (NSRect) -> Void {
        let glyph = outline
        return { rect in
            glyph.image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: Self.slashedAlpha)
            Self.stroke(Self.slashLine(in: rect), width: 3.4, operation: .destinationOut, alpha: 1)
            Self.stroke(Self.slashLine(in: rect), width: 1.7, operation: .sourceOver, alpha: Self.slashedAlpha)
        }
    }

    /// Top left to bottom right, like the Lucide "off" icons.
    nonisolated private static func slashLine(in rect: NSRect) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX + 2.5, y: rect.maxY - 2.5))
        path.line(to: NSPoint(x: rect.maxX - 2.5, y: rect.minY + 2.5))
        return path
    }

    nonisolated private static func stroke(_ path: NSBezierPath, width: CGFloat, operation: NSCompositingOperation, alpha: CGFloat) {
        guard let context = NSGraphicsContext.current else { return }
        context.saveGraphicsState()
        context.compositingOperation = operation
        path.lineWidth = width
        path.lineCapStyle = .round
        NSColor.black.withAlphaComponent(alpha).setStroke()
        path.stroke()
        context.restoreGraphicsState()
    }
}
