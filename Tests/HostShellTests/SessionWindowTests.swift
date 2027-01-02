import AppKit
import Credentials
import Foundation
import SPIGuard
import Testing

@testable import HostShell

// The session window (ofs-0rs): the origin field, the sidebar and the bar, the cards, the keys and Hand Back. Every window
// is built and never ordered in: nothing reaches the window server, no clipboard is written, nothing is announced.

/// The world a session window sees, stood in: a clock, the timer's queue, the clipboard, VoiceOver, the mouse buttons and
/// the sidebar's memory.
@MainActor
private final class WindowWorld {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var scheduled: [(delay: Duration, body: @MainActor () -> Void)] = []
    private(set) var copies: [String] = []
    private(set) var announcements: [String] = []
    var buttons = 0
    let memory = RevealFrameMemory(stateDirectory: nil)
    let localizer: Localizer

    init(localizer: Localizer? = nil) throws {
        self.localizer = try localizer ?? #require(Localizer.standard.fixed(language: "en"))
    }

    var environment: RevealEnvironment {
        var environment = RevealEnvironment()
        environment.localizer = localizer
        environment.now = { [unowned self] in self.now }
        environment.timeZone = TimeZone(identifier: "UTC") ?? .current
        environment.schedule = { [unowned self] delay, body in self.scheduled.append((delay, body)) }
        environment.copy = { [unowned self] text in self.copies.append(text) }
        environment.announce = { [unowned self] text, _ in self.announcements.append(text) }
        environment.pressedMouseButtons = { [unowned self] in self.buttons }
        environment.sidebarMemory = memory
        return environment
    }

    var scheduledCount: Int { scheduled.count }

    func runScheduled() {
        let due = scheduled
        scheduled = []
        due.forEach { $0.body() }
    }

    var text: RevealText { RevealText(localizer) }
    func time(_ date: Date) -> String { text.time(date, timeZone: TimeZone(identifier: "UTC") ?? .current) }
}

/// A page on the stage that is not a web view: its address, title, history and zoom, and what the window asked of it.
@MainActor
private final class PageView: NSView, RevealPageProviding {
    @MainActor
    final class Page: RevealPage {
        var url: URL?
        var title: String?
        var canGoBack = false
        var canGoForward = false
        var pageZoom: CGFloat = 1
        private(set) var calls: [String] = []
        private var changed: (@MainActor () -> Void)?

        init(url: URL?, title: String?) {
            self.url = url
            self.title = title
        }

        func goBack() { calls.append("back") }
        func goForward() { calls.append("forward") }
        func reload() { calls.append("reload") }
        func observe(_ changed: @escaping @MainActor () -> Void) -> AnyObject {
            self.changed = changed
            return NSObject()
        }

        /// The page committed a navigation to `url`.
        func commit(_ url: URL) {
            self.url = url
            changed?()
        }

        /// Tells the window something of the page changed, as the web view's observation does.
        func notifyChanged() { changed?() }
    }

    let page: Page
    var revealPage: any RevealPage { page }
    override var acceptsFirstResponder: Bool { true }

    init(_ address: String, title: String?) {
        page = Page(url: URL(string: address), title: title)
        super.init(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// A session window built on its own, with its stage, request and world.
@MainActor
private struct WindowRig {
    let world: WindowWorld
    let stage: NSView
    let controller: RevealWindowController
    var panel: RevealPanel { controller.panel }
    var text: RevealText { world.text }

    init(width: CGFloat = 1000, world: WindowWorld? = nil, pages: [PageView] = [], address: URL? = URL(string: "https://checkout.example.com/pay"),
         configure: (inout RevealRequest) -> Void = { _ in }, onClose: @escaping @MainActor () -> Void = {}) throws {
        self.world = try world ?? WindowWorld()
        let stage = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 700))
        for page in pages { stage.addSubview(page) }
        self.stage = stage
        var request = RevealRequest(claudeSessionID: "claude-a", title: "Checkout flow", content: stage,
                                    contentSize: CGSize(width: width, height: 700), address: { address }, onClose: onClose)
        configure(&request)
        var closeRequested: RevealWindowController?
        let controller = RevealWindowController(request: request, frame: nil, screens: [NSRect(x: 0, y: 0, width: 1800, height: 1100)],
                                                environment: self.world.environment) {
            closeRequested?.request.onClose()
            closeRequested?.close()
            closeRequested?.reportCloseResult()
        }
        closeRequested = controller
        self.controller = controller
    }

    /// Resizes the window's content to `width` (the height kept) and brings the layout up to date.
    func resize(to width: CGFloat) {
        panel.setContentSize(NSSize(width: width, height: 700))
        controller.refreshAll()
    }

    func expectNothingShown(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!panel.isVisible && panel.windowNumber <= 0, "the window reached the window server", sourceLocation: sourceLocation)
    }
}

private func row(_ title: String = "Checkout flow", approvals: [SessionApprovalRow] = [], isReadOnly: Bool = false,
                 profile: SessionProfileLogins? = nil, handoff: SessionHandoffRow? = nil) -> SessionMenuRow {
    SessionMenuRow(title: title, subtitle: nil, badge: approvals.isEmpty ? .shown : .needsYou, claudeSessionID: "claude-a",
                   isReadOnly: isReadOnly, approvals: approvals, profileLogins: profile, handoff: handoff)
}

@MainActor
private func keyEvent(_ characters: String, _ flags: NSEvent.ModifierFlags, keyCode: UInt16 = 0) throws -> NSEvent {
    try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                  characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
}

/// Every text field and button under `view` whose text does not fit the box it was given.
@MainActor
private func clipped(in view: NSView) -> [String] {
    var found: [String] = []
    if view.isHidden { return [] }
    if let field = view as? NSTextField, let cell = field.cell, !field.stringValue.isEmpty, view.frame.width > 0 {
        let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: view.frame.width, height: .greatestFiniteMagnitude))
        if needed.height > view.frame.height + 0.5 { found.append("\(field.stringValue) needs height \(needed.height), has \(view.frame.height)") }
        if field.lineBreakMode != .byWordWrapping, cell.cellSize.width > view.frame.width + 0.5 {
            found.append("\(field.stringValue) needs width \(cell.cellSize.width), has \(view.frame.width)")
        }
    }
    if let button = view as? NSButton, !button.title.isEmpty {
        let needed = button.cell?.cellSize.width ?? 0
        if needed > view.frame.width + 0.5 { found.append("\(button.title) needs width \(needed), has \(view.frame.width)") }
    }
    for sub in view.subviews { found += clipped(in: sub) }
    return found
}

// MARK: - The origin

@Suite("Session window: the origin field's words (ofs-0rs)")
struct RevealOriginTests {
    @Test("https has a lock and its site apart; http says Not Secure with its port; no host says Empty Page or Data Page")
    func states() {
        let secure = RevealOrigin(url: URL(string: "https://www.example.com/a?b=1"))
        #expect(secure.security == .secure && secure.subdomainLabels == ["www"] && secure.site == "example.com" && secure.port == nil)
        #expect(secure.fullAddress == "https://www.example.com/a?b=1" && !secure.isPopup && !secure.isEncoded)
        let http = RevealOrigin(url: URL(string: "http://gateway.home.example.com:8080/admin"))
        #expect(http.security == .notSecure && http.subdomainLabels == ["gateway", "home"] && http.site == "example.com" && http.port == ":8080")
        #expect(RevealOrigin(url: URL(string: "about:blank")).words == .emptyPage)
        #expect(RevealOrigin(url: nil).words == .emptyPage && RevealOrigin(url: nil).security == .hostless)
        let data = RevealOrigin(url: URL(string: "data:text/html,<p>hi</p>"))
        #expect(data.words == .dataPage && data.site == nil && data.fullAddress.hasPrefix("data:"))
        let blob = RevealOrigin(url: URL(string: "blob:https://files.example.com/5c1e"))
        #expect(blob.security == .secure && blob.site == "example.com", "a blob names the origin that made it")
    }

