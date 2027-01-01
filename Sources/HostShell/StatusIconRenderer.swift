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

    // MARK: Beam

    /// The regions of the beam's three rays on the 24 unit glyph grid (y down), from the bottom ray up. Each region is one
    /// or more rectangles that cover its ray's stroke, round caps and their antialiased edge with a margin; the regions
    /// do not overlap each other (the middle ray's leaves out the bottom ray's corner) and none reaches the body of the
    /// spotlight, which stays left of x 16 and, below y 14.5, left of x 14.5.
    nonisolated static let beamRayRegions: [[NSRect]] = [
        [NSRect(x: 14.0, y: 18.0, width: 4.0, height: 5.6)],
        [NSRect(x: 15.7, y: 14.5, width: 6.9, height: 3.5), NSRect(x: 18.0, y: 18.0, width: 4.6, height: 1.6)],
        [NSRect(x: 17.5, y: 9.5, width: 5.9, height: 4.7)],
    ]

    /// The body of the acting glyph with the rays taken out: the status button's image while the rays are animated
    /// layers over it (`StatusBeamAnimator`). A template image, so AppKit tints it like every state's image.
    public func beamBody() -> NSImage {
        template(draw: drawBeamFrame(levels: Self.beamRayRegions.map { _ in 0 }))
    }

    /// One ray of the acting glyph alone, at full ink, the size of the whole icon so it lines up with the body when drawn
    /// in the same rectangle. A template image: the ray layers draw it with the status button's own cell, so it takes the
    /// button's tint.
    public func beamRay(_ ray: Int) -> NSImage {
        let glyph = filled
        let region = Self.beamRayRegions[ray]
        return template { rect in
            guard let context = NSGraphicsContext.current else { return }
            context.saveGraphicsState()
            let clip = NSBezierPath()
            for part in region { clip.appendRect(Self.imageRect(of: part, in: rect)) }
            clip.addClip()
            glyph.image.draw(in: rect)
            context.restoreGraphicsState()
        }
    }

    /// The fallback wave's levels, one row per frame at `StatusBeamAnimator.frameInterval` over one period of
    /// `StatusBeamWave`: each ray's level from the same curve the layers follow.
    nonisolated static let beamFrameLevels: [[CGFloat]] = {
        let step = StatusBeamAnimator.frameIntervalSeconds
        let count = Int((StatusBeamWave.period / step).rounded())
        return (0..<count).map { frame in
            beamRayRegions.indices.map { ray in StatusBeamWave.level(ray: ray, at: Double(frame) * step) }
        }
    }()

    /// The fallback wave (`BeamDrawing.frames`): the filled glyph with each ray's ink scaled to its level, one template
    /// image per row of `beamFrameLevels`. Dimming changes the alpha only, so the frames stay template images. Each frame
    /// draws when AppKit first asks for it; the animator builds the list once.
    public func actingFrames() -> [StatusIcon] {
        Self.beamFrameLevels.map { levels in
            StatusIcon(image: template(draw: drawBeamFrame(levels: levels)), appearsDisabled: false)
        }
    }

    private func drawBeamFrame(levels: [CGFloat]) -> @Sendable (NSRect) -> Void {
        let glyph = filled
        return { rect in
            glyph.image.draw(in: rect)
            guard let context = NSGraphicsContext.current else { return }
            context.saveGraphicsState()
            context.compositingOperation = .destinationOut
            for (region, level) in zip(Self.beamRayRegions, levels) where level < 1 {
                NSColor.black.withAlphaComponent(1 - level).setFill()
                for part in region { Self.imageRect(of: part, in: rect).fill() }
            }
            context.restoreGraphicsState()
        }
    }

    /// A rectangle on the 24 unit glyph grid (y down) in the image's own coordinates (y up) when it is drawn in `rect`.
    nonisolated private static func imageRect(of part: NSRect, in rect: NSRect) -> NSRect {
        let scale = rect.width / 24
        return NSRect(x: rect.minX + part.minX * scale, y: rect.minY + (24 - part.maxY) * scale,
                      width: part.width * scale, height: part.height * scale)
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
    /// state differs from "acting" in shape and not only in color. Drawn in the current color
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

    /// The badge dot's radius, the clear gap around it and how far its center sits from the corner, in points at 18 pt.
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
