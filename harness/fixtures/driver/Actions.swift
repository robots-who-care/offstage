import Foundation
import WebKit

/// Runs a case's scripted actions through the text-extraction SPI.
///
/// Targets are CSS selectors; `a >>> b` pierces an open shadow root. Clicks go
/// by the element's center (so an overlay gets the click, as for a user).
/// Text goes by node identifier, found by the target's aria-label in an
/// extraction, which is how an agent would address it.
@MainActor
final class ActionRunner {
    private let webView: WKWebView
    private let probe: PageProbe
    private let window: NSWindow?
    private let observer: FixtureObserver
    private let expandURL: (String) -> URL?
    /// Notes the driver adds to the report: failed actions and `find_name` counts.
    private(set) var notes: [String] = []
    private(set) var found: [String: Int] = [:]
    private(set) var interactionSummaries: [String] = []
    /// Text-tree extractions taken by the `extract` action, for cases that document what the SPI shows.
    private(set) var extractions: [String] = []

    init(webView: WKWebView, window: NSWindow?, observer: FixtureObserver, expandURL: @escaping (String) -> URL?) {
        self.webView = webView
        self.probe = PageProbe(webView: webView)
        self.window = window
        self.observer = observer
        self.expandURL = expandURL
    }

    /// Finds `sel` (piercing `>>>` shadow roots) into `el`, or returns `{ error }`. Every script below starts with it.
    private static let resolveElement = """
        let scope = document, el = null;
        const parts = sel.split('>>>');
        for (let i = 0; i < parts.length; i++) {
            el = scope.querySelector(parts[i].trim());
            if (!el) return { error: 'not found' };
            if (i < parts.length - 1) { scope = el.shadowRoot; if (!scope) return { error: 'no shadow root' }; }
        }
        """

    private static let locateScript = resolveElement + """
        let r = el.getBoundingClientRect();
        if (r.width === 0 || r.height === 0) return { error: 'zero-size' };
        if (r.bottom < 0 || r.top > innerHeight) { el.scrollIntoView({ block: 'center' }); r = el.getBoundingClientRect(); }
        return { x: r.x + r.width / 2, y: r.y + r.height / 2, label: el.getAttribute('aria-label') };
        """

    /// A script focus() fires trusted focus events but moves no pointer and opens no menu.
    private static let focusScript = resolveElement + """
        el.focus();
        return { focused: document.activeElement === el };
        """

    /// Plain Events, as a framework or an agent shim would dispatch them; always untrusted.
    private static let dispatchScript = resolveElement + """
        for (const type of events) el.dispatchEvent(new Event(type, { bubbles: true }));
        return { dispatched: events.length };
        """

    func run(_ actions: [[String: Any]]) async {
        for action in actions {
            if let wait = action["wait_ms"] as? Int { await pause(milliseconds: wait); continue }
            if let selector = action["click"] as? String { await click(selector) }
            else if let selector = action["hover"] as? String { await hover(selector) }
            else if let spec = action["type"] as? [String: String] { await type(spec) }
            else if let spec = action["keys"] as? [String: String] { await keys(spec) }
            else if let spec = action["select"] as? [String: String] { await select(spec) }
            else if action["extract"] != nil { extractions.append(await extract() ?? "extraction failed") }
            else if let selector = action["focus"] as? String { await focus(selector) }
            else if let spec = action["press"] as? [String: Any] { await press(spec) }
            else if let spec = action["dispatch"] as? [String: Any] { await dispatch(spec) }
            else if let template = action["navigate"] as? String { await navigate(template) }
            else if action["reload"] != nil { await reload() }
            else if action["try_close"] != nil { tryClose() }
            else if let name = action["find_name"] as? String { await findName(name) }
            else if let name = action["click_name"] as? String { await clickName(name) }
            else if let script = action["eval"] as? String { _ = await probe.run(script) }
            else { notes.append("unknown action \(action)") }
            await pause(milliseconds: 300)
        }
    }

    // MARK: Actions

