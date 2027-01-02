import AppKit
import Foundation
import Testing

@testable import HostShell

// The status menu's empty state (ofs-xjx), its read-only icon, and its words in tables (ofs-aoz). Everything is built
// and drawn offscreen: no window is ordered in.

private let noon = Date(timeIntervalSince1970: 1_797_508_800)
private let utc = TimeZone(identifier: "UTC")!
private let english = Locale(identifier: "en_US")

private func session(_ id: String, name: String, tab: String? = "Tab", working: Int = 0, readOnly: Bool = false,
                     approvals: [SessionApprovalRow] = [], handoff: SessionHandoffRow? = nil) -> SessionMenuRow {
    SessionMenuRow(SessionMenuFacts(
        claudeSessionID: id, sessionName: name, projectFolder: "project", profile: "project~3f9a2c1d5e6b", tabTitle: tab,
        isDetached: false, keepUntil: nil, callsWorking: working, callsWaitingForHuman: 0, canReveal: true, isReadOnly: readOnly,
        approvals: approvals, profileLogins: nil, handoff: handoff), now: noon, locale: english, timeZone: utc)
}

/// Sessions with a question on the card, one acting, one idle with a long tab title, and one read-only.
private func rows() -> [SessionMenuRow] {
    [
        session("vendor-0001", name: "Vendor portal", tab: "Vendor", approvals: [
            SessionApprovalRow(id: 21, prompt: "Sign in to login.example.net with the agent's passkey?",
                               detail: "A page asks to use the agent's passkey for this site.",
                               choices: [.allowOnce, .allowForSession, .deny], deadline: noon.addingTimeInterval(60)),
        ]),
        session("docs-0002", name: "Docs research", tab: "Apple Developer Documentation", working: 1),
        session("shop-0003", name: "Shop site", tab: "Shop Site: Checkout, Cart and Saved Payment Methods Overview"),
        session("usage-0004", name: "Usage report", tab: "Usage", readOnly: true),
    ]
}

@MainActor
private func statusMenu(localizer: Localizer = .standard, voiceOver: Bool = false) -> StatusMenu {
    let menu = StatusMenu(voiceOver: ManualVoiceOverMonitor(isRunning: voiceOver), pointer: { CGPoint(x: 500, y: 800) },
                          localizer: localizer)
    menu.locale = english
    menu.timeZone = utc
    menu.home = "/private/tmp/placeholder-home"
    menu.onRevealSession = { _ in }
    menu.onAnswerApproval = { _, _ in }
    menu.onEndSession = { _ in }
    menu.onTurnOffReadOnly = { _ in }
    return menu
}

/// The view drawn into a bitmap, offscreen, in `appearance`.
@MainActor
private func render(_ view: NSView, appearance: NSAppearance.Name) throws -> NSBitmapImageRep {
    view.appearance = NSAppearance(named: appearance)
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    return rep
}

/// The alpha-weighted pixels of `rect` (in the view's flipped points) of `rep`: how much ink, its mean brightness, and
/// its center across, from the rectangle's left edge.
private func ink(in rep: NSBitmapImageRep, rect: NSRect, viewSize: NSSize) -> (amount: Double, brightness: Double, centerX: Double) {
    let scale = Double(rep.pixelsWide) / viewSize.width
    var amount = 0.0, brightness = 0.0, weightedX = 0.0
    let left = Int(rect.minX * scale), right = Int(rect.maxX * scale), top = Int(rect.minY * scale), bottom = Int(rect.maxY * scale)
    for y in max(top, 0)..<min(bottom, rep.pixelsHigh) {
        for x in max(left, 0)..<min(right, rep.pixelsWide) {
            guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            let alpha = Double(color.alphaComponent)
            guard alpha > 0.02 else { continue }
            amount += alpha
            // Premultiplied or not, the ratio of a color component to alpha is the pixel's own brightness.
            brightness += alpha * Double(color.redComponent + color.greenComponent + color.blueComponent) / 3
            weightedX += alpha * (Double(x) / scale - rect.minX)
        }
    }
    return (amount, amount > 0 ? brightness / amount : 0, amount > 0 ? weightedX / amount : 0)
}

/// WCAG's contrast ratio of two opaque sRGB colors.
private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
    func luminance(_ color: NSColor) -> Double {
        let color = color.usingColorSpace(.sRGB)!
        func channel(_ value: CGFloat) -> Double {
            let v = Double(value)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(color.redComponent) + 0.7152 * channel(color.greenComponent) + 0.0722 * channel(color.blueComponent)
    }
    let (high, low) = (max(luminance(a), luminance(b)), min(luminance(a), luminance(b)))
    return (high + 0.05) / (low + 0.05)
}

private func gray(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex) / 255, green: CGFloat(hex) / 255, blue: CGFloat(hex) / 255, alpha: 1)
}

// MARK: - The empty menu

@MainActor
@Suite("Status menu: the empty menu, a small wordless drawing beside No sessions (ofs-xjx)")
struct EmptyMenuTests {
    init() { _ = NSApplication.shared }

