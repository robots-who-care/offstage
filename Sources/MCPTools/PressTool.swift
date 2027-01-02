import Foundation
import MCP
import OffstageEngine

/// The `press` tool (ofs-vhe.20): presses one key or one chord at the focused element
/// and says what it led to. It replaces browser_press_key.
///
/// - **Key.** One key or one chord (`KeyPress`): a named key in any case (Enter, Tab, Escape, ArrowDown, ...), one printable
///   ASCII character, or modifiers joined to a key by `+` (`Meta+ArrowRight`). Text longer than one key is
///   refused, pointing to fill; so is a Meta chord Offstage never presses (`KeyPress.refusedMetaKeys`: the clipboard's,
///   the app's and the window's shortcuts). Both before the tab is resolved, so nothing is sent. The frozen schema has no
///   target: the key goes to the element that has the focus (a click or a fill puts it there).
/// - **Chords, Home, End, PageUp and PageDown need a live tab.** Only the NSEvent route presses them (WebKit's key press,
///   the SPI route, takes no modifier keys and has no spelling for those four keys: it would type their letters, ofs-pn5;
///   `KeyPress.keyPressSpellings` has the measured table), and it needs the tab hosted live, in its parked host window.
///   Home, End, PageUp or PageDown, alone or with modifiers, on a hidden-hosted tab makes the tab live in place first
///   (ofs-cmq, `LiveKeyHostingControl`: the same page, nothing loaded again, its window off every display), and the key
///   then goes by NSEvent; the session's notices say the tab went live and why. When the tab stays hidden (going live on
///   demand is off, the session is pinned to another route, a session window is shown to the person), the key is refused
///   before anything is sent, with the reason and what to use instead. Any other chord on a hidden tab is refused so too:
///   a chord alone never takes a tab live.
/// - **The script route cannot press.** Synthetic key events type nothing, move no focus and submit no form, so a press
///   with no trusted route left (`capabilityUnavailable` with `noInputRoute`) is refused with that reason, pointing to fill
///   for text and click for buttons. A session pinned to the script route (the dev hook) gets the same refusal for a chord.
/// - **After the key.** Enter can submit a form and navigate, so the key and the settle after it (`SettleAfterAction`)
///   run inside one load watch (`watchingNextLoad`), as for click. The reply then has `pageChanged`, the `input:` line,
///   the settle line, the clipboard writes the press caused and the session's page notices; a confirm or prompt the key
///   raised is reported as click reports it (the page is paused; answer it with the dialog tool). No `acceptDialogs`.
/// - **Page text** (the focused element's role and name after the key, a failed load's error, the URL and the title) goes
///   only in the untrusted block. The outcome line names the key as the agent gave it, normalized (`enter` is Enter).
public struct PressTool: ToolRunning {
    /// How long the key itself may take: the route's focus checks and the key's events. The settle after it comes on top
    /// (`SettleAfterAction.longestWait`).
    public static let timeout: Duration = .seconds(10)
    /// The arguments the frozen schema has.
    static let argumentNames: Set<String> = ["key", "tab"]

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let timeout: Duration