    @Test("the full address leaves out a user name and password: a password never shows, and a host before an @ is not the host")
    func credentials() {
        let password = RevealOrigin(url: URL(string: "https://user:s3cret@www.example.com/a?b=1"))
        #expect(password.fullAddress == "https://www.example.com/a?b=1" && password.site == "example.com")
        let disguised = RevealOrigin(url: URL(string: "https://accounts.example.com@evil.example/login"))
        #expect(disguised.fullAddress == "https://evil.example/login" && disguised.site == "evil.example")
        let blob = RevealOrigin(url: URL(string: "blob:https://user:s3cret@files.example.com/5c1e"))
        #expect(!blob.fullAddress.contains("s3cret") && blob.fullAddress.hasPrefix("blob:https://files.example.com/"), "\(blob.fullAddress)")
        let plain = RevealOrigin(url: URL(string: "https://www.example.com/a@b"))
        #expect(plain.fullAddress == "https://www.example.com/a@b", "an @ in the path is left alone")
    }

    @Test("addresses, localhost and multi-label suffixes are whole sites; a long host keeps its site and gives up labels from the left")
    func sites() {
        let loopback = RevealOrigin(url: URL(string: "http://127.0.0.1:18461/handoff.html"))
        #expect(loopback.site == "127.0.0.1" && loopback.subdomainLabels.isEmpty && loopback.port == ":18461")
        #expect(RevealOrigin(url: URL(string: "http://[::1]:8080/")).site == "[::1]")
        #expect(RevealOrigin(url: URL(string: "http://localhost:3000/")).site == "localhost")
        let uk = RevealOrigin(url: URL(string: "https://shop.example.co.uk/basket"))
        #expect(uk.site == "example.co.uk" && uk.subdomainLabels == ["shop"])
        let long = RevealOrigin(url: URL(string: "https://a.b.login.session-verify.example.net/x"))
        #expect(long.site == "example.net" && long.subdomainLabels == ["a", "b", "login", "session-verify"])
        // Measured in characters: the ellipsis, the labels with their dots, the site.
        let measure: ([String], Bool) -> CGFloat = { labels, elided in
            CGFloat((elided ? 1 : 0) + labels.map { $0.count + 1 }.reduce(0, +) + "example.net".count)
        }
        #expect(RevealOrigin.fittingLabels(long.subdomainLabels, width: 100, measure: measure) == (long.subdomainLabels, false))
        let fitted = RevealOrigin.fittingLabels(long.subdomainLabels, width: 28, measure: measure)
        #expect(fitted.labels == ["session-verify"] && fitted.elided, "whole labels go from the left: \(fitted)")
        let none = RevealOrigin.fittingLabels(long.subdomainLabels, width: 5, measure: measure)
        #expect(none.labels.isEmpty && none.elided, "the site stays even when it alone is too wide")
    }

    @Test("a host that mixes alphabets shows encoded; one in a single alphabet, or Latin with Han, shows as written")
    func lookalikes() {
        let lookalike = RevealOrigin(url: URL(string: "https://www.\u{0430}pple.com/login"))
        #expect(lookalike.isEncoded && (lookalike.site ?? "").hasPrefix("xn--") && lookalike.fullAddress.contains("xn--"),
                "a Cyrillic letter among Latin ones: \(lookalike)")
        let german = RevealOrigin(url: URL(string: "https://www.b\u{00FC}cher.de/"))
        #expect(!german.isEncoded && german.site == "b\u{00FC}cher.de" && german.subdomainLabels == ["www"])
        let japanese = RevealOrigin(url: URL(string: "https://\u{6771}\u{4EAC}abc.jp/"))
        #expect(!japanese.isEncoded, "Han with Latin is a usual mix: \(japanese)")
        #expect(Punycode.decode("bcher-kva") == "b\u{00FC}cher")
        #expect(Punycode.decode("99999999999999999999") == nil, "an overflow is refused, not wrapped")
        #expect(MixedScript.isMixed("\u{0430}pple") && !MixedScript.isMixed("apple"))
    }

    @Test("a label wholly in another alphabet whose letters all look Latin shows encoded, unless the top-level domain is in that alphabet")
    func wholeScriptLookalikes() {
        // "аррӏе" in Cyrillic (а р р ӏ е) reads as "apple"; each label alone mixes nothing.
        let cyrillic = "\u{0430}\u{0440}\u{0440}\u{04CF}\u{0435}"
        let lookalike = RevealOrigin(url: URL(string: "https://\(cyrillic).com/"))
        #expect(lookalike.isEncoded && lookalike.site == "xn--80ak6aa92e.com" && lookalike.fullAddress == "https://xn--80ak6aa92e.com/",
                "\(lookalike)")
        let written = RevealOrigin(url: URL(string: "https://xn--80ak6aa92e.com/"))
        #expect(written.isEncoded && written.site == "xn--80ak6aa92e.com", "the encoded form of the same host")
        let subdomain = RevealOrigin(url: URL(string: "https://\(cyrillic).example.com/"))
        #expect(subdomain.isEncoded && subdomain.site == "example.com", "a lookalike label before the site: \(subdomain)")
        let greek = RevealOrigin(url: URL(string: "https://\u{03BF}\u{03BA}.com/"))
        #expect(greek.isEncoded, "Greek \u{03BF}\u{03BA} reads as \"ok\": \(greek)")
        // At home: a Cyrillic label under a Cyrillic top-level domain, and a word with letters no Latin one looks like.
        let russian = RevealOrigin(url: URL(string: "https://\u{043F}\u{0440}\u{0438}\u{043C}\u{0435}\u{0440}.\u{0440}\u{0444}/"))
        #expect(!russian.isEncoded && russian.site == "\u{043F}\u{0440}\u{0438}\u{043C}\u{0435}\u{0440}.\u{0440}\u{0444}", "\(russian)")
        let home = RevealOrigin(url: URL(string: "https://\(cyrillic).\u{0440}\u{0444}/"))
        #expect(!home.isEncoded, "the lookalike letters under .\u{0440}\u{0444}: \(home)")
        let word = RevealOrigin(url: URL(string: "https://\u{043F}\u{0440}\u{0438}\u{043C}\u{0435}\u{0440}.com/"))
        #expect(!word.isEncoded, "\u{0438} and \u{043C} look like no Latin letter: \(word)")
        #expect(!RevealOrigin(url: URL(string: "https://\u{6771}\u{4EAC}.com/")).isEncoded, "Han under .com")
        #expect(MixedScript.hasWholeScriptLookalike([cyrillic]) && !MixedScript.hasWholeScriptLookalike(["apple", "com"]))
    }

    @Test("a popup says so and names the page that opened it")
    func popups() {
        let popup = RevealOrigin(url: URL(string: "https://pay.quickpay.com/confirm"), isPopup: true,
                                 openerURL: URL(string: "https://shop.tallyhop.com/cart"))
        #expect(popup.isPopup && popup.openerHost == "shop.tallyhop.com" && popup.site == "quickpay.com")
        let blank = RevealOrigin(url: URL(string: "about:blank"), isPopup: true, openerURL: URL(string: "https://shop.tallyhop.com/"))
        #expect(blank.isPopup && blank.words == .emptyPage && blank.openerHost == "shop.tallyhop.com")
    }
}