    @Test("one disabled, draw-only item: No sessions and the hint beside the drawing, one VoiceOver label, the view hidden from VoiceOver")
    func drawnItem() throws {
        let menu = statusMenu()
        menu.showSessions([])
        let item = try #require(menu.emptyItem)
        let view = try #require(item.view as? EmptyMenuView)
        #expect(!item.isEnabled && item.action == nil && item.submenu == nil)
        #expect(item.title == "No sessions")
        #expect(item.subtitle == "Sessions appear when Claude Code uses Offstage's browser tools.")
        #expect(item.accessibilityLabel() == "No sessions. Sessions appear when Claude Code uses Offstage's browser tools.")
        #expect(!view.isAccessibilityElement(), "the drawing is not read; the item's label is")
        #expect(view.content.title == "No sessions" && !view.content.paused)
        #expect(view.frame.width == StatusMenuCard.menuWidth && view.autoresizingMask.contains(.width))
        #expect(view.frame.height >= EmptyMenuView.drawingSize.height + 2 * EmptyMenuView.verticalPadding)
        #expect(view.frame.height < 140, "no sea of white space: the drawing sets the height")
        #expect(menu.sessionTitles == ["No sessions"])
        #expect(view.window == nil, "building the menu shows nothing")
        menu.showSessions([session("a-1", name: "Checkout")])
        #expect(menu.emptyItem == nil)
    }

    @Test("the drawing and the words sit side by side inside the view; right to left they trade sides")
    func layout() throws {
        let view = EmptyMenuView(content: EmptyMenuView.Content(strings: MenuStrings(), paused: false))
        let drawing = view.drawingRect, text = view.textRect
        #expect(drawing.size == EmptyMenuView.drawingSize)
        #expect(abs(drawing.minX - EmptyMenuView.inset) < 0.5 && drawing.maxX + EmptyMenuView.gap <= text.minX + 0.5)
        #expect(view.bounds.contains(drawing) && text.minY >= 0 && text.maxY <= view.bounds.maxY + 0.5)
        #expect(abs(text.maxX - (view.bounds.maxX - EmptyMenuView.inset)) < 0.5)
        view.userInterfaceLayoutDirection = .rightToLeft
        #expect(view.isMirrored)
        let mirroredDrawing = view.drawingRect, mirroredText = view.textRect
        #expect(abs(mirroredDrawing.maxX - (view.bounds.maxX - EmptyMenuView.inset)) < 0.5, "the drawing at the trailing edge")
        #expect(mirroredText.maxX + EmptyMenuView.gap <= mirroredDrawing.minX + 0.5, "the words on its left")
    }

    @Test("the sleeping cat in the light appearance, the moth at the lamp in the dark one, redrawn when it changes")
    func scenes() throws {
        let view = EmptyMenuView(content: EmptyMenuView.Content(strings: MenuStrings(), paused: false))
        view.appearance = NSAppearance(named: .aqua)
        #expect(view.scene == .cat)
        view.appearance = NSAppearance(named: .darkAqua)
        #expect(view.scene == .moth)
        // A view outside a window keeps no pending redraw, so the redraw itself is seen below: each render after a change
        // of appearance draws that appearance's scene.
        view.appearance = NSAppearance(named: .aqua)
        #expect(view.scene == .cat)
        view.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        #expect(view.scene == .moth, "Increase Contrast keeps the dark scene")

        let light = try render(view, appearance: .aqua)
        let dark = try render(view, appearance: .darkAqua)
        let lightInk = ink(in: light, rect: view.drawingRect, viewSize: view.bounds.size)
        let darkInk = ink(in: dark, rect: view.drawingRect, viewSize: view.bounds.size)
        #expect(lightInk.amount > 100 && darkInk.amount > 100, "both draw")
        #expect(lightInk.brightness < 0.35, "dark strokes on the light menu: \(lightInk.brightness)")
        #expect(darkInk.brightness > 0.65, "light strokes on the dark menu: \(darkInk.brightness)")
        // Where each animal is (board points): the cat's back in the pool, the moth by the lamp.
        let origin = view.drawingRect.origin
        let catBack = NSRect(x: origin.x + 76, y: origin.y + 66, width: 10, height: 4)
        let moth = NSRect(x: origin.x + 36, y: origin.y + 34, width: 12, height: 10)
        let size = view.bounds.size
        #expect(ink(in: light, rect: catBack, viewSize: size).amount > ink(in: dark, rect: catBack, viewSize: size).amount * 2)
        #expect(ink(in: dark, rect: moth, viewSize: size).amount > ink(in: light, rect: moth, viewSize: size).amount * 2)
    }