    private func click(_ selector: String) async {
        guard let target = await locate(selector) else { return }
        await perform(.click, "click \(selector)") { $0.location = target.point }
    }

    private func hover(_ selector: String) async {
        guard let target = await locate(selector) else { return }
        await perform(.hover, "hover \(selector)") { $0.location = target.point }
    }

    private func type(_ spec: [String: String]) async {
        guard let selector = spec["target"], let text = spec["text"], let target = await locate(selector) else {
            return notes.append("type: bad spec \(spec)")
        }
        await perform(.click, "focus \(selector)") { $0.location = target.point }
        guard let uid = await nodeIdentifiers(forLabel: target.label).first else {
            return notes.append("type \(selector): no node identifier for label \(target.label ?? "nil")")
        }
        await perform(.textInput, "type \(selector)") { $0.nodeIdentifier = uid; $0.text = text; $0.replaceAll = true }
    }

    /// The key-press action with no node identifier types into whatever has focus.
    private func keys(_ spec: [String: String]) async {
        guard let selector = spec["target"], let text = spec["text"], let target = await locate(selector) else {
            return notes.append("keys: bad spec \(spec)")
        }
        await perform(.click, "focus \(selector)") { $0.location = target.point }
        await perform(.keyPress, "keys \(selector)") { $0.text = text }
    }

    /// `by: "location"` addresses the menu by its center instead of by node identifier.
    private func select(_ spec: [String: String]) async {
        guard let selector = spec["target"], let option = spec["option"], let target = await locate(selector) else {
            return notes.append("select: no target for \(spec)")
        }
        if spec["by"] == "location" {
            return await perform(.selectMenuItem, "select \(selector) by location") { $0.location = target.point; $0.text = option }
        }
        guard let uid = await nodeIdentifiers(forLabel: target.label).first else {
            return notes.append("select \(selector): no node identifier for label \(target.label ?? "nil")")
        }
        await perform(.selectMenuItem, "select \(selector)") { $0.nodeIdentifier = uid; $0.text = option }
    }

    private func focus(_ selector: String) async {
        let outcome = await runScript(Self.focusScript, ["sel": selector], world: .page)
        guard case .value(let value) = outcome, let dict = value as? [String: Any] else {
            return notes.append("focus \(selector): page did not answer")
        }
        if let error = dict["error"] as? String { notes.append("focus \(selector): \(error)") }
        else if dict["focused"] as? Bool != true { notes.append("focus \(selector): element did not take focus") }
    }

    /// Key-press action with no node identifier: goes to whatever has focus.
    /// `{"text": "ArrowDown", "times": 2}`.
    private func press(_ spec: [String: Any]) async {
        guard let text = spec["text"] as? String else { return notes.append("press: bad spec \(spec)") }
        for _ in 0..<(spec["times"] as? Int ?? 1) {
            await perform(.keyPress, "press \(text)") { $0.text = text }
        }
    }

    /// `{"target": sel, "events": ["input", "change"], "world": "page" | "isolated"}`.
    private func dispatch(_ spec: [String: Any]) async {
        guard let selector = spec["target"] as? String, let events = spec["events"] as? [String] else {
            return notes.append("dispatch: bad spec \(spec)")
        }
        let world: WKContentWorld = (spec["world"] as? String) == "isolated" ? .world(name: "offstage-fixture") : .page
        let outcome = await runScript(Self.dispatchScript, ["sel": selector, "events": events], world: world)
        if case .value(let value) = outcome, let dict = value as? [String: Any], let error = dict["error"] as? String {
            notes.append("dispatch \(selector): \(error)")
        } else if case .value = outcome {} else { notes.append("dispatch \(selector): page did not answer") }
    }