@MainActor
@Suite("Session window: the origin field (ofs-0rs)")
struct RevealOriginFieldTests {
    @Test("the field elides whole labels from the left as it narrows, never the site, and widens for a site that needs it")
    func elision() throws {
        let text = RevealText(try #require(Localizer.standard.fixed(language: "en")))
        let origin = RevealOrigin(url: URL(string: "https://a.b.login.session-verify.example.net/x"))
        let field = RevealOriginField(text: text, origin: origin)
        field.frame = NSRect(x: 0, y: 0, width: 700, height: RevealOriginField.height)
        field.layout()
        #expect(field.shownLabels == origin.subdomainLabels && !field.isElided)
        field.frame.size.width = 230
        field.layout()
        #expect(field.isElided && !field.shownLabels.isEmpty && origin.subdomainLabels.suffix(field.shownLabels.count) == field.shownLabels[...])
        #expect(field.hostLabel.stringValue.hasPrefix("\u{2026}") && field.hostLabel.stringValue.hasSuffix("example.net"))
        let siteWidth = field.hostString(labels: [], elided: false).size().width
        #expect(field.hostLabel.frame.width >= siteWidth - 0.5, "the site is never cut")
        let wide = RevealOrigin(url: URL(string: "http://averyveryverylongsitenamethatneverends-reallylong.com:8443/"))
        field.show(wide, zoom: 1.5)
        #expect(field.minimumWidthForContent > RevealOriginField.minimumWidth, "a long site widens the field beyond 220")
        #expect(!field.zoomButton.isHidden && field.zoomButton.title == text.percent(1.5))
        field.show(origin, zoom: 1)
        #expect(field.zoomButton.isHidden, "no zoom capsule at actual size")
    }

    @Test("the host draws on one line in full at the least width and at every elision step: the site is never cut or wrapped away")
    func hostNeverWraps() throws {
        let text = RevealText(try #require(Localizer.standard.fixed(language: "en")))
        let addresses = [
            "https://a.b.login.session-verify.example.net/x", "https://login.bank.example-secure.evil.example/",
            "https://www.example.com/", "https://example.com/", "http://gateway.home.example.com:8080/",
            "https://averyveryverylongsitenamethatneverends-reallylong.com/", "about:blank",
        ]
        for address in addresses {
            for (isPopup, zoom) in [(false, CGFloat(1)), (true, 1.5)] {
                let origin = RevealOrigin(url: URL(string: address), isPopup: isPopup, openerURL: URL(string: "https://shop.example.org/"))
                let field = RevealOriginField(text: text, origin: origin)
                field.show(origin, zoom: zoom)
                let least = max(RevealOriginField.minimumWidth, field.minimumWidthForContent.rounded(.up))
                var seen: Set<[String]> = []
                for width in stride(from: least, through: least + 360, by: 1) {
                    field.frame = NSRect(x: 0, y: 0, width: width, height: RevealOriginField.height)
                    field.layout()
                    let label = field.hostLabel
                    let cell = try #require(label.cell)
                    let lines = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: .greatestFiniteMagnitude)).height
                    #expect(label.frame.width >= label.fittingSize.width - 0.5 && lines <= label.frame.height + 0.5,
                            "\(address) at \(width): \(label.stringValue) has \(label.frame.size), needs \(label.fittingSize)")
                    #expect(label.frame.maxX <= width, "\(address) at \(width): past the field")
                    if let site = origin.site { #expect(label.stringValue.hasSuffix(site + (origin.port ?? "")), "\(address) at \(width)") }
                    if seen.insert(field.shownLabels).inserted, !field.shownLabels.isEmpty || field.isElided {
                        #expect(field.drawnWidth(labels: field.shownLabels, elided: field.isElided) <= label.frame.width + 0.5)
                    }
                }
            }
        }
    }

    @Test("VoiceOver reads the address, then the site and whether the connection is secure, and for a popup its opener")
    func accessibility() throws {
        let text = RevealText(try #require(Localizer.standard.fixed(language: "en")))
        let field = RevealOriginField(text: text, origin: RevealOrigin(url: URL(string: "https://login.example.com/")))
        #expect(field.accessibilityLabel() == "Page address: login.example.com")
        #expect(field.accessibilityValue() as? String == "Site: example.com. Secure connection.")
        #expect(field.toolTip == text.originTip && field.accessibilityRole() == .button)
        field.show(RevealOrigin(url: URL(string: "http://127.0.0.1:18461/"), isPopup: true, openerURL: URL(string: "https://shop.tallyhop.com/")), zoom: 1)
        #expect(field.accessibilityLabel() == "Page address: 127.0.0.1:18461")
        #expect(field.accessibilityValue() as? String == "Site: 127.0.0.1. Not Secure. A popup opened by shop.tallyhop.com.")
        #expect(field.toolTip == text.originTipNotSecure)
        field.show(RevealOrigin(url: URL(string: "https://www.\u{0430}pple.com/")), zoom: 1)
        #expect(field.accessibilityLabel()?.contains("mixes alphabets") == true)
        field.show(RevealOrigin(url: URL(string: "about:blank")), zoom: 1)
        #expect(field.accessibilityLabel() == "Page address: Empty Page, about:blank")
        var clicks = 0
        field.onClick = { clicks += 1 }
        #expect(field.accessibilityPerformPress() && clicks == 1)
    }
}

// MARK: - Layout

@MainActor
@Suite("Session window: the sidebar and the bar (ofs-0rs)", .serialized)
struct RevealLayoutTests {
    @Test("at 840 points the sidebar shows beside the page; below, the bar and the toolbar's Tabs and Session; the window keeps its size")
    func switchAt840() throws {
        _ = NSApplication.shared
        let rig = try WindowRig(width: 1000)
        #expect(rig.controller.mode == .sidebar && !rig.controller.sidebarItem.isCollapsed)
        #expect(rig.controller.toolbar.tabs.isHidden && rig.controller.toolbar.session.isHidden && !rig.controller.toolbar.sidebar.isHidden)
        rig.resize(to: 839)
        #expect(rig.controller.mode == .toolbar && rig.controller.sidebarItem.isCollapsed)
        #expect(!rig.controller.toolbar.tabs.isHidden && !rig.controller.toolbar.session.isHidden)
        #expect(rig.controller.toolbar.sidebar.isHidden, "the Sidebar button shows only where the sidebar fits")
        #expect(rig.controller.contentWidth == 839, "the layout never resizes the window")
        rig.resize(to: 840)
        #expect(rig.controller.mode == .sidebar && !rig.controller.sidebarItem.isCollapsed && rig.controller.contentWidth == 840)
        #expect(rig.controller.sidebarItem.maximumThickness == RevealLayoutPolicy.sidebarMinimum, "the page keeps 560 points")
        rig.resize(to: 1200)
        #expect(rig.controller.sidebarItem.maximumThickness == RevealLayoutPolicy.sidebarMaximum)
        #expect(RevealLayoutPolicy.mode(contentWidth: 900, sidebarWidth: 360, wanted: true) == .toolbar, "a wide sidebar needs 920")
        #expect(RevealLayoutPolicy.mode(contentWidth: 2000, sidebarWidth: 280, wanted: false) == .toolbar)
        rig.expectNothingShown()
    }

    @Test("the person's hide is remembered and holds in this window; a later window opens it by itself for a question, remembering nothing")
    func hiddenByThePerson() throws {
        _ = NSApplication.shared
        let world = try WindowWorld()
        let question = SessionApprovalRow(id: 7, prompt: "Use the login for example.com?")
        let first = try WindowRig(world: world)
        first.controller.toggleSidebar()
        #expect(first.controller.mode == .toolbar && first.controller.hiddenThisReveal)
        #expect(world.memory.sidebarPreference.isShown == false)
        first.controller.refresh(row: row(approvals: [question]))
        #expect(first.controller.mode == .toolbar, "hidden in this window: it does not open by itself")
        #expect(!first.controller.bar.isHidden && first.controller.bar.rows.count == 1, "the bar shows the question")
        first.controller.close()

        let second = try WindowRig(world: world)
        #expect(second.controller.mode == .toolbar, "the person's hide is remembered")
        second.controller.refresh(row: row(approvals: [question]))
        #expect(second.controller.mode == .sidebar, "a question opens it by itself")
        #expect(world.memory.sidebarPreference.isShown == false, "opening by itself is not the person's choice")
        second.controller.toggleSidebar()
        second.controller.toggleSidebar()
        #expect(second.controller.mode == .sidebar && world.memory.sidebarPreference.isShown)
        second.expectNothingShown()
    }