    @Test("each scene is its board's paths: the lamp and floor, the beam and pool while lit, and its own animal")
    func shapes() throws {
        let cat = EmptyMenuDrawing.shapes(.cat, lit: true)
        let moth = EmptyMenuDrawing.shapes(.moth, lit: true)
        #expect(cat.count == EmptyMenuDrawing.beam.count + EmptyMenuDrawing.stage.count + EmptyMenuDrawing.cat.count)
        #expect(moth.count == EmptyMenuDrawing.beam.count + EmptyMenuDrawing.stage.count + EmptyMenuDrawing.moth.count)
        #expect(EmptyMenuDrawing.shapes(.cat, lit: false).count == EmptyMenuDrawing.stage.count + EmptyMenuDrawing.cat.count,
                "paused, the light is off: no beam, no pool")
        #expect(!EmptyMenuDrawing.shapes(.moth, lit: false).contains { $0.wash > 0 })
        // Every shape, placed by its group's transform, stays on the 128 × 96 board.
        let board = NSRect(x: -1, y: -1, width: 130, height: 98)
        for scene in [EmptyMenuView.Scene.cat, .moth] {
            for shape in EmptyMenuDrawing.shapes(scene, lit: true) {
                let path = SVGPathData.path(shape.path)
                path.transform(using: shape.transform)
                #expect(!path.isEmpty && board.contains(path.bounds), "\(scene): \(shape.path) at \(path.bounds)")
            }
        }
        func bounds(_ shapes: [EmptyMenuDrawing.Shape]) -> NSRect {
            shapes.map { shape -> NSRect in
                let path = SVGPathData.path(shape.path)
                path.transform(using: shape.transform)
                return path.bounds
            }.reduce(NSRect.null) { $0.union($1) }
        }
        let catBounds = bounds(EmptyMenuDrawing.cat), mothBounds = bounds(EmptyMenuDrawing.moth)
        #expect(abs(catBounds.midX - 80) < 12 && catBounds.maxY > 84 && catBounds.maxY < 94, "the cat lies in the pool at (80, 86): \(catBounds)")
        #expect(catBounds.minY > 60, "asleep on the floor")
        #expect(abs(mothBounds.midX - 50) < 14 && mothBounds.maxY < 56, "the moth flies up by the lamp: \(mothBounds)")
    }

    @Test("the SVG path reader: absolute and relative commands, numbers run together, arcs and quadratic curves")
    func pathData() {
        let ellipse = SVGPathData.path("M50 86 A30 5.5 0 1 0 110 86 A30 5.5 0 1 0 50 86 Z").bounds
        #expect(abs(ellipse.minX - 50) < 0.1 && abs(ellipse.maxX - 110) < 0.1)
        #expect(abs(ellipse.minY - 80.5) < 0.1 && abs(ellipse.maxY - 91.5) < 0.1)
        let floor = SVGPathData.path("M4 74 H124").bounds
        #expect(floor.minX == 4 && floor.maxX == 124 && floor.minY == 74 && floor.height == 0)
        let head = SVGPathData.path("M7.61 6.3a3 3 0 0 0-3.92 1.3l-1.38 2.79a3 3 0 0 0 1.3 3.91l6.89 3.597a1 1 0 0 0 1.342-.447l3.106-6.211a1 1 0 0 0-.447-1.341z")
        #expect(head.bounds.minX > 1 && head.bounds.maxX < 16 && head.bounds.minY > 5 && head.bounds.maxY < 19, "\(head.bounds)")
        #expect(head.elementCount > 8, "every segment read, the run-together ones too")
        let eyes = SVGPathData.path("M58.6 73.6 Q59.6 74.6 60.6 73.6 M62.4 73.6 Q63.4 74.6 64.4 73.6").bounds
        #expect(abs(eyes.minX - 58.6) < 0.01 && abs(eyes.maxX - 64.4) < 0.01 && eyes.maxY <= 74.6)
        let repeated = SVGPathData.path("M0 0 10 0 10 10").bounds
        #expect(repeated.width == 10 && repeated.height == 10, "pairs after a move are lines")
    }

    @Test("the SVG path reader takes no number that is not finite, and an arc that would overflow is a line, never a trap")
    func pathDataNotFinite() {
        // "1e400" reads as infinity: no number, so the arc stops the path where it was.
        let infinite = SVGPathData.path("M0 0 L5 5 A1e400 1 0 0 1 10 10")
        #expect(infinite.elementCount == 2 && infinite.currentPoint == CGPoint(x: 5, y: 5))
        #expect(SVGPathData.path("M1e400 0 L10 10").elementCount == 0)
        #expect(SVGPathData.path("M0 0 H1e999").elementCount == 1)
        // Finite radii whose squares overflow, and radii too small to square: the end is reached by a line.
        for data in ["M0 0 A1e300 1e300 0 0 1 10 10", "M0 0 A1e-300 1e-300 0 0 1 10 10", "M0 0 A1e308 1 45 1 0 10 10"] {
            let path = SVGPathData.path(data)
            #expect(path.currentPoint == CGPoint(x: 10, y: 10), "\(data)")
            #expect(path.bounds.minX.isFinite && path.bounds.maxY.isFinite, "\(data): \(path.bounds)")
        }
        // Handed straight to the arc: infinite or NaN radii or rotation draw a line; an end that is not finite, nothing.
        let cases: [(radii: CGSize, rotation: CGFloat)] = [(CGSize(width: CGFloat.infinity, height: 1), 0), (CGSize(width: 1, height: CGFloat.nan), 0),
                                                           (CGSize(width: 5, height: 5), CGFloat.infinity)]
        for (radii, rotation) in cases {
            let path = NSBezierPath()
            path.move(to: .zero)
            SVGPathData.appendArc(to: path, from: .zero, to: CGPoint(x: 10, y: 0), radii: radii, rotation: rotation, largeArc: false, sweep: true)
            #expect(path.elementCount == 2 && path.currentPoint == CGPoint(x: 10, y: 0), "\(radii), \(rotation)")
        }
        let open = NSBezierPath()
        open.move(to: .zero)
        SVGPathData.appendArc(to: open, from: .zero, to: CGPoint(x: CGFloat.infinity, y: 0), radii: CGSize(width: 5, height: 5),
                              rotation: 0, largeArc: false, sweep: true)
        #expect(open.elementCount == 1)
    }

    @Test("paused, the light goes off and the words say so: Agents are paused, and what still works")
    func paused() throws {
        let menu = statusMenu()
        menu.showSessions([])
        menu.showPaused(true)
        let item = try #require(menu.emptyItem)
        let view = try #require(item.view as? EmptyMenuView)
        #expect(item.title == "Agents are paused" && view.content.paused)
        #expect(item.subtitle == "They can still read pages. Other calls are refused until you resume.")
        #expect(item.accessibilityLabel() == "No sessions. Agents are paused. They can still read pages. Other calls are refused until you resume.")
        #expect(menu.sessionTitles == ["Agents are paused"])
        // Fainter, and the beam's wash is gone.
        let lit = EmptyMenuView(content: EmptyMenuView.Content(strings: MenuStrings(), paused: false))
        let litInk = ink(in: try render(lit, appearance: .aqua), rect: lit.drawingRect, viewSize: lit.bounds.size)
        let pausedInk = ink(in: try render(view, appearance: .aqua), rect: view.drawingRect, viewSize: view.bounds.size)
        #expect(pausedInk.amount > 20 && pausedInk.amount < litInk.amount * 0.7, "lit \(litInk.amount), paused \(pausedInk.amount)")
        menu.showPaused(false)
        #expect(menu.emptyItem?.title == "No sessions" && (menu.emptyItem?.view as? EmptyMenuView)?.content.paused == false)
    }

    @Test("the drawing is mirrored for a right-to-left language")
    func mirrored() throws {
        let view = EmptyMenuView(content: EmptyMenuView.Content(strings: MenuStrings(), paused: false))
        let leftToRight = ink(in: try render(view, appearance: .aqua), rect: view.drawingRect, viewSize: view.bounds.size)
        view.userInterfaceLayoutDirection = .rightToLeft
        let rightToLeft = ink(in: try render(view, appearance: .aqua), rect: view.drawingRect, viewSize: view.bounds.size)
        #expect(abs(leftToRight.amount - rightToLeft.amount) < leftToRight.amount * 0.02)
        #expect(abs(rightToLeft.centerX - (EmptyMenuView.drawingSize.width - leftToRight.centerX)) < 1,
                "left to right \(leftToRight.centerX), right to left \(rightToLeft.centerX)")
    }

    @Test("the plain drawing (VoiceOver) has no view: a disabled item with the same words, the hint cut in the middle as a row's line is")
    func plain() throws {
        let menu = statusMenu(voiceOver: true)
        menu.showSessions([])
        let hint = "Sessions appear when Claude Code uses Offstage's browser tools."
        let item = try #require(menu.emptyItem)
        #expect(item.view == nil && !item.isEnabled)
        #expect(item.title == "No sessions" && item.subtitle == MenuText.middleCut(hint, limit: MenuText.subtitleBudget))
        #expect(hint.count > MenuText.subtitleBudget && (item.subtitle?.count ?? 0) <= MenuText.subtitleBudget)
        #expect(item.subtitle?.contains("…") == true, "\(item.subtitle ?? "")")
        #expect(item.toolTip == hint, "the whole hint in its tooltip")
        #expect(item.accessibilityLabel() == "No sessions. \(hint)", "VoiceOver reads it whole")
        menu.showPaused(true)
        let paused = try #require(menu.emptyItem)
        let pausedHint = "They can still read pages. Other calls are refused until you resume."
        #expect(paused.title == "Agents are paused" && paused.view == nil)
        #expect((paused.subtitle?.count ?? 0) <= MenuText.subtitleBudget && paused.toolTip == pausedHint)
        #expect(paused.accessibilityLabel()?.hasSuffix(pausedHint) == true)
        let entries = StatusMenuEntry.entries(of: menu.menu)
        #expect(entries.first?.title == "Agents are paused" && entries.first?.kind == .text && entries.first?.toolTip == pausedHint)
        // Drawn, the view wraps the whole hint, and the item keeps it uncut with no tooltip.
        let drawn = statusMenu()
        drawn.showSessions([])
        #expect(drawn.emptyItem?.subtitle == hint && drawn.emptyItem?.toolTip == nil)
    }

    @Test("the words keep 4.5:1 against the menu in both appearances; the hint is not the system's lighter secondary gray")
    func contrastOfTheWords() throws {
        // The menu's background, lightest and darkest, behind its translucency.
        for background in [gray(0xFF), gray(0xE6)] {
            #expect(contrast(EmptyMenuView.hintLight, background) >= 4.5, "light hint on \(background)")
        }
        for background in [gray(0x1C), gray(0x3A)] {
            #expect(contrast(EmptyMenuView.hintDark, background) >= 4.5, "dark hint on \(background)")
        }
        var resolved: [NSColor] = []
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                resolved.append(EmptyMenuView.hintSecondary.usingColorSpace(.sRGB) ?? .clear)
            }
        }
        #expect(resolved == [EmptyMenuView.hintLight.usingColorSpace(.sRGB), EmptyMenuView.hintDark.usingColorSpace(.sRGB)])
        #expect(EmptyMenuView.titleText(EmptyMenuView.Content(strings: MenuStrings(), paused: false), alignment: .natural)
            .attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .labelColor)
    }
}

