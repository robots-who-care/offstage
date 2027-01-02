import AppKit
import Foundation
import Testing

@testable import HostShell

@MainActor
@Suite("Localization (ofs-aoz)")
struct LocalizationTests {
    // MARK: the mechanism

    @Test("the English table answers in English, and a key it lacks shows as the key")
    func english() throws {
        let english = try #require(Localizer.standard.fixed(language: "en"))
        #expect(english.string("check.hello", table: "MechanismCheck", comment: "Sample.") == "Hello")
        #expect(english.string("check.nothing", table: "MechanismCheck", comment: "Sample.") == "check.nothing")
    }

    @Test("a second language's table is read from its .lproj folder of the module bundle")
    func german() throws {
        let german = try #require(Localizer.standard.fixed(language: "de"))
        #expect(german.string("check.hello", table: "MechanismCheck", comment: "Sample.") == "Hallo")
    }

    @Test("a plural rule in a .stringsdict picks the form for the count, in each language")
    func plurals() throws {
        let english = try #require(Localizer.standard.fixed(language: "en"))
        let german = try #require(Localizer.standard.fixed(language: "de"))
        #expect(english.plural("check.ended", count: 1, table: "MechanismCheck", comment: "Sample.") == "1 session ended")
        #expect(english.plural("check.ended", count: 3, table: "MechanismCheck", comment: "Sample.") == "3 sessions ended")
        #expect(german.plural("check.ended", count: 1, table: "MechanismCheck", comment: "Sample.") == "1 Sitzung beendet")
        #expect(german.plural("check.ended", count: 3, table: "MechanismCheck", comment: "Sample.") == "3 Sitzungen beendet")
    }

    @Test("a count is formatted with the localizer's locale")
    func countsUseTheLocale() throws {
        let german = try #require(Localizer.standard.fixed(language: "de"))
        #expect(german.plural("check.ended", count: 1234, table: "MechanismCheck", comment: "Sample.") == "1.234 Sitzungen beendet")
    }

    @Test("the pseudo table brackets, accents and lengthens every string and keeps placeholders")
    func pseudoShape() {
        let pseudo = PseudoLocalization.transform("Skip %lld now")
        #expect(pseudo.hasPrefix("[") && pseudo.hasSuffix("]") && PseudoLocalization.transform("Skip").contains("Š"))
        #expect(pseudo.contains("%lld"))
        #expect(pseudo.count >= Int(Double("Skip %lld now".count) * 1.4))
    }

    // MARK: the first run under the pseudo table

    private func pseudoController(renderer: StatusIconRenderer?, root: URL, growth: Double = 1.4) throws -> FirstRunWindowController {
        let pseudo = try PseudoLocalization.localizer(table: "FirstRun", from: .standard, root: root, growth: growth)
        return FirstRunWindowController(renderer: renderer, localizer: pseudo) { _ in }
    }

    private func renderer() throws -> StatusIconRenderer {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let assets = root.appendingPathComponent("assets/menubar")
        let outline = try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-spotlight.svg")))
        let filled = try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-extended-spotlight-filled.svg")))
        return StatusIconRenderer(outline: outline, filled: filled)
    }

    /// Every text field and button under `view` whose text does not fit the box it was given.
    private func clipped(in view: NSView, root: NSView? = nil, margin: CGFloat? = nil) -> [String] {
        var found: [String] = []
        let root = root ?? view
        // A label that keeps one line at its full width can run past the window's edge instead of shrinking.
        let inRoot = view.convert(view.bounds, to: root)
        // 2.5 points of slack: a label's frame is a little wider than its text on each side.
        if let margin, view !== root, inRoot.maxX > root.bounds.maxX - margin + 2.5 || inRoot.minX < root.bounds.minX + margin - 2.5 {
            found.append("\(type(of: view)) spans \(inRoot.minX)...\(inRoot.maxX) of \(root.bounds.width)")
        }
        if let field = view as? NSTextField, let cell = field.cell, !field.stringValue.isEmpty {
            let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: view.frame.width, height: .greatestFiniteMagnitude))
            if needed.height > view.frame.height + 0.5 { found.append("\(field.stringValue) needs height \(needed.height), has \(view.frame.height)") }
            // A wrapping label's height check covers it; a one-line label's natural width must fit the box it was given.
            let natural = cell.cellSize.width
            if field.lineBreakMode != .byWordWrapping, natural > view.frame.width + 0.5 {
                found.append("\(field.stringValue) needs width \(natural), has \(view.frame.width)")
            }
        }
        if let button = view as? NSButton, !button.title.isEmpty {
            let needed = button.cell?.cellSize.width ?? 0
            if needed > view.frame.width + 0.5 { found.append("\(button.title) needs width \(needed), has \(view.frame.width)") }
        }
        for sub in view.subviews { found += clipped(in: sub, root: root, margin: margin) }
        return found
    }

    @Test("under the pseudo table the first run shows every string, nothing clipped, nothing ambiguous, no window shown",
          arguments: [(false, 1.4), (true, 1.4), (true, 2.0)])
    func firstRunFitsLongerText(withGlyphs: Bool, growth: Double) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "offstage-pseudo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try pseudoController(renderer: withGlyphs ? renderer() : nil, root: root, growth: growth)
        let content = try #require(controller.window.contentView)
        content.layoutSubtreeIfNeeded()
        let english = FirstRunText(.standard)
        #expect(controller.text.windowTitle.hasPrefix("[") && controller.text.windowTitle.count >= Int(Double(english.windowTitle.count) * growth))
        #expect(controller.window.title == controller.text.windowTitle)
        #expect(controller.skipButton.title == controller.text.skipTitle && controller.showMenuButton.title == controller.text.showMenuTitle)
        #expect(controller.helpButton.toolTip == controller.text.restoreHeading)
        #expect(controller.text.stateLines.allSatisfy { $0.text.hasPrefix("[") })
        let problems = clipped(in: content, margin: PersonWindowLayout.margin)
        #expect(problems.isEmpty, "\(problems)")
        #expect(!content.hasAmbiguousLayout)
        #expect(controller.window.contentRect(forFrameRect: controller.window.frame).width == PersonWindowLayout.contentWidth + 2 * PersonWindowLayout.margin)
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }

    @Test("under the pseudo table the help popover's text is not clipped either")
    func helpFitsLongerText() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "offstage-pseudo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try pseudoController(renderer: nil, root: root)
        controller.presentHelp = { _, _ in }
        controller.showHelp(nil)
        let popover = try #require(controller.helpPopover)
        let view = try #require(popover.contentViewController?.view)
        view.frame = NSRect(origin: .zero, size: popover.contentSize)
        view.layoutSubtreeIfNeeded()
        #expect(controller.helpTexts.count == 2 && controller.helpTexts.allSatisfy { $0.hasPrefix("[") })
        let problems = clipped(in: view)
        #expect(problems.isEmpty, "\(problems)")
    }

    @Test("every key the first run names exists in its English table, and the English text is what the app shows today")
    func englishTableComplete() throws {
        let english = FirstRunText(.standard)
        let shown = [english.windowTitle, english.statesHeading, english.restoreHeading, english.skipTitle, english.showMenuTitle]
            + english.stateLines.map(\.text) + [english.restore]
        #expect(shown.allSatisfy { !$0.hasPrefix("firstRun.") && !$0.hasPrefix("menuBarHelp.") }, "\(shown)")
        #expect(english.windowTitle == "Welcome to Offstage" && english.skipTitle == "Skip" && english.showMenuTitle == "Show Menu")
    }
}