    @Test("the sidebar waits while a mouse button is down and for half a second after a click in the page; a narrow window shows the bar")
    func waitsForClicks() throws {
        _ = NSApplication.shared
        let world = try WindowWorld()
        world.memory.rememberSidebar(RevealSidebarPreference(isShown: false))
        let question = SessionApprovalRow(id: 7, prompt: "Use the login?")
        let rig = try WindowRig(world: world)
        world.buttons = 1
        rig.controller.refresh(row: row(approvals: [question]))
        #expect(rig.controller.mode == .toolbar && world.scheduledCount >= 1, "not while the button is down")
        world.buttons = 0
        world.runScheduled()
        #expect(rig.controller.mode == .sidebar)

        let clicked = try WindowRig(world: world)
        let inPage = clicked.controller.pageContainer.convert(NSPoint(x: 50, y: 50), to: nil)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: inPage, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(!clicked.panel.answerBeforeDispatch(click), "a click goes on to the page")
        world.now = world.now.addingTimeInterval(0.2)
        clicked.controller.refresh(row: row(approvals: [question]))
        #expect(clicked.controller.mode == .toolbar, "0.2 s after a click in the page")
        world.now = world.now.addingTimeInterval(0.4)
        world.runScheduled()
        #expect(clicked.controller.mode == .sidebar)

        let narrow = try WindowRig(width: 700, world: world)
        narrow.controller.refresh(row: row(approvals: [question]))
        #expect(narrow.controller.mode == .toolbar && !narrow.controller.bar.isHidden && narrow.controller.contentWidth == 700)
        narrow.expectNothingShown()
    }
}

// MARK: - The sidebar's sections

@MainActor
@Suite("Session window: Tabs, This Page and Session (ofs-0rs)", .serialized)
struct RevealSectionsTests {
    @Test("Tabs lists the pages with the front one shown; choosing one brings it to the front; ⌃Tab steps around; This Page and Copy follow")
    func tabsAndPage() throws {
        _ = NSApplication.shared
        let login = PageView("https://login.tallyhop.com/signin", title: "Tallyhop Login")
        let docs = PageView("https://docs.example.com/guide", title: "Docs")
        let rig = try WindowRig(pages: [login, docs])
        let sidebar = rig.controller.sidebar
        #expect(rig.controller.tabRows.map(\.title) == ["Tallyhop Login", "Docs"])
        #expect(rig.controller.tabRows.map(\.isShown) == [false, true] && rig.controller.tabRows.map(\.host) == ["login.tallyhop.com", "docs.example.com"])
        #expect(sidebar.tableView.numberOfRows == 2 && sidebar.tabCount.stringValue == "2" && sidebar.tabsFootnote.isHidden)
        let cell = try #require(sidebar.tableView.view(atColumn: 0, row: 1, makeIfNecessary: true) as? RevealTabCell)
        #expect(cell.titleLabel.stringValue == "Docs" && !cell.shownLabel.isHidden && cell.tile.stringValue == "E")
        #expect(rig.controller.origin.site == "example.com" && sidebar.addressField.stringValue == "https://docs.example.com/guide")
        rig.controller.copyAddress()
        #expect(rig.world.copies == ["https://docs.example.com/guide"], "Copy gives the full address, and no test writes the clipboard")

        rig.controller.choose(try #require(rig.controller.tabRows.first))
        #expect(rig.stage.subviews.last === login && rig.controller.frontView === login, "a reorder of the stage, as the engine shows a tab")
        #expect(rig.controller.origin.site == "tallyhop.com" && rig.controller.tabRows.map(\.isShown) == [true, false])
        #expect(rig.panel.title == "login.tallyhop.com, Session: Checkout flow")
        #expect(rig.controller.toolbar.tabs.title == "Tallyhop Login" && rig.controller.toolbar.tabs.menu.items.first?.state == .on)
        #expect(rig.panel.answerBeforeDispatch(try keyEvent("\t", .control, keyCode: 48)), "⌃Tab")
        #expect(rig.stage.subviews.last === docs)
        #expect(rig.panel.answerBeforeDispatch(try keyEvent("\t", [.control, .shift], keyCode: 48)), "⌃⇧Tab")
        #expect(rig.stage.subviews.last === login)
        login.page.commit(try #require(URL(string: "https://login.tallyhop.com/mfa")))
        #expect(sidebar.addressField.stringValue == "https://login.tallyhop.com/mfa", "a committed navigation updates This Page")
        rig.expectNothingShown()
    }

    @Test("the toolbar's Tabs item is never wider than 160 points, whatever title the page gives itself")
    func tabsTitleCapped() throws {
        _ = NSApplication.shared
        let long = String(repeating: "A very long page title that keeps going ", count: 8)
        let page = PageView("https://docs.example.com/guide", title: long)
        let rig = try WindowRig(width: 700, pages: [page])
        let title = rig.controller.toolbar.tabs.title
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        #expect(title.hasSuffix("\u{2026}") && long.hasPrefix(String(title.dropLast())), "\(title)")
        #expect((title as NSString).size(withAttributes: [.font: font]).width <= RevealToolbar.tabsTitleWidth)
        #expect(RevealToolbar.truncated("Docs", toWidth: RevealToolbar.tabsTitleWidth) == "Docs")
        #expect(rig.controller.toolbar.tabs.menu.items.first?.title == long, "the menu keeps the whole title")
        rig.expectNothingShown()
    }

    @Test("a tab outside the window is dimmed with the footnote unless the app can show it; a popup names its opener and Show Opener brings it forward")
    func outsideTabsAndPopups() throws {
        _ = NSApplication.shared
        let shop = PageView("https://shop.tallyhop.com/cart", title: "Cart")
        let pay = PageView("https://pay.quickpay.com/confirm", title: "Pay")
        var shown: [String] = []
        let tabs = [
            RevealTab(id: "tab-1", title: "Cart", url: URL(string: "https://shop.tallyhop.com/cart"), viewID: ObjectIdentifier(shop)),
            RevealTab(id: "tab-2", title: "Pay", url: URL(string: "https://pay.quickpay.com/confirm"), openedBy: "tab-1", viewID: ObjectIdentifier(pay)),
            RevealTab(id: "tab-3", title: "Orders", url: URL(string: "https://shop.tallyhop.com/orders")),
        ]
        let rig = try WindowRig(pages: [shop, pay]) { $0.tabs = { tabs } }
        #expect(rig.controller.tabRows.map(\.isChoosable) == [true, true, false])
        #expect(!rig.controller.sidebar.tabsFootnote.isHidden && rig.controller.sidebar.tabsFootnote.stringValue == rig.text.tabsFootnote)
        rig.controller.choose(rig.controller.tabRows[2])
        #expect(rig.stage.subviews.last === pay, "nothing happens for a tab the window cannot show")
        #expect(rig.controller.origin.isPopup && rig.controller.origin.openerHost == "shop.tallyhop.com")
        #expect(!rig.controller.sidebar.openerLine.isHidden && rig.controller.sidebar.openerLine.stringValue == "Opened by shop.tallyhop.com")
        #expect(rig.controller.toolbar.originField.accessibilityValue() as? String == "Site: quickpay.com. Secure connection. A popup opened by shop.tallyhop.com.")
        rig.controller.showOpener()
        #expect(rig.stage.subviews.last === shop && !rig.controller.origin.isPopup && rig.controller.sidebar.openerLine.isHidden)

        let showing = try WindowRig(pages: [PageView("https://shop.tallyhop.com/cart", title: "Cart")]) { request in
            request.tabs = { [RevealTab(id: "tab-3", title: "Orders", url: URL(string: "https://shop.tallyhop.com/orders"))] }
            request.showTab = { shown.append($0) }
        }
        #expect(showing.controller.tabRows.map(\.isChoosable) == [true] && showing.controller.sidebar.tabsFootnote.isHidden)
        showing.controller.choose(showing.controller.tabRows[0])
        #expect(shown == ["tab-3"], "the app shows a tab outside the window")
        showing.expectNothingShown()
    }

    @Test("a listed tab shows its committed address: a navigation that has not committed leaves the field, the title and Tabs as they were")
    func uncommittedNavigation() throws {
        _ = NSApplication.shared
        let page = PageView("https://shop.example.com/login", title: "Sign In")
        var committed = URL(string: "https://shop.example.com/login")
        let rig = try WindowRig(pages: [page]) { request in
            request.tabs = { [RevealTab(id: "tab-1", title: "Sign In", url: committed, viewID: ObjectIdentifier(page))] }
        }
        #expect(rig.controller.origin.site == "example.com" && rig.panel.title == "shop.example.com, Session: Checkout flow")
        // The page sends itself to a server that never answers: the view's own address moves at once, the document does not.
        page.page.url = URL(string: "https://bank.example:8443/")
        page.page.notifyChanged()
        #expect(rig.controller.origin.host == "shop.example.com" && rig.controller.origin.port == nil, "\(rig.controller.origin)")
        #expect(rig.controller.toolbar.originField.origin.host == "shop.example.com")
        #expect(rig.panel.title == "shop.example.com, Session: Checkout flow")
        #expect(rig.controller.sidebar.addressField.stringValue == "https://shop.example.com/login")
        #expect(rig.controller.tabRows.map(\.host) == ["shop.example.com"])
        rig.controller.refresh(row: row())
        #expect(rig.controller.origin.host == "shop.example.com", "the refresh too")
        // It commits.
        committed = URL(string: "https://bank.example:8443/")
        page.page.notifyChanged()
        #expect(rig.controller.origin.site == "bank.example" && rig.controller.origin.port == ":8443")
        #expect(rig.panel.title == "bank.example:8443, Session: Checkout flow")
        rig.expectNothingShown()
    }

    @Test("a web view's document address: its url when it is not loading, else the back-forward list's current item, none before a commit")
    func webViewDocumentAddress() throws {
        let old = URL(string: "https://shop.example.com/login"), loading = URL(string: "https://bank.example:8443/")
        #expect(WebViewRevealPage.documentURL(url: loading, isLoading: true, currentItemURL: old) == old, "a load that has not committed")
        #expect(WebViewRevealPage.documentURL(url: loading, isLoading: true, currentItemURL: nil) == nil, "nothing committed yet")
        #expect(WebViewRevealPage.documentURL(url: loading, isLoading: false, currentItemURL: old) == loading)
    }

    @Test("Session shows the name and where the saved logins come from: a folder, a named profile, or none")
    func session() throws {
        _ = NSApplication.shared
        let rig = try WindowRig()
        let sidebar = rig.controller.sidebar
        #expect(sidebar.sessionName.stringValue == "Checkout flow" && sidebar.loginsValue.stringValue == rig.text.noProfile)
        rig.controller.refresh(row: row("Vendor billing", profile: SessionProfileLogins(storeKey: "k", name: "vendor-billing~3f9a", folder: "vendor-billing")))
        #expect(sidebar.sessionName.stringValue == "Vendor billing" && sidebar.loginsValue.stringValue == "vendor-billing")
        #expect(sidebar.loginsLine.stringValue == "Saved logins from this folder" && !sidebar.loginsLine.isHidden)
        rig.controller.refresh(row: row(profile: SessionProfileLogins(storeKey: "k", name: "work")))
        #expect(sidebar.loginsValue.stringValue == "work" && sidebar.loginsLine.stringValue == "Saved logins from this profile")
        #expect(rig.panel.title.hasSuffix("Session: Checkout flow"))
        rig.resize(to: 700)
        rig.controller.showPopover(.session)
        #expect(rig.controller.lastPopover == .session, "asked for; a window that is not on screen shows no popover")
        #expect(rig.controller.toolbar.sessionButton.accessibilityLabel() == "Session: Checkout flow, shown. Show its name, folder and saved logins.")
        rig.expectNothingShown()
    }
}

// MARK: - Cards

@MainActor
@Suite("Session window: the cards (ofs-0rs)", .serialized)
struct RevealCardTests {
    @Test("a question has the menu's words and answers, Deny set apart, the frame line, no default button, and answers asleep for half a second")
    func question() throws {
        _ = NSApplication.shared
        var answers: [(Int, SessionApprovalRow.Choice)] = []
        let rig = try WindowRig { request in request.answer = { answers.append(($0, $1)) } }
        let deadline = rig.world.now.addingTimeInterval(300)
        let question = SessionApprovalRow(id: 7, prompt: "Use a passkey for example.net?", choices: [.allowOnce, .deny],
                                          frameLine: "It comes from a frame of login.example.net inside portal.example.com.", deadline: deadline)
        rig.controller.refresh(row: row(approvals: [question]))
        let cards = rig.controller.sidebar.cardsStack.arrangedSubviews.compactMap { $0 as? RevealCardView }
        let card = try #require(cards.first)
        #expect(cards.count == 1 && !rig.controller.sidebar.waitingSection.isHidden)
        let time = rig.world.time(deadline)
        #expect(card.content.eyebrow == "Checkout flow · answer by \(time)" && card.content.eyebrowBold == "Checkout flow")
        #expect(card.content.headline == question.prompt && card.content.frameLine == question.frameLine)
        #expect(card.answers.buttons.map(\.title) == ["Allow Once", "Deny"])
        #expect(card.content.answers.map(\.role) == [.plain, .setApart])
        #expect(card.answers.buttons.allSatisfy { $0.keyEquivalent.isEmpty }, "no default button")
        #expect(card.answers.buttons[0].accessibilityLabel() == "Allow Once: \(question.prompt) \(question.frameLine ?? "")")
        #expect(card.answers.buttons[0].accessibilityHelp() == "Checkout flow, answer by \(time)")
        #expect(card.answers.buttons[0].toolTip == "Allow this request only. Offstage asks again the next time.")
        #expect(rig.world.announcements == ["Checkout flow needs you. \(question.prompt) \(question.frameLine ?? "")"])
        // Asleep: a click does nothing until the guard ends.
        #expect(card.answers.buttons.allSatisfy { !$0.isEnabled })
        card.answers.buttons[0].performClick(nil)
        #expect(answers.isEmpty)
        rig.world.runScheduled()
        #expect(card.answers.buttons.allSatisfy { $0.isEnabled })
        rig.controller.refresh(row: row(approvals: [question]))
        #expect(rig.world.announcements.count == 1, "announced once")
        card.answers.buttons[0].performClick(nil)
        #expect(answers.count == 1 && answers.first?.0 == 7 && answers.first?.1 == .allowOnce)
        #expect(rig.controller.items.map(\.key) == ["allowed.7"], "the answered question leaves an Allow's note")
        if case .allowed(let note) = rig.controller.items.first { #expect(!note.signsInAfterHandBack) } else { Issue.record("no note") }
        rig.expectNothingShown()
    }

    @Test("after an answer the next question's answers sleep again for half a second; the Allow's note keeps the question's place")
    func guardAfterAnswer() throws {
        _ = NSApplication.shared
        var answers: [Int] = []
        let rig = try WindowRig { request in request.answer = { id, _ in answers.append(id) } }
        let first = SessionApprovalRow(id: 1, prompt: "Use a passkey for example.net?", choices: [.allowOnce, .deny])
        let second = SessionApprovalRow(id: 2, prompt: "Use a passkey for example.org?", choices: [.allowOnce, .deny])
        let third = SessionApprovalRow(id: 3, prompt: "Use the one-time code?", choices: [.allowOnce, .deny])
        rig.controller.refresh(row: row(approvals: [first, second, third]))
        rig.world.runScheduled()
        func cards() -> [RevealCardView] { rig.controller.sidebar.cardsStack.arrangedSubviews.compactMap { $0 as? RevealCardView } }
        #expect(cards().allSatisfy { $0.answers.buttons.allSatisfy { $0.isEnabled } })
        try #require(cards().first?.answers.buttons.first).performClick(nil)
        #expect(answers == [1])
        #expect(rig.controller.items.map(\.key) == ["allowed.1", "question.2", "question.3"], "the note in the question's place")
        let waiting = cards().filter { !$0.content.answers.isEmpty }
        #expect(waiting.count == 2 && waiting.allSatisfy { $0.answers.buttons.allSatisfy { !$0.isEnabled } }, "asleep again")
        // A quick second click where the first landed does nothing.
        try #require(waiting.first?.answers.buttons.first).performClick(nil)
        #expect(answers == [1])
        rig.world.runScheduled()
        #expect(waiting.allSatisfy { $0.answers.buttons.allSatisfy { $0.isEnabled } })
        // A Deny leaves no note: the cards after it move up, asleep again.
        try #require(waiting.first?.answers.buttons.last).performClick(nil)
        #expect(answers == [1, 2] && rig.controller.items.map(\.key) == ["allowed.1", "question.3"])
        let last = try #require(cards().last)
        #expect(last.content.key == "question.3" && last.answers.buttons.allSatisfy { !$0.isEnabled })
        rig.world.runScheduled()
        #expect(last.answers.buttons.allSatisfy { $0.isEnabled })
        // A note that comes after the question does not move it: its answers keep taking clicks.
        rig.controller.refresh(row: row(approvals: [third], isReadOnly: true))
        #expect(last.answers.buttons.allSatisfy { $0.isEnabled } && rig.controller.items.last?.key == "readOnly")
        // The other presenter: the question shown in the bar is asleep at first, though it was awake in the sidebar.
        rig.resize(to: 700)
        let barQuestion = try #require(rig.controller.bar.rows.first)
        #expect(barQuestion.content.key == "question.3" && barQuestion.answers.buttons.allSatisfy { !$0.isEnabled })
        rig.world.runScheduled()
        #expect(barQuestion.answers.buttons.allSatisfy { $0.isEnabled })
        rig.expectNothingShown()
    }

    @Test("a card is announced when it appears and again when what it announces changes: read-only that stopped a form, a handoff that ended")
    func announcementsThatChange() throws {
        _ = NSApplication.shared
        let world = try WindowWorld()
        var facts = RevealReadOnlyFacts(turnedOnBy: .person, stoppedWrites: 0)
        let deadline = world.now.addingTimeInterval(60)
        let rig = try WindowRig(world: world) { request in
            request.readOnlyFacts = { facts }
            request.handoff = RevealHandoff(reason: nil, deadline: deadline)
        }
        #expect(world.announcements == ["Checkout flow is waiting for you to take over."], "read-only alone says nothing")
        facts.stoppedWrites = 1
        rig.controller.refresh(row: row(isReadOnly: true))
        #expect(world.announcements.last == "Offstage stopped a form this page tried to send.")
        facts.stoppedWrites = 2
        rig.controller.refresh(row: row(isReadOnly: true))
        #expect(world.announcements.count == 2, "the same words are not announced twice")
        world.now = deadline.addingTimeInterval(1)
        rig.controller.refresh(row: row(isReadOnly: true))
        #expect(world.announcements.last == "This handoff ended." && world.announcements.count == 3)
        rig.expectNothingShown()
    }

    @Test("a login's Allow says the agent signs in after the hand-back; Deny leaves no note; a note hides with ×")
    func allowedNotes() throws {
        _ = NSApplication.shared
        let rig = try WindowRig { $0.answer = { _, _ in } }
        let login = SessionApprovalRow(id: 1, prompt: "Use the login for example.com?")
        let other = SessionApprovalRow(id: 2, prompt: "Use the one-time code?")
        rig.controller.refresh(row: row(approvals: [login, other]))
        rig.controller.model.answer(login, with: .allowForSession)
        rig.controller.model.answer(other, with: .deny)
        rig.controller.refresh(row: row(approvals: []))
        #expect(rig.controller.items.map(\.key) == ["allowed.1"])
        let note = try #require(rig.controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        #expect(note.content.sentence == "Allowed. The agent signs in after you hand the page back.")
        #expect(note.content.eyebrow == "Checkout flow · allowed at \(rig.world.time(rig.world.now))")
        let hide = try #require(note.hideButton)
        #expect(hide.accessibilityLabel() == "Hide" && hide.toolTip == "Hide this note")
        hide.performClick(nil)
        #expect(rig.controller.items.isEmpty && rig.controller.sidebar.waitingSection.isHidden)
        rig.expectNothingShown()
    }

    @Test("read-only has its own glyph, says who turned it on and what it stopped, with Turn Off Read-Only")
    func readOnly() throws {
        _ = NSApplication.shared
        var turnedOff = 0
        let rig = try WindowRig { request in
            request.readOnlyFacts = { RevealReadOnlyFacts(turnedOnBy: .agent, stoppedWrites: 1) }
            request.turnOffReadOnly = { turnedOff += 1 }
        }
        rig.controller.refresh(row: row(isReadOnly: true))
        let card = try #require(rig.controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        #expect(card.content.glyph.symbol == "pencil.slash", "not the padlock the address field uses")
        #expect(card.content.eyebrow == "Read-only · turned on by the agent")
        #expect(card.content.headline == "Offstage stopped a form this page tried to send.")
        #expect(card.answers.buttons.map(\.title) == ["Turn Off Read-Only"])
        rig.world.runScheduled()
        card.answers.buttons[0].performClick(nil)
        #expect(turnedOff == 1)
        rig.expectNothingShown()
    }

    @Test("the held note counts the agent's tries; × hides it until it tries again")
    func held() throws {
        _ = NSApplication.shared
        var facts = RevealHeldFacts(since: Date(timeIntervalSince1970: 1_800_000_000))
        let rig = try WindowRig { request in request.heldFacts = { facts } }
        #expect(rig.controller.items.isEmpty, "no note before the agent tries to act")
        facts.attempts = 2
        facts.lastAttempt = facts.since.addingTimeInterval(180)
        rig.controller.refresh(row: row())
        let card = try #require(rig.controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        #expect(card.content.eyebrow == "Acting · held since \(rig.world.time(facts.since))" && card.content.eyebrowBold == "Acting")
        #expect(card.content.sentence == "The agent's actions wait while this window is open. It can still read the page. It tried to act 2 times, last at \(rig.world.time(facts.lastAttempt ?? facts.since)).")
        #expect(card.content.hideTip == "Hide this note until the agent tries to act again")
        try #require(card.hideButton).performClick(nil)
        #expect(rig.controller.items.isEmpty)
        facts.attempts = 3
        rig.controller.refresh(row: row())
        #expect(rig.controller.items.map(\.key) == ["held"], "back at the next try")
        #expect(rig.text.heldTextTried(attempts: 1, time: "10:04 AM").hasSuffix("It tried to act 1 time, last at 10:04 AM."), "the plural rule")
        rig.expectNothingShown()
    }

    @Test("a handoff shows Hand Back in its card (the toolbar's goes), Couldn't Do It only when the app supplies it, and says when it ended")
    func handoff() throws {
        _ = NSApplication.shared
        let world = try WindowWorld()
        let deadline = world.now.addingTimeInterval(600)
        let plain = try WindowRig(world: world) { $0.handoff = RevealHandoff(reason: "Sign in with your security key.", deadline: deadline) }
        let card = try #require(plain.controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        #expect(card.content.eyebrow == "Checkout flow · take over by \(world.time(deadline))")
        #expect(card.content.headline == "Waiting for you to take over" && card.content.sentence == "The agent says: “Sign in with your security key.”")
        #expect(card.answers.buttons.map(\.title) == ["Hand Back"] && card.content.answers.first?.role == .tinted)
        #expect(plain.controller.toolbar.handBack.isHidden, "Hand Back is in the card")
        #expect(world.announcements.contains("Checkout flow is waiting for you to take over."))
        #expect(plain.controller.mode == .sidebar)

        let both = try WindowRig(world: world) { request in
            request.handoff = RevealHandoff(reason: nil, deadline: deadline)
            request.couldNotDoIt = {}
        }
        let bothCard = try #require(both.controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        #expect(bothCard.answers.buttons.map(\.title) == ["Couldn't Do It", "Hand Back"] && bothCard.content.sentence == nil)

        world.now = deadline.addingTimeInterval(1)
        plain.controller.refresh(row: row())
        let ended = try #require(plain.controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        #expect(ended.content.eyebrow == "Checkout flow · ended at \(world.time(deadline))" && ended.content.headline == "This handoff ended.")
        #expect(ended.content.detail == "The agent stopped waiting. Its actions wait until you close the window.")
        #expect(ended.answers.buttons.map(\.title) == ["Hand Back"] && ended.content.answers.first?.role == .plain)
        try #require(ended.hideButton).performClick(nil)
        #expect(plain.controller.items.isEmpty && !plain.controller.toolbar.handBack.isHidden, "Hand Back goes back to the toolbar")
        plain.expectNothingShown()
    }

    @Test("the session's row keeps the handoff current: its words and deadline, a row without words keeps those shown, and one after an ended handoff asks again")
    func handoffFromTheRow() throws {
        _ = NSApplication.shared
        let world = try WindowWorld()
        let rig = try WindowRig(world: world) { request in
            request.handoff = RevealHandoff(reason: "Solve the captcha", deadline: world.now.addingTimeInterval(600))
            request.couldNotDoIt = {}
        }
        #expect(rig.controller.model.handoff == RevealHandoff(reason: "Solve the captcha", deadline: world.now.addingTimeInterval(600)))
        // A stale row that does not carry it yet ends nothing.
        rig.controller.refresh(row: row())
        #expect(rig.controller.items.map(\.key) == ["handoff"] && rig.controller.model.handoffEndedAt == nil)
        // The window took it over: the row's handoff has no deadline now.
        rig.controller.refresh(row: row(handoff: SessionHandoffRow(reason: "Solve the captcha")))
        #expect(rig.controller.model.handoff == RevealHandoff(reason: "Solve the captcha"))
        // A call the registry counts without the handoff's words keeps them.
        rig.controller.refresh(row: row(handoff: SessionHandoffRow()))
        #expect(rig.controller.model.handoff?.reason == "Solve the captcha")
        rig.controller.refresh(row: row())
        #expect(rig.controller.model.handoffEndedAt == world.now)
        let ended = try #require(rig.controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        try #require(ended.hideButton).performClick(nil)
        #expect(rig.controller.items.isEmpty)
        // Another handoff: its card asks again, though the person hid the ended one.
        world.now = world.now.addingTimeInterval(60)
        rig.controller.refresh(row: row(handoff: SessionHandoffRow(reason: "Approve the payment")))
        #expect(rig.controller.model.handoffEndedAt == nil)
        guard case .handoff(let handoff, nil)? = rig.controller.items.first else {
            Issue.record("no live handoff card: \(rig.controller.items)")
            return
        }
        #expect(handoff.reason == "Approve the payment")
        let card = try #require(rig.controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        #expect(card.content.sentence == "The agent says: “Approve the payment”" && card.answers.buttons.map(\.title) == ["Couldn't Do It", "Hand Back"])
        rig.expectNothingShown()
    }

    @Test("the bar shows one question with a link to the next, and the first other note; the link steps through the questions")
    func bar() throws {
        _ = NSApplication.shared
        let rig = try WindowRig(width: 700)
        let questions = (1...3).map { SessionApprovalRow(id: $0, prompt: "Question \($0)?") }
        rig.controller.refresh(row: row(approvals: questions, isReadOnly: true))
        #expect(rig.controller.mode == .toolbar && !rig.controller.bar.isHidden)
        let rows = rig.controller.bar.rows
        #expect(rows.count == 2 && rows[0].content.headline == "Question 1?" && rows[1].content.key == "readOnly")
        let more = try #require(rows[0].moreButton)
        #expect(more.title == "2 more questions" && more.accessibilityLabel() == "2 more questions from Checkout flow")
        more.performClick(nil)
        #expect(rig.controller.bar.rows.first?.content.headline == "Question 2?")
        #expect(rig.controller.sidebar.cardsStack.arrangedSubviews.isEmpty, "one presenter at a time")
        rig.controller.refresh(row: row())
        #expect(rig.controller.bar.isHidden, "nothing waits: no bar")
        rig.expectNothingShown()
    }
}

// MARK: - Keys and closing

@MainActor
@Suite("Session window: keys and Hand Back (ofs-0rs)", .serialized)
struct RevealKeysTests {
    @Test("the browser's keys map to their actions, with no other modifier")
    func mapping() throws {
        _ = NSApplication.shared
        let cases: [(String, NSEvent.ModifierFlags, UInt16, RevealKey?)] = [
            ("[", .command, 33, .back), ("]", .command, 30, .forward), ("r", .command, 15, .reload), ("l", .command, 37, .address),
            ("=", .command, 24, .zoomIn), ("+", [.command, .shift], 24, .zoomIn), ("-", .command, 27, .zoomOut), ("0", .command, 29, .actualSize),
            ("i", [.command, .option], 34, .sidebar), ("\u{02C6}", [.command, .option], 34, .sidebar),
            ("\t", .control, 48, .nextTab), ("\u{19}", [.control, .shift], 48, .previousTab),
            ("r", [.command, .shift], 15, nil), ("l", [.command, .control], 37, nil), ("w", .command, 13, nil), ("\t", [], 48, nil),
            ("r", [.command, .capsLock], 15, .reload),
        ]
        for (characters, flags, code, expected) in cases {
            #expect(RevealKey(event: try keyEvent(characters, flags, keyCode: code)) == expected, "\(characters) \(flags)")
        }
    }

    @Test("the panel answers them before the page: history, reload, zoom with its capsule, the sidebar, ⌘L, and Escape in the sidebar")
    func answers() throws {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        let beeps = HostCounters().snapshot().alertBeepsSuppressed
        let page = PageView("https://checkout.example.com/pay", title: "Pay")
        page.page.canGoBack = true
        let rig = try WindowRig(pages: [page])
        #expect(rig.panel.firstResponder === page, "the page is the first responder at opening")
        #expect(!rig.controller.toolbar.forward.isEnabled && rig.controller.toolbar.back.isEnabled)
        for (characters, code) in [("[", UInt16(33)), ("]", 30), ("r", 15)] {
            #expect(rig.panel.performKeyEquivalent(with: try keyEvent(characters, .command, keyCode: code)))
        }
        #expect(page.page.calls == ["back", "forward", "reload"])
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("=", .command, keyCode: 24)))
        #expect(page.page.pageZoom == 1.15 && !rig.controller.toolbar.originField.zoomButton.isHidden)
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("-", .command, keyCode: 27)))
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("-", .command, keyCode: 27)))
        #expect(page.page.pageZoom == 0.85)
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("0", .command, keyCode: 29)))
        #expect(page.page.pageZoom == 1 && rig.controller.toolbar.originField.zoomButton.isHidden)

        #expect(rig.controller.mode == .sidebar)
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("l", .command, keyCode: 37)), "⌘L")
        let responder = try #require(rig.panel.firstResponder as? NSView)
        #expect(responder.isDescendant(of: rig.controller.sidebar.view), "the full address in This Page is selected")
        #expect(rig.panel.answerBeforeDispatch(try keyEvent("\u{1B}", [], keyCode: 53)), "Escape in the sidebar")
        #expect(rig.panel.firstResponder === page, "the page has the focus back")
        #expect(!rig.panel.answerBeforeDispatch(try keyEvent("\u{1B}", [], keyCode: 53)), "Escape in the page is the page's")

        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("i", [.command, .option], keyCode: 34)), "⌥⌘I")
        #expect(rig.controller.mode == .toolbar && rig.panel.firstResponder === page, "the page keeps the focus as the layout changes")
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("l", .command, keyCode: 37)))
        #expect(rig.controller.lastPopover == .address, "in the toolbar layout ⌘L opens the origin field's popover")
        #expect(HostCounters().snapshot().alertBeepsSuppressed == beeps, "no alert sound")
        rig.expectNothingShown()
    }

    @Test("after ⌘L, ⌘C copies the address and ⌘A selects it, and the page gets neither; in the page the keys are the page's")
    func editKeysInTheSidebar() throws {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        let beeps = HostCounters().snapshot().alertBeepsSuppressed
        let page = PageView("https://checkout.example.com/pay?step=2", title: "Pay")
        var edits: [PersonEditingCommand] = []
        let rig = try WindowRig(pages: [page]) { request in request.performEdit = { edits.append($0) } }
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("l", .command, keyCode: 37)), "⌘L")
        #expect(!rig.controller.pageHasFocus)
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("c", .command, keyCode: 8)), "⌘C")
        #expect(rig.world.copies == ["https://checkout.example.com/pay?step=2"], "the address, through the window's clipboard seam")
        for (characters, code) in [("a", UInt16(0)), ("x", 7), ("v", 9), ("z", 6)] {
            #expect(rig.panel.performKeyEquivalent(with: try keyEvent(characters, .command, keyCode: code)), "⌘\(characters) is answered")
        }
        #expect(edits.isEmpty, "the page got none of them: \(edits)")
        #expect(rig.world.copies.count == 1)
        #expect(rig.panel.answerBeforeDispatch(try keyEvent("\u{1B}", [], keyCode: 53)))
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("c", .command, keyCode: 8)))
        #expect(edits == [.copy] && rig.world.copies.count == 1, "back in the page, ⌘C is the page's")
        #expect(HostCounters().snapshot().alertBeepsSuppressed == beeps, "no alert sound")
        rig.expectNothingShown()
    }

    @Test("the origin field's popover answers ⌘C with its selected address and every other Edit key with nothing, never the alert sound")
    func editKeysInThePopover() throws {
        _ = NSApplication.shared
        let text = RevealText(try #require(Localizer.standard.fixed(language: "en")))
        var copied: [String] = []
        let origin = RevealOrigin(url: URL(string: "https://login.example.com/start"))
        let controller = RevealPopovers.address(origin, text: text, copy: {}, copyText: { copied.append($0) }, showOpener: {})
        let holder = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        holder.isReleasedWhenClosed = false
        holder.contentViewController = controller
        let stack = try #require(controller.view as? RevealPopoverStack)
        let address = try #require(stack.arrangedSubviews.first as? NSTextField)
        #expect(holder.makeFirstResponder(address))
        address.currentEditor()?.selectAll(nil)
        #expect(stack.performKeyEquivalent(with: try keyEvent("c", .command, keyCode: 8)))
        #expect(copied == ["https://login.example.com/start"])
        #expect(stack.performKeyEquivalent(with: try keyEvent("v", .command, keyCode: 9)) && copied.count == 1)
        #expect(!stack.performKeyEquivalent(with: try keyEvent("k", .command, keyCode: 40)), "not an Edit key")
        #expect(!holder.isVisible && holder.windowNumber <= 0)
    }

    @Test("the person's zoom is put back as the window closes, so the agent gets its page at the zoom it had")
    func zoomPutBack() throws {
        _ = NSApplication.shared
        let page = PageView("https://checkout.example.com/pay", title: "Pay")
        page.page.pageZoom = 0.85
        let other = PageView("https://docs.example.com/guide", title: "Docs")
        let rig = try WindowRig(pages: [other, page])
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("=", .command, keyCode: 24)))
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("=", .command, keyCode: 24)))
        #expect(page.page.pageZoom == 1.15)
        rig.controller.choose(try #require(rig.controller.tabRows.first))
        #expect(rig.panel.performKeyEquivalent(with: try keyEvent("-", .command, keyCode: 27)))
        #expect(other.page.pageZoom == 0.85)
        rig.controller.handBack()
        #expect(rig.controller.isClosed && page.page.pageZoom == 0.85 && other.page.pageZoom == 1, "each page at its own zoom again")
        rig.expectNothingShown()
    }

    @Test("Hand Back, ⌘W and the close button hand the page back the same way; Couldn't Do It says so after the pages went back")
    func handBack() throws {
        _ = NSApplication.shared
        var events: [String] = []
        let handed = try WindowRig(configure: { request in
            request.handoff = RevealHandoff(reason: "Finish the payment.", deadline: nil)
            request.handedBack = { events.append("handed back") }
            request.couldNotDoIt = { events.append("could not do it") }
        }, onClose: { events.append("pages back") })
        handed.controller.toolbar.actions.handBack()
        #expect(events == ["pages back", "handed back"] && handed.controller.isClosed)

        events = []
        let couldNot = try WindowRig(configure: { request in
            request.handoff = RevealHandoff(reason: nil, deadline: nil)
            request.handedBack = { events.append("handed back") }
            request.couldNotDoIt = { events.append("could not do it") }
        }, onClose: { events.append("pages back") })
        couldNot.world.runScheduled()
        let card = try #require(couldNot.controller.sidebar.cardsStack.arrangedSubviews.first as? RevealCardView)
        try #require(card.answers.buttons.first { $0.title == "Couldn't Do It" }).performClick(nil)
        #expect(events == ["pages back", "could not do it"])

        events = []
        let keyed = try WindowRig(configure: { $0.handedBack = { events.append("handed back") } }, onClose: { events.append("pages back") })
        #expect(keyed.panel.performKeyEquivalent(with: try keyEvent("w", .command, keyCode: 13)))
        #expect(events == ["pages back", "handed back"], "⌘W is Hand Back")
        #expect(keyed.controller.toolbar.handBack.title == "Hand Back" && !keyed.controller.toolbar.handBack.isHidden)
        #expect(keyed.panel.standardWindowButton(.closeButton)?.accessibilityHelp() == "Hands the page back to the agent.")
        handed.expectNothingShown()
        keyed.expectNothingShown()
    }

    @Test("the window's focus goes to the app while it is open, and not once it is closed")
    func focus() throws {
        _ = NSApplication.shared
        var seen: [Bool] = []
        let rig = try WindowRig { $0.focusChanged = { seen.append($0) } }
        rig.controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: rig.panel))
        rig.controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: rig.panel))
        #expect(seen == [true, false])
        rig.controller.handBack()
        rig.controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: rig.panel))
        #expect(seen == [true, false], "a closed window reports nothing")
        let silent = try WindowRig()
        silent.controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: silent.panel))
        rig.expectNothingShown()
        silent.expectNothingShown()
    }

    @Test("a sheet on the window (the page's file chooser) is not focus lost")
    func sheetIsNotFocusLost() throws {
        _ = NSApplication.shared
        var seen: [Bool] = []
        let rig = try WindowRig { $0.focusChanged = { seen.append($0) } }
        var sheet = true
        rig.controller.sheetIsUp = { sheet }
        rig.controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: rig.panel))
        #expect(seen.isEmpty, "the person is choosing a file, still in the window")
        sheet = false
        rig.controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: rig.panel))
        rig.controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: rig.panel))
        #expect(seen == [true, false], "a real resign still counts once the sheet is gone")
        rig.expectNothingShown()
    }
}