// MARK: - The read-only icon

@MainActor
@Suite("Status menu: read-only is a crossed pencil, in the rows and in More Sessions")
struct ReadOnlyIconTests {
    @Test("no state uses the padlock, which means a secure connection in the session window")
    func noPadlock() {
        for badge in [SessionBadge.needsYou, .driving, .idle, .paused, .shown] {
            for readOnly in [false, true] {
                let symbol = SessionMenuItems.stateSymbol(for: SessionMenuRow(title: "a", subtitle: nil, badge: badge, isReadOnly: readOnly))
                #expect(symbol?.contains("lock") != true, "\(badge) \(readOnly)")
            }
        }
        #expect(SessionMenuItems.stateSymbol(for: SessionMenuRow(title: "a", subtitle: nil, badge: .idle, isReadOnly: true)) == "pencil.slash")
        #expect(NSImage(systemSymbolName: "pencil.slash", accessibilityDescription: nil) != nil)
    }

    @Test("a read-only row shows it, at the top level and in More Sessions, named Read-only for VoiceOver")
    func rowsAndSubmenus() throws {
        let menu = statusMenu()
        menu.showSessions(rows())
        let top = try #require(menu.menu.items.first { $0.title == "Usage report" })
        #expect(top.image?.accessibilityDescription == "Read-only" && top.image?.isTemplate == true)
        // Enough sessions that the read-only one falls into More Sessions.
        var many = (0..<12).map { session("idle-\($0)", name: "Idle \($0)") }
        many.append(session("usage-9", name: "Usage report", tab: "Usage", readOnly: true))
        menu.showSessions(many)
        let more = try #require(menu.menu.items.first { $0.tag == SessionMenuItems.moreSessionsTag }?.submenu)
        let row = try #require(more.items.first { $0.title == "Usage report" })
        #expect(row.image?.accessibilityDescription == "Read-only")
        #expect(menu.sessionTitles.last == "Usage report")
    }
}

