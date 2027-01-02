import AppKit

/// The empty status menu (ofs-xjx): one draw-only view item in place of a lone "No sessions". A small wordless stroke
/// drawing, 128 by 96 points, sits in the pool of the spotlight's light: a sleeping cat while the menu's appearance is
/// light, a moth at the lamp while it is dark, redrawn when the appearance changes. Beside it, "No sessions" and the hint
/// "Sessions appear when Claude Code uses Offstage's browser tools."; while every agent is paused the light is off and the
/// words are "Agents are paused" and "They can still read pages. Other calls are refused until you resume."
///
/// The humor is the picture alone, universal imagery with no words in it, so nothing depends on a language; the words
/// stay plain and are translated like every other string (`MenuStrings`). Nothing animates. The drawing is mirrored for
/// a right-to-left language, the words then on its left. The view is not an accessibility element: the menu item is the
/// one element, whose label reads the words and not the picture. The words are drawn here, in colors that keep 4.5:1
/// against the menu (a disabled item's gray does not), and the drawing uses the label color, so Dark Mode and Increase
/// Contrast follow the system. In the plain drawing (VoiceOver, the `menuCardDrawing` default) the item has no view and
/// shows the same words as a disabled item.
@MainActor
final class EmptyMenuView: NSView {
    /// What the empty menu says.
    struct Content: Equatable {
        var title: String
        var hint: String
        /// The item's VoiceOver label: every line, as one.
        var accessibilityLabel: String
        var paused: Bool

        init(strings: MenuStrings, paused: Bool) {
            self.paused = paused
            title = paused ? strings.pausedTitle : strings.noSessions
            hint = paused ? strings.pausedHint : strings.noSessionsHint
            accessibilityLabel = paused ? strings.pausedLabel : strings.noSessionsLabel
        }
    }

    /// Which drawing the view shows: it follows the effective appearance.
    enum Scene: String, Equatable {
        /// A cat asleep in the pool of light (light appearance).
        case cat
        /// A moth circling the lamp (dark appearance).
        case moth
    }

    let content: Content
    /// The drawing's size, in points.
    static let drawingSize = NSSize(width: 128, height: 96)
    /// The padding around the drawing and the words, the gap between them, and the gap between the two lines.
    static let inset: CGFloat = 16
    static let verticalPadding: CGFloat = 8
    static let gap: CGFloat = 12
    static let lineGap: CGFloat = 3

    static var titleFont: NSFont { .systemFont(ofSize: 13, weight: .semibold) }
    static var hintFont: NSFont { .systemFont(ofSize: 11) }

    init(content: Content) {
        self.content = content
        super.init(frame: .zero)
        setFrameSize(NSSize(width: StatusMenuCard.menuWidth, height: Self.height(for: content)))
        autoresizingMask = [.width]
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used") // l10n-ok: never shown
    }

    override var isFlipped: Bool { true }

    /// The drawing for the appearance the view has now.
    var scene: Scene {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .moth : .cat
    }

    /// Whether the drawing and the words trade sides, for a right-to-left language.
    var isMirrored: Bool { userInterfaceLayoutDirection == .rightToLeft }