// MARK: - Longer translations

@MainActor
@Suite("Session window under the pseudo table (ofs-0rs)", .serialized)
struct RevealPseudoLocalizationTests {
    private func pseudoRig(width: CGFloat, root: URL) throws -> WindowRig {
        let pseudo = try PseudoLocalization.localizer(table: RevealText.table, from: .standard, root: root, growth: 1.4)
        let world = try WindowWorld(localizer: pseudo)
        let login = PageView("http://127.0.0.1:18461/signin", title: "Tallyhop Login")
        let docs = PageView("https://docs.example.com/guide", title: "Docs")
        let rig = try WindowRig(width: width, world: world, pages: [login, docs]) { request in
            request.handoff = RevealHandoff(reason: "Sign in with your security key.", deadline: world.now.addingTimeInterval(600))
            request.couldNotDoIt = {}
            request.turnOffReadOnly = {}
            request.readOnlyFacts = { RevealReadOnlyFacts(turnedOnBy: .agent, stoppedWrites: 1) }
            request.heldFacts = { RevealHeldFacts(since: world.now, attempts: 3, lastAttempt: world.now) }
        }
        let question = SessionApprovalRow(id: 7, prompt: "Use a passkey for example.net?", choices: [.allowOnce, .allowForSession, .deny],
                                          frameLine: "It comes from a frame of login.example.net inside portal.example.com.",
                                          deadline: world.now.addingTimeInterval(300))
        rig.controller.refresh(row: row(approvals: [question, SessionApprovalRow(id: 8, prompt: "Use the login?")], isReadOnly: true,
                                        profile: SessionProfileLogins(storeKey: "k", name: "vendor-billing~3f9a", folder: "vendor-billing")))
        rig.world.runScheduled()
        return rig
    }