    public init(engine: any BrowserEngine, tabs: any TabResolving, timeout: Duration = PressTool.timeout) {
        self.engine = engine
        self.tabs = tabs
        self.timeout = timeout
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        // Checked before the tab is resolved: a bad request takes no page notices and sends nothing.
        let key = try Self.parse(call.arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: ToolArguments(call.arguments).string("tab"))
        let reply: ToolReply
        if key.needsLiveTab, let refusal = await liveOnlyRefusal(key, on: tab) {
            reply = refusal
        } else {
            do {
                reply = try await press(key, on: tab)
            } catch {
                reply = Self.failureReply(for: error)
            }
        }
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Arguments

    /// The one key or chord the call names. `invalidRequest` for an unknown argument, a missing or empty key, text, an
    /// unknown chord, and a Meta chord Offstage never presses.
    static func parse(_ arguments: [String: Value]) throws(EngineError) -> KeyPress {
        if let unknown = arguments.keys.filter({ !argumentNames.contains($0) }).sorted().first {
            throw .invalidRequest("press takes key and tab, not \(unknown)")
        }
        guard let given = try ToolArguments(arguments).string("key"), !given.isEmpty else {
            throw .invalidRequest("press needs key: one key or chord, such as Enter, Tab, ArrowDown, a or Meta+A")
        }
        guard let key = KeyPress.parse(given) else {
            if given.count > 1, given.contains("+") { throw .invalidRequest(unknownChord) }
            throw .invalidRequest(notOneKey)
        }
        if case .chord(let chord) = key, let refusal = KeyPress.refusal(for: chord) {
            throw .invalidRequest(refusal + ", so nothing was sent")
        }
        return key
    }

    static let notOneKey = "press takes one key or one chord, not text: a key name ("
        + KeyPress.namedKeys.joined(separator: ", ")
        + "), one printable character, or modifiers joined to a key by + (Meta+A, Shift+Tab). To type text into a field, use fill"

    static let unknownChord = "key is not a chord press knows: give modifiers (Meta, Control, Alt or Shift) joined by + to one key "
        + "name or printable character, such as Meta+A, Shift+Tab or Control+Shift+Z"

    // MARK: Keys that need a live tab

    /// For a key only a live tab can take (`KeyPress.needsLiveTab`: a chord, Home, End, PageUp or PageDown) on a tab hosted
    /// hidden, before anything is sent: Home, End, PageUp and PageDown, alone or with modifiers (`KeyPress.liveOnDemandKey`),
    /// make the tab live in place (ofs-cmq), and the press then goes on as on any live tab; the refusal when the tab stays
    /// hidden, for any other chord, and on a session pinned to the script route (the dev hook). Nil when the engine does not
    /// say (it then decides), the tab is live, or it went live for the key.
    private func liveOnlyRefusal(_ key: KeyPress, on tab: TabTarget) async -> ToolReply? {
        guard let hosting = engine as? any SessionHostingControl,
              let mode = try? await hosting.hostingMode(ofTab: tab.tab), mode == .hidden else { return nil }
        if let routing = engine as? any SessionInputRouteControl,
           let pin = try? await routing.inputRoutePin(of: tab.session), pin.route == .script {
            return Self.scriptRouteReply(why: "this session's input is pinned to the script route")
        }
        if key.liveOnDemandKey != nil {
            guard let live = engine as? any LiveKeyHostingControl else {
                return Self.keyOnHiddenReply(key, why: "this engine does not make tabs live on demand")
            }
            do {
                guard let why = try await live.goLive(forKey: key, in: tab.tab) else { return nil }
                return Self.keyOnHiddenReply(key, why: why)
            } catch {
                // The person kept this session's window past the lease: counted in the reveal's lease, as a thrown refusal is.
                LeaseRefusals.note([error])
                return Self.failureReply(for: error)
            }
        }
        if case .chord(let chord) = key { return Self.chordOnHiddenReply(chord) }
        return nil
    }

    /// A chord on a tab hosted hidden: nothing sent, why, and what to use instead.
    static func chordOnHiddenReply(_ chord: KeyChord) -> ToolReply {
        .failure("Nothing was sent: \(chord) is a chord, and this tab cannot take one: a hidden tab takes keys through WebKit's key press, which "
            + "takes no modifier keys, and a chord alone never takes a tab live. Press a single key instead (Tab, the arrows, "
            + "Backspace, Delete), use fill to replace a field's text, or click or fill a field by ref to move focus there (in "
            + "place of Shift+Tab).")
    }

    /// Home, End, PageUp or PageDown (`KeyPress.liveOnDemandKey`, alone or with modifiers) on a tab hosted hidden that
    /// Offstage could not make live for it (`why`, in Offstage's words): nothing sent, why, and what works instead. On a Mac
    /// these keys scroll the page and leave the caret where it is (measured on the NSEvent route, ofs-pn5), so the advice
    /// is the caret's keys a hidden tab has (ArrowUp and ArrowDown reach a one-line field's start and end, measured), fill,
    /// and the read, which needs no scrolling.
    static func keyOnHiddenReply(_ key: KeyPress, why: String) -> ToolReply {
        let name = key.liveOnDemandKey ?? key.keys
        let instead = switch name {
        case _ where key.isChord:
            "A chord cannot be pressed here; to select text use fill to replace a field's text, or a read, which covers the whole "
                + "page without scrolling."
        case "Home": "To move the caret to the start of a one-line field press ArrowUp, or use fill to replace a field's text; "
            + "a read covers the whole page without scrolling."
        case "End": "To move the caret to the end of a one-line field press ArrowDown, or use fill to replace a field's text; "
            + "a read covers the whole page without scrolling."
        default: "A read covers the whole page without scrolling, and click and fill scroll their target into view."
        }
        return .failure("Nothing was sent: \(key.keys) is a key this tab cannot press: a hidden tab takes keys through WebKit's "
            + "key press, which has no \(name) key, and Offstage could not make the tab live to press it by NSEvent (\(why)). "
            + instead)
    }

    /// No route here can press keys: the script route never can.
    static func scriptRouteReply(why: String) -> ToolReply {
        var reply = ToolReply.failure("Nothing was sent: no input route here can press keys, and the script route cannot press "
            + "keys at all (its synthetic key events type nothing, move no focus and submit no form). Use fill for text, or "
            + "click for buttons and links.")
        reply.details = ["why: " + why]
        return reply
    }

    // MARK: Pressing

    /// What the press led to: the engine's outcome, the settle after it (nil when the key opened a dialog that pauses the
    /// page) and the first main-frame load that began meanwhile.
    struct Pressed: Sendable, Equatable {
        var outcome: ActionOutcome
        var settle: Result<SettleOutcome, EngineError>?
        var load: MainFrameLoad
    }

    private func press(_ key: KeyPress, on tab: TabTarget) async throws(EngineError) -> ToolReply {
        // The tab before the key, for `pageChanged` and the tabs the page opens; neither read can stop the press.
        let tabsBefore = (try? await engine.tabs(in: tab.session)) ?? []
        let summaryBefore = tabsBefore.first { $0.tab == tab.tab }
        var textBefore: String?
        if summaryBefore?.url != nil { textBefore = try? await engine.read(tab.tab, as: .text, timeout: ClickTool.textReadTimeout).body }
        let pressed = try await Self.pressAndSettle(key, in: tab.tab, using: engine, timeout: timeout)
        let tabsAfter = try? await engine.tabs(in: tab.session)
        let after = tabsAfter?.first { $0.tab == tab.tab }
        var pageChanged = ClickTool.pageChanged(before: summaryBefore, after: after, load: pressed.load)
        let paused = Self.pausingDialog(pressed)
        if pageChanged == nil, let textBefore, paused == nil,
           let textAfter = try? await engine.read(tab.tab, as: .text, timeout: ClickTool.textReadTimeout).body {
            pageChanged = textAfter != textBefore
        }
        // Where the key's effect leaves the focus; a read that fails says nothing about it.
        var focus: FocusedElement??
        if after != nil, paused == nil {
            do { focus = .some(try await engine.focusedElement(in: tab.tab)) } catch { focus = nil }
        }
        let opened = (tabsAfter ?? []).filter { summary in !tabsBefore.contains { $0.tab == summary.tab } }.map(\.tab)
        return Self.reply(for: pressed, key: key, tab: tab.tab, after: after, pageChanged: pageChanged, focus: focus,
                          newTabs: opened)
    }

    /// The key, then (unless it opened a dialog that pauses the page) the settle, inside one load watch.
    static func pressAndSettle(_ key: KeyPress, in tab: TabID, using engine: any BrowserEngine,
                               timeout: Duration) async throws(EngineError) -> Pressed {
        let watched = try await engine.watchingNextLoad(in: tab) { () async throws(EngineError) -> Pressed in
            let outcome = try await engine.perform(.press(keys: key.keys, target: nil), in: tab, timeout: timeout)
            guard outcome.openedDialog == nil else { return Pressed(outcome: outcome, settle: nil, load: .none) }
            return Pressed(outcome: outcome, settle: await SettleAfterAction.wait(in: tab, using: engine), load: .none)
        }
        var pressed = watched.value
        pressed.load = watched.load
        return pressed
    }

    /// The dialog that paused the page during the key or its settle, if any.
    static func pausingDialog(_ pressed: Pressed) -> PageDialog? {
        if let dialog = pressed.outcome.openedDialog { return dialog }
        if case .success(let settle)? = pressed.settle, case .heldDialog(let dialog)? = settle.reason { return dialog }
        return nil
    }

    // MARK: Reply

    /// `focus` is nil when it was not read (the tab closed, or a dialog pauses the page), `.some(nil)` when the focus is on
    /// the page itself.
    static func reply(for pressed: Pressed, key: KeyPress, tab: TabID, after: TabSummary?, pageChanged: Bool?,
                      focus: FocusedElement??, newTabs: [TabID]) -> ToolReply {
        var parts = ["Pressed \(key.keys)."]
        var body: [String] = []
        let paused = pausingDialog(pressed)
        if after == nil {
            parts.append("The tab then closed.")
        } else {
            parts += FillTool.nextPage(pressed.load, body: &body)
            if let paused {
                let place = paused.tab == tab ? "" : " on tab \(paused.tab)"
                parts.append("The page then opened a \(paused.kind.rawValue) (dialog \(paused.id)\(place)), which pauses it until it is answered.")
            }
        }
        if let focus { body.insert(focusLine(focus), at: 0) }
        var details: [String] = []
        if !newTabs.isEmpty {
            let listed = newTabs.map(\.rawValue).joined(separator: ", ")
            details.append("new tab\(newTabs.count == 1 ? "" : "s"): \(listed), opened by the page during the press; "
                + "the current tab stays this one: select \(newTabs.count == 1 ? "it" : "one") with tabs to act on it")
        }
        var page: PageContent?
        if let after {
            page = PageContent(url: after.url?.absoluteString, title: after.title?.isEmpty == false ? after.title : nil)
        }
        if !body.isEmpty {
            page = page ?? PageContent()
            page?.body = body.joined(separator: "\n")
        }
        var reply = ToolReply(outcome: parts.joined(separator: " "), pageChanged: pageChanged, page: page, details: details)
            .withInput(from: pressed.outcome)
        if let settle = pressed.settle, after != nil, paused == nil { reply = reply.withSettle(settle) }
        return reply.withClipboardWrites(from: pressed.outcome)
    }

    /// `focus: textbox "Search" (input)`, `focus: textbox "Password" (input), inside a frame`, a frame element with what its
    /// own document's focus is, or `focus: the page itself`. Page text.
    static func focusLine(_ focus: FocusedElement?) -> String {
        guard let focus else { return "focus: the page itself (no element has the focus)" }
        var line = "focus: " + focus.role
        if !focus.name.isEmpty { line += " " + SnapshotReply.quote(focus.name) }
        line += " (\(focus.tag))"
        switch focus.frame {
        case .mainFrame: break
        case .inside: line += ", inside a frame"
        case .framePage: line += ", a frame whose own page has the focus (no element in it)"
        case .notFollowed: line += ", a frame whose own focus could not be read"
        }
        return line
    }

    /// The reply for a press that failed: no trusted route (the script route's refusal), or what click says for the rest
    /// (an engine error with its recovery hint). The caller adds the page notices.
    static func failureReply(for error: EngineError) -> ToolReply {
        if case .capabilityUnavailable(_, let gap) = error {
            switch gap {
            case .noInputRoute, .notOnRoute(.script): return scriptRouteReply(why: error.description)
            default: break
            }
        }
        return ClickTool.failureReply(for: error)
    }
}