    /// Where the drawing goes: at the leading edge, centered top to bottom.
    var drawingRect: NSRect {
        let size = Self.drawingSize
        let x = isMirrored ? bounds.maxX - Self.inset - size.width : bounds.minX + Self.inset
        return NSRect(x: x, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The width the words wrap to, at the menu's width.
    static var textWidth: CGFloat { StatusMenuCard.menuWidth - 2 * inset - drawingSize.width - gap }

    /// Where the words go: beside the drawing, toward the trailing edge, centered top to bottom.
    var textRect: NSRect {
        let width = max(bounds.width - 2 * Self.inset - Self.drawingSize.width - Self.gap, 0)
        let height = Self.textHeight(for: content, width: width)
        let x = isMirrored ? bounds.minX + Self.inset : drawingRect.maxX + Self.gap
        return NSRect(x: x, y: bounds.midY - height / 2, width: width, height: height)
    }

    /// The view's height: the drawing or the words, whichever is taller, with the padding.
    static func height(for content: Content) -> CGFloat {
        ceil(max(drawingSize.height, textHeight(for: content, width: textWidth)) + 2 * verticalPadding)
    }

    static func textHeight(for content: Content, width: CGFloat) -> CGFloat {
        let title = StatusMenuCard.height(of: titleText(content, alignment: .natural), width: width)
        let hint = StatusMenuCard.height(of: hintText(content, alignment: .natural), width: width)
        return title + lineGap + hint
    }

    /// The hint's color: secondary, but darker than the system's secondary label color in the light appearance and
    /// lighter in the dark one, so it keeps at least 4.5:1 against the menu; the label color under Increase Contrast.
    static var hintColor: NSColor { StatusMenuCard.increasesContrast ? .labelColor : hintSecondary }

    /// The hint's own secondary color in each appearance (about 5.8:1 on the light menu, 6.4:1 on the dark one).
    static let hintSecondary = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? hintDark : hintLight
    }
    nonisolated static let hintLight = NSColor(srgbRed: 0x5F / 255, green: 0x5F / 255, blue: 0x64 / 255, alpha: 1)
    nonisolated static let hintDark = NSColor(srgbRed: 0xAE / 255, green: 0xAE / 255, blue: 0xB2 / 255, alpha: 1)

    static func titleText(_ content: Content, alignment: NSTextAlignment) -> NSAttributedString {
        NSAttributedString(string: content.title, attributes: [
            .font: titleFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph(alignment),
        ])
    }

    static func hintText(_ content: Content, alignment: NSTextAlignment) -> NSAttributedString {
        NSAttributedString(string: content.hint, attributes: [
            .font: hintFont, .foregroundColor: hintColor, .paragraphStyle: paragraph(alignment),
        ])
    }

    private static func paragraph(_ alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        style.alignment = alignment
        return style
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            EmptyMenuDrawing.draw(scene, lit: !content.paused, in: drawingRect, mirrored: isMirrored)
            let text = textRect
            let alignment: NSTextAlignment = isMirrored ? .right : .natural
            let title = Self.titleText(content, alignment: alignment)
            let titleHeight = StatusMenuCard.height(of: title, width: text.width)
            title.draw(with: NSRect(x: text.minX, y: text.minY, width: text.width, height: titleHeight),
                       options: [.usesLineFragmentOrigin, .usesFontLeading])
            let hint = Self.hintText(content, alignment: alignment)
            let hintTop = text.minY + titleHeight + Self.lineGap
            hint.draw(with: NSRect(x: text.minX, y: hintTop, width: text.width, height: StatusMenuCard.height(of: hint, width: text.width)),
                      options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }

    // A click on the empty menu does nothing, and the menu stays open.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
}

/// The empty menu's drawings (ofs-xjx), SVG path data on a 128 by 96 board with SVG group transforms: a spotlight on a
/// stand at the left whose beam falls to a pool of light on the floor, with a sleeping cat in the pool (light) or a moth
/// circling the lamp (dark). Stroked in the label color at 1.4 points, round caps and joins; a filled shape (the lamp's
/// head, the cat, the moth's wings) hides the lines behind it, as a fill in the menu's own color would. Paused, the
/// beam and its pool are gone and the rest is fainter. Coordinates are the board's, y down.
@MainActor
enum EmptyMenuDrawing {
    /// One shape of a drawing: SVG path data, the group transform it sits in, and how it is painted.
    struct Shape {
        var path: String
        var transform = AffineTransform.identity
        /// Hides what was drawn before it inside its outline.
        var fills = false
        var strokes = true
        /// The stroke's opacity, relative to the drawing's.
        var strokeOpacity: CGFloat = 1
        /// A translucent wash in the ink inside the outline (the beam and its pool), relative to the drawing's opacity.
        var wash: CGFloat = 0
        var dash: [CGFloat] = []
    }

    /// The opacity of the whole drawing over the menu, lit and paused.
    static let litOpacity: CGFloat = 0.72
    static let pausedOpacity: CGFloat = 0.72 * 0.6
    static let lineWidth: CGFloat = 1.4

    /// The lamp's group (`translate(6 0) scale(1.35)`) and its head's rotation about the pivot (`rotate(20 8 9)`).
    private static let lampGroup = transform(translate: (6, 0), scale: 1.35)
    private static let headRotation = rotation(20, about: (8, 9))
    /// The cat's group: its pool's center, scaled, from the drawing's own origin (`translate(80 86) scale(1.35) translate(-72 -78)`).
    private static let catGroup = transform(translate: (80, 86), scale: 1.35, then: (-72, -78))
    /// The moth's group (`translate(42 40) scale(1.35) translate(-36 -31)`).
    private static let mothGroup = transform(translate: (42, 40), scale: 1.35, then: (-36, -31))

    /// The beam, its edges and its pool: only while lit.
    static let beam: [Shape] = [
        Shape(path: "M17.8 24.6 L24.6 18.2 L110 86 A30 5.5 0 0 1 50 86 Z", strokes: false, wash: 0.11), // l10n-ok: path data
        Shape(path: "M17.8 24.6 L50 86 M24.6 18.2 L110 86", strokeOpacity: 0.7), // l10n-ok: path data
        Shape(path: "M50 86 A30 5.5 0 1 0 110 86 A30 5.5 0 1 0 50 86 Z", strokes: false, wash: 0.14), // l10n-ok: path data
    ]

    /// The floor and the lamp on its stand.
    static let stage: [Shape] = [
        Shape(path: "M4 74 H124"), // l10n-ok: path data
        Shape(path: "M8 0 L8 9", transform: lampGroup), // l10n-ok: path data
        Shape(path: "M7.61 6.3a3 3 0 0 0-3.92 1.3l-1.38 2.79a3 3 0 0 0 1.3 3.91l6.89 3.597a1 1 0 0 0 1.342-.447l3.106-6.211a1 1 0 0 0-.447-1.341z", // l10n-ok: path data
              transform: combine(headRotation, lampGroup), fills: true),
    ]

    /// The cat asleep in the pool: its body, tail, ears, head and closed eyes.
    static let cat: [Shape] = [
        Shape(path: "M59 78 C57 70 64 65 72.5 65 C81.5 65 87.5 70 87 78", transform: catGroup, fills: true), // l10n-ok: path data
        Shape(path: "M87 78 C88.5 82.5 77 84 67 81.5", transform: catGroup), // l10n-ok: path data
        Shape(path: "M57.4 70.6 L57.6 66.2 L60.8 68.8 Z M62.6 68.8 L65.6 66.3 L65.9 70.6 Z", transform: catGroup, fills: true), // l10n-ok: path data
        Shape(path: "M56.5 73.2 A5 5 0 1 0 66.5 73.2 A5 5 0 1 0 56.5 73.2 Z", transform: catGroup, fills: true), // l10n-ok: path data
        Shape(path: "M58.6 73.6 Q59.6 74.6 60.6 73.6 M62.4 73.6 Q63.4 74.6 64.4 73.6", transform: catGroup), // l10n-ok: path data
    ]

    /// The moth at the lamp: its wings, body and feelers, and its looping flight in dashes.
    static let moth: [Shape] = [
        Shape(path: "M36 31 C32 25 27 28 31 32 C33 34 35 33 36 31 Z M36 31 C40 25 45 28 41 32 C39 34 37 33 36 31 Z", // l10n-ok: path data
              transform: mothGroup, fills: true),
        Shape(path: "M36 29 L36 35 M36 29 L34.2 26.4 M36 29 L37.8 26.4", transform: mothGroup), // l10n-ok: path data
        Shape(path: "M46 38 C55 33 53 22 45 23.5 C40.5 24.5 40 28 42.5 29.5", transform: mothGroup, strokeOpacity: 0.8, // l10n-ok: path data
              dash: [1.2 * 1.35, 2.6 * 1.35]),
    ]

    /// The shapes of `scene`, lit or not, in drawing order.
    static func shapes(_ scene: EmptyMenuView.Scene, lit: Bool) -> [Shape] {
        (lit ? beam : []) + stage + (scene == .cat ? cat : moth)
    }

    /// Draws `scene` into `rect` (128 by 96 points) of the current context, flipped or not, mirrored for right to left.
    static func draw(_ scene: EmptyMenuView.Scene, lit: Bool, in rect: NSRect, mirrored: Bool) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let flipped = NSGraphicsContext.current?.isFlipped ?? false
        var place = AffineTransform(translationByX: rect.minX, byY: rect.minY)
        if !flipped {
            // The board's y runs down; an unflipped context's runs up.
            place = AffineTransform(translationByX: rect.minX, byY: rect.maxY)
            place.scale(x: 1, y: -1)
        }
        if mirrored {
            place.translate(x: EmptyMenuView.drawingSize.width, y: 0)
            place.scale(x: -1, y: 1)
        }
        let ink = NSColor.labelColor.withAlphaComponent(1)
        context.saveGState()
        context.setAlpha(lit ? litOpacity : pausedOpacity)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        for shape in shapes(scene, lit: lit) {
            let path = SVGPathData.path(shape.path)
            var whole = shape.transform
            whole.append(place)
            path.transform(using: whole)
            if shape.wash > 0 {
                ink.withAlphaComponent(shape.wash).setFill()
                path.fill()
            }
            if shape.fills {
                // Hides the lines behind the shape, as a fill in the menu's own color would.
                context.saveGState()
                context.setBlendMode(.clear)
                path.fill()
                context.restoreGState()
            }
            if shape.strokes {
                ink.withAlphaComponent(shape.strokeOpacity).setStroke()
                path.lineWidth = lineWidth
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                if !shape.dash.isEmpty { path.setLineDash(shape.dash, count: shape.dash.count, phase: 0) }
                path.stroke()
            }
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private static func transform(translate: (CGFloat, CGFloat), scale: CGFloat, then inner: (CGFloat, CGFloat) = (0, 0)) -> AffineTransform {
        // SVG applies a group's transforms right to left: the inner translation first, then the scale, then the outer one.
        var transform = AffineTransform(translationByX: inner.0, byY: inner.1)
        transform.append(AffineTransform(scaleByX: scale, byY: scale))
        transform.append(AffineTransform(translationByX: translate.0, byY: translate.1))
        return transform
    }

    private static func rotation(_ degrees: CGFloat, about center: (CGFloat, CGFloat)) -> AffineTransform {
        var transform = AffineTransform(translationByX: -center.0, byY: -center.1)
        transform.append(AffineTransform(rotationByDegrees: degrees))
        transform.append(AffineTransform(translationByX: center.0, byY: center.1))
        return transform
    }

    /// `first`, then `second`.
    private static func combine(_ first: AffineTransform, _ second: AffineTransform) -> AffineTransform {
        var transform = first
        transform.append(second)
        return transform
    }
}

/// SVG path data as an `NSBezierPath` (the commands the empty menu's drawings use: M, L, H, V, C, Q, A and Z, absolute and
/// relative). Arcs become cubic curves, at most a quarter turn each.
enum SVGPathData {
    static func path(_ data: String) -> NSBezierPath {
        let path = NSBezierPath()
        var scanner = Tokens(data)
        var current = CGPoint.zero
        var start = CGPoint.zero
        var command: Character = "M"
        // Numbers after a command's own repeat it (a close path never repeats).
        while let next = scanner.command() ?? (scanner.hasNumber && command.uppercased() != "Z" ? command : nil) {
            command = next
            let relative = command.isLowercase
            let base = relative ? current : .zero
            switch command.uppercased() {
            case "M":
                guard let point = scanner.point() else { return path }
                current = CGPoint(x: base.x + point.x, y: base.y + point.y)
                start = current
                path.move(to: current)
                // Further pairs after a move are lines.
                command = relative ? "l" : "L"
            case "L":
                guard let point = scanner.point() else { return path }
                current = CGPoint(x: base.x + point.x, y: base.y + point.y)
                path.line(to: current)
            case "H":
                guard let x = scanner.number() else { return path }
                current = CGPoint(x: (relative ? current.x : 0) + x, y: current.y)
                path.line(to: current)
            case "V":
                guard let y = scanner.number() else { return path }
                current = CGPoint(x: current.x, y: (relative ? current.y : 0) + y)
                path.line(to: current)
            case "C":
                guard let a = scanner.point(), let b = scanner.point(), let end = scanner.point() else { return path }
                let offset = { (p: CGPoint) in CGPoint(x: base.x + p.x, y: base.y + p.y) }
                current = offset(end)
                path.curve(to: current, controlPoint1: offset(a), controlPoint2: offset(b))
            case "Q":
                guard let control = scanner.point(), let end = scanner.point() else { return path }
                let q = CGPoint(x: base.x + control.x, y: base.y + control.y)
                let to = CGPoint(x: base.x + end.x, y: base.y + end.y)
                // A quadratic curve as the cubic with the same shape.
                path.curve(to: to, controlPoint1: CGPoint(x: current.x + 2 / 3 * (q.x - current.x), y: current.y + 2 / 3 * (q.y - current.y)),
                           controlPoint2: CGPoint(x: to.x + 2 / 3 * (q.x - to.x), y: to.y + 2 / 3 * (q.y - to.y)))
                current = to
            case "A":
                guard let rx = scanner.number(), let ry = scanner.number(), let rotation = scanner.number(),
                      let large = scanner.flag(), let sweep = scanner.flag(), let end = scanner.point() else { return path }
                let to = CGPoint(x: base.x + end.x, y: base.y + end.y)
                appendArc(to: path, from: current, to: to, radii: CGSize(width: rx, height: ry), rotation: rotation,
                          largeArc: large, sweep: sweep)
                current = to
            case "Z":
                path.close()
                current = start
            default:
                return path
            }
        }
        return path
    }

    /// An SVG elliptical arc from `from` to `to` (SVG 1.1, appendix F.6), as cubic curves. A value that is not finite, or
    /// an arc whose center or angles overflow to one (radii near the largest or smallest numbers), draws a straight line
    /// instead (and nothing at all when the end itself is not finite), never a curve through NaN.
    static func appendArc(to path: NSBezierPath, from: CGPoint, to: CGPoint, radii: CGSize, rotation: CGFloat, largeArc: Bool, sweep: Bool) {
        guard from.x.isFinite, from.y.isFinite, to.x.isFinite, to.y.isFinite else { return }
        var rx = abs(radii.width), ry = abs(radii.height)
        guard rx.isFinite, ry.isFinite, rotation.isFinite, rx > 0, ry > 0, from != to else {
            path.line(to: to)
            return
        }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (from.x - to.x) / 2, dy = (from.y - to.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy
        let y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            rx *= sqrt(lambda)
            ry *= sqrt(lambda)
        }
        let numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var factor = sqrt(max(numerator / denominator, 0))
        if largeArc == sweep { factor = -factor }
        let cx1 = factor * rx * y1 / ry
        let cy1 = -factor * ry * x1 / rx
        let cx = cosPhi * cx1 - sinPhi * cy1 + (from.x + to.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (from.y + to.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let sign: CGFloat = ux * vy - uy * vx < 0 ? -1 : 1
            let dot = (ux * vx + uy * vy) / (hypot(ux, uy) * hypot(vx, vy))
            return sign * acos(min(max(dot, -1), 1))
        }
        let theta1 = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep, delta > 0 { delta -= 2 * .pi }
        if sweep, delta < 0 { delta += 2 * .pi }
        // Finite inputs can still overflow (a radius squared past the largest number): no segment count from NaN.
        guard [rx, ry, cx, cy, theta1, delta].allSatisfy(\.isFinite) else {
            path.line(to: to)
            return
        }
        let segments = max(Int(ceil(abs(delta) / (.pi / 2))), 1)
        let step = delta / CGFloat(segments)
        // The control points' distance along the tangent for a segment of `step` radians.
        let k = 4 / 3 * tan(step / 4)
        func point(_ t: CGFloat) -> CGPoint {
            CGPoint(x: cx + rx * cos(t) * cosPhi - ry * sin(t) * sinPhi, y: cy + rx * cos(t) * sinPhi + ry * sin(t) * cosPhi)
        }
        func derivative(_ t: CGFloat) -> CGPoint {
            CGPoint(x: -rx * sin(t) * cosPhi - ry * cos(t) * sinPhi, y: -rx * sin(t) * sinPhi + ry * cos(t) * cosPhi)
        }
        var t = theta1
        for _ in 0..<segments {
            let next = t + step
            let p0 = point(t), p3 = point(next), d0 = derivative(t), d3 = derivative(next)
            path.curve(to: p3, controlPoint1: CGPoint(x: p0.x + k * d0.x, y: p0.y + k * d0.y),
                       controlPoint2: CGPoint(x: p3.x - k * d3.x, y: p3.y - k * d3.y))
            t = next
        }
    }

    /// Reads SVG path data: command letters, finite numbers (with signs, decimals and exponents, separated by spaces, commas
    /// or nothing), and arc flags, which may run together ("0 0 0-3.92").
    private struct Tokens {
        private let characters: [Character]
        private var index = 0

        init(_ text: String) {
            characters = Array(text)
        }

        private mutating func skipSeparators() {
            while index < characters.count, characters[index] == " " || characters[index] == "," || characters[index].isNewline { // l10n-ok: a separator in path data
                index += 1
            }
        }

        mutating func command() -> Character? {
            skipSeparators()
            guard index < characters.count, characters[index].isLetter, characters[index] != "e", characters[index] != "E" else { return nil }
            defer { index += 1 }
            return characters[index]
        }

        var hasNumber: Bool {
            var copy = self
            copy.skipSeparators()
            guard copy.index < copy.characters.count else { return false }
            let character = copy.characters[copy.index]
            return character.isNumber || character == "-" || character == "+" || character == "."
        }

        mutating func number() -> CGFloat? {
            skipSeparators()
            var text = ""
            var seenDot = false, seenExponent = false
            while index < characters.count {
                let character = characters[index]
                if character.isNumber {
                    text.append(character)
                } else if (character == "-" || character == "+") && (text.isEmpty || text.last == "e" || text.last == "E") {
                    text.append(character)
                } else if character == ".", !seenDot, !seenExponent {
                    seenDot = true
                    text.append(character)
                } else if (character == "e" || character == "E"), !seenExponent, !text.isEmpty {
                    seenExponent = true
                    text.append(character)
                } else {
                    break
                }
                index += 1
            }
            // "1e400" reads as infinity: no number at all, like any other that is not finite.
            return Double(text).flatMap { $0.isFinite ? CGFloat($0) : nil }
        }

        /// An arc's flag: one character, 0 or 1.
        mutating func flag() -> Bool? {
            skipSeparators()
            guard index < characters.count, characters[index] == "0" || characters[index] == "1" else { return nil }
            defer { index += 1 }
            return characters[index] == "1"
        }

        mutating func point() -> CGPoint? {
            guard let x = number(), let y = number() else { return nil }
            return CGPoint(x: x, y: y)
        }
    }
}