    @Test("at 1.4 times the English length the sidebar shows every string, nothing clipped")
    func sidebar() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "offstage-pseudo-reveal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let rig = try pseudoRig(width: 1000, root: root)
        #expect(rig.controller.mode == .sidebar)
        let content = try #require(rig.panel.contentView)
        for _ in 0..<3 { content.layoutSubtreeIfNeeded() }
        #expect(rig.text.waitingSection.hasPrefix("[") && rig.text.heldTextTried(attempts: 3, time: "1").hasPrefix("["),
                "the pseudo tables are read, plurals included")
        let problems = clipped(in: rig.controller.sidebar.view)
        #expect(problems.isEmpty, "\(problems)")
        #expect(rig.controller.sidebar.cardsStack.arrangedSubviews.count == 5)
        rig.expectNothingShown()
    }

    @Test("at 1.4 times the English length the bar and the toolbar's origin field keep every string, nothing clipped")
    func toolbar() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "offstage-pseudo-reveal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for width: CGFloat in [620, 820] {
            let rig = try pseudoRig(width: width, root: root.appending(path: "\(Int(width))"))
            #expect(rig.controller.mode == .toolbar)
            let bar = rig.controller.bar.view
            bar.frame = NSRect(x: 0, y: 0, width: width, height: 400)
            for _ in 0..<3 {
                bar.layoutSubtreeIfNeeded()
                bar.frame.size.height = bar.fittingSize.height
            }
            let problems = clipped(in: bar)
            #expect(problems.isEmpty, "\(width): \(problems)")
            #expect(rig.controller.bar.rows.count == 2 && rig.controller.bar.rows[0].moreButton?.title.hasPrefix("[") == true)
            let field = rig.controller.toolbar.originField
            field.frame = NSRect(x: 0, y: 0, width: max(RevealOriginField.minimumWidth, field.minimumWidthForContent), height: RevealOriginField.height)
            field.layout()
            #expect(clipped(in: field).isEmpty, "\(clipped(in: field))")
            #expect(field.hostLabel.stringValue.hasSuffix("127.0.0.1:18461") || field.hostLabel.stringValue.hasSuffix("example.com"))
            rig.expectNothingShown()
        }
    }
}