    private func runScript(_ body: String, _ arguments: [String: Any], world: WKContentWorld) async -> ScriptOutcome {
        let outcome = await awaitCallback(timeout: 4) { (done: @escaping (ScriptOutcome) -> Void) in
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: world) { result in
                switch result {
                case .success(let value): done(.value(value))
                case .failure(let error): done(.failure(error.localizedDescription))
                }
            }
        }
        return outcome ?? .timedOut
    }

    /// Counts the extraction nodes with this accessible name: more than one is an ambiguous target.
    private func findName(_ name: String) async {
        found[name] = await nodeIdentifiers(forLabel: name).count
    }

    /// Clicks the first node with this accessible name, as an agent would after reading the page.
    private func clickName(_ name: String) async {
        let identifiers = await nodeIdentifiers(forLabel: name)
        found[name] = identifiers.count
        guard let uid = identifiers.first else { return notes.append("click_name \(name): no match") }
        await perform(.click, "click_name \(name)") { $0.nodeIdentifier = uid }
    }

    // MARK: SPI plumbing

    private struct Target { let point: CGPoint; let label: String? }

    private func locate(_ selector: String) async -> Target? {
        let outcome = await probe.run(Self.locateScript, arguments: ["sel": selector])
        guard case .value(let value) = outcome, let dict = value as? [String: Any] else {
            notes.append("locate \(selector): page did not answer")
            return nil
        }
        if let error = dict["error"] as? String {
            notes.append("locate \(selector): \(error)")
            return nil
        }
        guard let x = dict["x"] as? Double, let y = dict["y"] as? Double else { return nil }
        return Target(point: CGPoint(x: x, y: y), label: dict["label"] as? String)
    }

    private func perform(
        _ action: _WKTextExtractionAction,
        _ description: String,
        configure: (_WKTextExtractionInteraction) -> Void
    ) async {
        guard webView.responds(to: NSSelectorFromString("_performInteraction:completionHandler:")) else {
            return notes.append("SPI _performInteraction: missing")
        }
        let interaction = _WKTextExtractionInteraction(action: action)
        configure(interaction)
        let result = await awaitCallback(timeout: 5) { (done: @escaping (_WKTextExtractionInteractionResult) -> Void) in
            webView.offstagePerformInteraction(interaction) { done($0) }
        }
        guard let result else { return notes.append("\(description): interaction timed out") }
        if let summary = result.summary { interactionSummaries.append("\(description): \(summary)") }
        if let error = result.error { notes.append("\(description): \(error.localizedDescription)") }
    }

    /// Node identifiers of interactive nodes whose line mentions `label`.
    private func nodeIdentifiers(forLabel label: String?) async -> [String] {
        guard let label, let text = await extract() else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard line.contains(label), let range = line.range(of: #"uid=([^\s,\]\)"']+)"#, options: .regularExpression)
            else { return nil }
            return String(line[range].dropFirst("uid=".count))
        }
    }

    private func extract() async -> String? {
        guard webView.responds(to: NSSelectorFromString("_extractDebugTextWithConfiguration:completionHandler:")) else {
            return nil
        }
        let configuration = _WKTextExtractionConfiguration()
        configuration.outputFormat = .textTree
        configuration.nodeIdentifierInclusion = .interactive
        configuration.filterOptions = []
        let result = await awaitCallback(timeout: 8) { (done: @escaping (_WKTextExtractionResult) -> Void) in
            webView.offstageExtractDebugText(configuration) { done($0) }
        }
        return result?.textContent
    }
}

// MARK: Native navigation

extension ActionRunner {
    /// A native, app-initiated load (as `load(url:)` in the product would be), awaited to didFinish.
    fileprivate func navigate(_ template: String) async {
        guard let url = expandURL(template) else { return notes.append("navigate: bad url \(template)") }
        let didLoad = await observer.loadAfter(timeout: 6) { self.webView.load(URLRequest(url: url)) }
        if !didLoad { notes.append("navigate \(template): did not finish") }
    }

    fileprivate func reload() async {
        let didLoad = await observer.loadAfter(timeout: 6) { self.webView.reload() }
        if !didLoad { notes.append("reload: did not finish") }
    }

    /// `-[WKWebView _tryClose]`: what closing a tab does; it runs beforeunload first.
    fileprivate func tryClose() {
        let selector = NSSelectorFromString("_tryClose")
        guard webView.responds(to: selector) else { return notes.append("SPI _tryClose missing") }
        webView.perform(selector)
    }
}