// MARK: - The tables

@MainActor
@Suite("Status menu and notifications: every word from the Menu and Notifications tables (ofs-aoz)")
struct MenuLocalizationTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The keys the code names in `file` with the given prefix.
    private func keysNamed(in files: [String], prefix: String) throws -> Set<String> {
        var keys = Set<String>()
        let pattern = try NSRegularExpression(pattern: #"(?:string|plural|format)\("(\#(prefix)[A-Za-z0-9_.]*)""#)
        for file in files {
            let text = try String(contentsOf: Self.root.appending(path: file), encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                keys.insert((text as NSString).substring(with: match.range(at: 1)))
            }
        }
        return keys
    }

    private func tableKeys(_ table: String) throws -> Set<String> {
        let english = try #require(Localizer.standard.fixed(language: "en"))
        var keys = Set<String>()
        if let url = english.bundle.url(forResource: table, withExtension: "strings") {
            keys.formUnion(try #require(NSDictionary(contentsOf: url) as? [String: String]).keys)
        }
        if let url = english.bundle.url(forResource: table, withExtension: "stringsdict") {
            keys.formUnion(try #require(NSDictionary(contentsOf: url) as? [String: Any]).keys)
        }
        return keys
    }

    @Test("each key the code names is in the English table, and each key in the table is named by the code")
    func keysMatch() throws {
        let menuFiles = ["Sources/HostShell/StatusMenuStrings.swift"]
        let notificationFiles = ["Sources/HostShell/PersonNotifications.swift"]
        let menuNamed = try keysNamed(in: menuFiles, prefix: "menu.")
        let notificationsNamed = try keysNamed(in: notificationFiles, prefix: "notification.")
        let menuTable = try tableKeys("Menu"), notificationsTable = try tableKeys("Notifications")
        #expect(menuNamed.count > 80 && notificationsNamed.count > 20)
        #expect(menuNamed.subtracting(menuTable).isEmpty, "missing from Menu: \(menuNamed.subtracting(menuTable).sorted())")
        #expect(menuTable.subtracting(menuNamed).isEmpty, "unused in Menu: \(menuTable.subtracting(menuNamed).sorted())")
        #expect(notificationsNamed.subtracting(notificationsTable).isEmpty,
                "missing from Notifications: \(notificationsNamed.subtracting(notificationsTable).sorted())")
        #expect(notificationsTable.subtracting(notificationsNamed).isEmpty,
                "unused in Notifications: \(notificationsTable.subtracting(notificationsNamed).sorted())")
    }

    @Test("every entry of the English .strings tables has a comment for the translator above it")
    func translatorComments() throws {
        for table in ["Menu", "Notifications"] {
            let url = Self.root.appending(path: "Sources/HostShell/Resources/en.lproj/\(table).strings")
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.hasPrefix("\"") {
                let above = lines[..<index].last { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
                #expect(above.hasSuffix("*/"), "\(table): \(line)")
            }
        }
    }

    @Test("the words resolve in English: no key shows, the plurals pick their forms, and the pieces join")
    func english() throws {
        let strings = MenuStrings(try #require(Localizer.standard.fixed(language: "en")))
        let words = [
            strings.settings, strings.settingsToolTip, strings.quit, strings.quitToolTip, strings.pause, strings.pauseToolTip,
            strings.resume, strings.resumeToolTip, strings.iconRow, strings.iconRowPaused, strings.agentsPaused, strings.noSessions,
            strings.noSessionsHint, strings.noSessionsLabel, strings.pausedTitle, strings.pausedHint, strings.pausedLabel,
            strings.waitingHeader, strings.sessionsHeader, strings.moreSessions, strings.recentSessions, strings.endAllRecent,
            strings.endAllRecentToolTip, strings.showSession, strings.showSessionToolTip, strings.handoffShowToolTip,
            strings.turnOffReadOnly, strings.turnOffReadOnlyToolTip, strings.savedLoginsFolder, strings.savedLoginsProfile,
            strings.endSession, strings.endSessionToolTip, strings.questionEnded, strings.handoffEnded, strings.handBack,
            strings.handoffPrompt, strings.waitingValue, strings.warning, strings.needsYou, strings.acting, strings.idle,
            strings.paused, strings.shown, strings.readOnly, strings.ended, strings.revealWaiting, strings.stepStillRunning,
            strings.nothingWaiting, strings.ignored,
            strings.savedLoginsToolTip(folder: "checkout", isOn: true), strings.savedLoginsToolTip(profile: "work", isOn: false),
            strings.identityLabel(title: "Checkout", identity: "project · 1a2b3c · default"), strings.answerBy("9:59 AM"),
            strings.takeOverBy("9:59 AM"), strings.answerByLine("9:59 AM"), strings.takeOverByLine("9:59 AM"),
            strings.questionTitle(session: "Checkout", prompt: "Allow?"), strings.handoffReason("A captcha"),
            strings.answerLabel(choice: "Deny", prompt: "Allow?", frameLine: nil), strings.handoffShowLabel(session: "Checkout"),
            strings.endedKeptUntil("9:59 AM"), strings.rowLabel(title: "Checkout", line: "Idle"), strings.revealFailed("Busy"),
            strings.asks(session: "Checkout", prompt: "Allow?"), strings.answerBySentence("9:59 AM"),
            strings.waitingForTakeOver(session: "Checkout"), strings.takeOverBySentence("9:59 AM"), strings.highlighted("Deny"),
            strings.ended(note: "This question ended", session: "Checkout", prompt: "Allow?"), strings.chose("Deny"),
        ] + SessionApprovalRow.Choice.allCases.flatMap { [strings.title($0), strings.toolTip($0)] }
        for word in words {
            #expect(!word.isEmpty && !word.hasPrefix("menu.") && !word.contains("%"), "\(word)")
        }
        #expect(strings.waitingHeader(count: 1) == "Waiting for You · 1" && strings.waitingHeader(count: 2) == "Waiting for You · 2")
        #expect(strings.waitingHeaderLabel(count: 1) == "Waiting for You, 1 session")
        #expect(strings.waitingHeaderLabel(count: 3) == "Waiting for You, 3 sessions")
        #expect(strings.recentSessionsCount(1) == "1 session ended" && strings.recentSessionsCount(4) == "4 sessions ended")
        #expect(strings.moreSessionsCount(3) == "3 more")
        #expect(strings.join("Checkout", "answer by 9:59 AM") == "Checkout · answer by 9:59 AM")
        #expect(strings.joined([]) == nil && strings.joined(["a", "b", "c"]) == "a · b · c")
        #expect(strings.sentences(["One.", "Two."]) == "One. Two.")
        #expect(strings.chose("Deny") == "You chose Deny.")

        let notifications = NotificationStrings(try #require(Localizer.standard.fixed(language: "en")))
        var notificationWords: [String] = [
            notifications.fallbackTitle, notifications.showInMenu, notifications.openSettings, notifications.offerTitle(folder: "checkout"),
            notifications.offerFallbackTitle, notifications.offerQuestion, notifications.offerDetail,
            notifications.offerPrompt(location: "~/checkout"), notifications.offerBody(location: "~/checkout"),
            notifications.useLogin(title: "Shop", site: "shop.example", inside: nil),
            notifications.useLogin(title: "Shop", site: "shop.example", inside: "portal.example"),
            notifications.createPasskey(site: "shop.example", inside: nil), notifications.createPasskey(site: "a.example", inside: "b.example"),
            notifications.signInWithPasskey(site: "shop.example", inside: nil),
            notifications.signInWithPasskey(site: "a.example", inside: "b.example"),
        ]
        notificationWords += PersonWait.Kind.allCases.map { notifications.reason($0) }
        notificationWords += SessionLoginOfferRow.Choice.allCases.flatMap {
            [notifications.title($0), notifications.toolTip($0, location: "~/checkout")]
        }
        for word in notificationWords {
            #expect(!word.isEmpty && !word.hasPrefix("notification.") && !word.contains("%"), "\(word)")
        }
    }

    @Test("a count is formatted in the localizer's locale, and the menu's times in its own")
    func locale() throws {
        let english = try #require(Localizer.standard.fixed(language: "en"))
        let german = MenuStrings(Localizer(bundle: english.bundle, locale: Locale(identifier: "de_DE")))
        #expect(german.recentSessionsCount(1234) == "1.234 sessions ended")
        #expect(MenuText.time(noon, locale: Locale(identifier: "de_DE"), timeZone: utc) == "12:00")
    }
}

// MARK: - The pseudo-localization

/// A pseudo-localization of several English tables, `.strings` and `.stringsdict` alike, in one `pseudo.lproj` folder:
/// every string bracketed, accented and 40% longer (`PseudoLocalization.transform`).
private enum PseudoTables {
    static func localizer(tables: [String], root: URL, growth: Double = 1.4) throws -> Localizer {
        let english = try #require(Localizer.standard.fixed(language: "en"))
        let folder = root.appending(path: "pseudo.lproj", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for table in tables {
            if let source = english.bundle.url(forResource: table, withExtension: "strings") {
                let entries = try #require(NSDictionary(contentsOf: source) as? [String: String])
                let pseudo = entries.mapValues { PseudoLocalization.transform($0, growth: growth) }
                let data = try PropertyListSerialization.data(fromPropertyList: pseudo, format: .xml, options: 0)
                try data.write(to: folder.appending(path: "\(table).strings"))
            }
            if let source = english.bundle.url(forResource: table, withExtension: "stringsdict") {
                let entries = try #require(NSDictionary(contentsOf: source) as? [String: [String: Any]])
                // The plural forms only: the format key's `%#@count@` is not text.
                let forms: Set<String> = ["zero", "one", "two", "few", "many", "other"]
                let pseudo = entries.mapValues { entry in
                    entry.mapValues { value -> Any in
                        guard let rule = value as? [String: Any] else { return value }
                        return Dictionary(uniqueKeysWithValues: rule.map { key, text in
                            (key, forms.contains(key) ? PseudoLocalization.transform(text as? String ?? "", growth: growth) : text)
                        })
                    }
                }
                let data = try PropertyListSerialization.data(fromPropertyList: pseudo, format: .xml, options: 0)
                try data.write(to: folder.appending(path: "\(table).stringsdict"))
            }
        }
        return Localizer(bundle: try #require(Bundle(path: folder.path)), locale: Locale(identifier: "en"))
    }
}

@MainActor
@Suite("Status menu under a pseudo-localization 1.4 times as long (ofs-aoz)")
struct StatusMenuPseudoLayoutTests {
    init() { _ = NSApplication.shared }

    private func withPseudo(_ body: (Localizer) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "menu-pseudo-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(try PseudoTables.localizer(tables: ["Menu", "Notifications"], root: root))
    }

    private func isPseudo(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.hasPrefix("[") && text.hasSuffix("]")
    }

    @Test("the headers, the card, the rows and the icon row take every word from the table, and the card still fits")
    func cardAndRows() throws {
        try withPseudo { pseudo in
            let menu = statusMenu(localizer: pseudo)
            menu.showSessions(rows())
            let items = menu.menu.items
            let header = try #require(items.first { $0.tag == SessionMenuItems.waitingHeaderTag })
            #expect(isPseudo(header.title) && header.title.contains("1"), "\(header.title)")
            #expect(items.contains { $0.isSectionHeader && isPseudo($0.title) && $0.tag != SessionMenuItems.waitingHeaderTag },
                    "the Sessions header")
            // The card: its eyebrow's deadline and its answers come from the table, and its text view is as tall as its text.
            let text = try #require(items.first { $0.tag == SessionMenuItems.questionTextTag })
            let card = try #require(text.view as? QuestionCardTextView)
            let englishCard = QuestionCardTextView(content: card.content, drawing: .cards)
            #expect(card.frame.width == StatusMenuCard.menuWidth)
            #expect(card.frame.height >= englishCard.frame.height)
            let eyebrow = QuestionCardTextView.eyebrow(card.content, endedNote: nil, strings: MenuStrings(pseudo)).string
            #expect(isPseudo(eyebrow) && eyebrow.contains("Vendor portal") && eyebrow.contains("12:01"), "\(eyebrow)")
            let answers = items.compactMap { item -> (NSMenuItem, QuestionCardAnswerView)? in
                guard item.menu === menu.menu, let view = item.view as? QuestionCardAnswerView, view.style == .card else { return nil }
                return (item, view)
            }
            #expect(answers.count == 3)
            for (item, view) in answers {
                #expect(isPseudo(item.title), "\(item.title)")
                let width = NSAttributedString(string: item.title, attributes: [.font: StatusMenuCard.bodyFont]).size().width
                #expect(width + 14 + 8 + 8 <= view.answerRect.width, "\(item.title) fits on its answer")
                #expect(item.accessibilityLabel()?.contains(item.title) == true, "VoiceOver reads the whole answer")
            }
            // The rows: the line cut in the middle within its budget, VoiceOver reading the whole line.
            let strings = MenuStrings(pseudo)
            for row in rows() {
                let item = try #require(items.first { $0.tag == SessionMenuItems.sessionRowTag && $0.title == row.title })
                let line = try #require(row.menuSubtitle(strings))
                #expect(line.contains("["), "the state's word from the table: \(line)")
                let subtitle = try #require(item.subtitle)
                #expect(subtitle.count <= MenuText.subtitleBudget, "\(subtitle)")
                if line.count > MenuText.subtitleBudget {
                    #expect(subtitle.contains("…") && !subtitle.hasPrefix("…") && !subtitle.hasSuffix("…"), "cut in the middle: \(subtitle)")
                }
                let label = try #require(item.accessibilityLabel())
                #expect(label.contains(row.title) && label.contains(line), "\(label)")
                #expect(item.image?.accessibilityDescription.map(isPseudo) == true)
            }
            // The icon row: tooltips and labels from the table.
            for control in menu.actionRow.controls {
                #expect(isPseudo(control.button.toolTip) && isPseudo(control.button.accessibilityLabel()))
            }
            #expect(isPseudo(menu.rowItem.title) && isPseudo(menu.pauseItem.title))
        }
    }

    @Test("Agents paused stays beside the Resume button and is cut at its start when space is short, with the whole note in its tooltip")
    func pausedNote() throws {
        try withPseudo { pseudo in
            let menu = statusMenu(localizer: pseudo)
            menu.showSessions(rows())
            menu.showPaused(true)
            let row = menu.actionRow
            let note = row.pausedNote
            #expect(!note.isHidden && isPseudo(note.stringValue) && note.toolTip == note.stringValue)
            #expect(note.lineBreakMode == .byTruncatingHead)
            let first = try #require(row.controls.first?.button)
            let natural = note.intrinsicContentSize.width
            for width: CGFloat in [StatusMenuCard.menuWidth, 260, 150] {
                row.setFrameSize(NSSize(width: width, height: StatusMenuActionRow.height))
                row.layoutSubtreeIfNeeded()
                #expect(!row.hasAmbiguousLayout, "at \(width)")
                let frame = note.alignmentRect(forFrame: note.frame)
                let resume = row.convert(first.bounds, from: first)
                #expect(abs(frame.maxX - (resume.minX - StatusMenuActionRow.noteGap)) < 0.5, "beside Resume at \(width): \(frame)")
                #expect(frame.minX >= StatusMenuActionRow.noteInset - 0.5, "within the row at \(width): \(frame)")
                if width == 150 { #expect(frame.width < natural - 1, "cut when space is short: \(frame.width) of \(natural)") }
                if width == StatusMenuCard.menuWidth { #expect(abs(frame.width - natural) < 1, "whole when it fits") }
            }
            #expect(isPseudo(row.controls.first?.button.accessibilityLabel()), "Resume Agents from the table")
        }
    }

    @Test("the empty menu's words wrap beside the drawing, and the view grows to hold them")
    func emptyMenu() throws {
        try withPseudo { pseudo in
            let menu = statusMenu(localizer: pseudo)
            menu.showSessions([])
            for paused in [false, true] {
                menu.showPaused(paused)
                let item = try #require(menu.emptyItem)
                let view = try #require(item.view as? EmptyMenuView)
                #expect(isPseudo(item.title) && isPseudo(item.subtitle) && isPseudo(item.accessibilityLabel()))
                let text = view.textRect
                #expect(text.minY >= 0 && text.maxY <= view.bounds.maxY + 0.5, "\(text) in \(view.bounds)")
                #expect(view.frame.height == EmptyMenuView.height(for: view.content))
                #expect(!text.intersects(view.drawingRect))
            }
        }
    }
}
