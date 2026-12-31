import AppKit
import Foundation

/// One product cell (ofs-vhe.21): a hosting mode the product uses for hidden sessions, a production input route, and
/// whether the input comes after a dwell.
struct ProductCellConfig {
    /// The product's `HostingMode`: `hidden` (no window, the default) or `live` (a parked window, occlusion off).
    let mode: String
    /// `production-spi` (the SPI driver) or `production-nsevent` (the NSEvent driver, ofs-5uz.3; live only).
    let route: String
    /// Longest time to leave the loaded tab untouched before any input; it ends as soon as the product reports the
    /// tab's WebContent process suspended. 0 means no dwell. A live page never suspends, so a live dwell cell dwells
    /// hidden and moves the session to live hosting just before the input (`ProductTrialRunner.drive`).
    let dwellCapSeconds: Int

    var isNSEvent: Bool { route == ProductTrialRunner.nseventRoute }
}

/// Drives one product cell through the app's own engine (`ProductLink`, `Sources/Offstage/DevGateProduct.swift`):
/// the session and tab are made by `WebKitEngine` in the cell's hosting mode, the fixture is loaded by the product's
/// `navigate` from the loopback server, the targets are refs from the product's own snapshot read, and every input is
/// `WebKitEngine.perform` (the actionability checks, the input router pinned to the cell's route, the production
/// `SPIInputDriver` or, in `production-nsevent` cells, the production `NSEventInputDriver` with the interaction SPI
/// treated as missing, ofs-5uz.3). The gate itself sends no input and calls no private API here: what it adds is the page
/// probe (the fixture's log, read through the product's `evaluate` in the page world), the window audit and the focus
/// watch.
///
/// The NSEvent cells add a key press, a chord and a scroll, and expect hover and select to be the route's gaps: refused
/// before anything is sent, in the product's words (docs/architecture.md, "The NSEvent input route").
///
/// Each step passes on what the page or the product's own delegates saw, under the product's documented policies
/// (docs/architecture.md, "Page policies"): a file chooser is refused at once and counted; a popup becomes a tab of
/// the session; a confirm is held for the agent and answered through the product's dialog path; an alert is accepted
/// at once; a one-time code is one fill that text entry types per key.
@MainActor
final class ProductTrialRunner {
    nonisolated static let spiRoute = "production-spi"
    nonisolated static let nseventRoute = "production-nsevent"

    /// The fixture's elements, by what the product's read shows for each: the accessible name, or for an element whose
    /// role takes no name from its content (the hover target, a plain `div`: `generic [ref=N]: SpikeHoverTarget`) its
    /// own text.
    static let targets: [String: String] = [
        "clickTarget": "SpikeClickTarget", "textField": "SpikeTextField", "popupTarget": "SpikePopupTarget",
        "fileInput": "SpikeFileInput", "hoverTarget": "SpikeHoverTarget", "otp0": "SpikeOtpDigit1",
        "menu": "SpikeMenu", "confirmTarget": "SpikeConfirmTarget", "alertTarget": "SpikeAlertTarget",
    ]

    private let link: ProductLink
    private let fixtureURL: URL
    private let focusWatch: FocusWatch
    private let displayWatch: DisplayWatch
    private var sampler: WindowSampler?
    private var session = ""
    private var tab = ""
    private var refs: [String: String] = [:]

    init(link: ProductLink, fixtureURL: URL, focusWatch: FocusWatch, displayWatch: DisplayWatch) {
        self.link = link
        self.fixtureURL = fixtureURL
        self.focusWatch = focusWatch
        self.displayWatch = displayWatch
    }

    func run(_ config: ProductCellConfig) async -> [String: Any] {
        var result: [String: Any] = [
            "mode": config.mode, "route": config.route, "driver": "production", "policy": "product",
            "dwellCapSeconds": config.dwellCapSeconds, "extended": true,
        ]
        let spiMark = SPIGate.queriedNames
        let displayEventMark = displayWatch.eventCount
        let activeSampler = WindowSampler(displayWatch: displayWatch)
        sampler = activeSampler
        activeSampler.begin()
        defer {
            activeSampler.end()
            sampler = nil
        }
        activeSampler.currentStep = "load"
        let activationsBefore = focusWatch.activationCount
        let frontmostBefore = FocusWatch.frontmostProcessID()
        // The product's injection-scope counts around the cell: every NSEvent send of the NSEvent route opens one span.
        let scopeBefore = await scopeCounts()
        // A live dwell cell loads and dwells hidden: a live page never suspends.
        let hostingAtLoad = config.mode == "live" && config.dwellCapSeconds > 0 ? "hidden" : config.mode
        let opened = await link.send([
            "op": "open", "hosting": hostingAtLoad, "route": config.isNSEvent ? "nsevent" : "spi",
            "url": fixtureURL.absoluteString, "timeoutMs": 15_000,
        ])
        guard opened["error"] == nil, let session = opened["session"] as? String, let tab = opened["tab"] as? String else {
            result["error"] = "the product did not open the fixture: \(opened["error"] ?? "no session or tab in its reply")"
            return result
        }
        self.session = session
        self.tab = tab
        result["opened"] = opened
        let window = opened["window"] as? [String: Any] ?? [:]
        result["windowFrame"] = window["frame"] ?? NSNull()
        result["windowIsVisible"] = window["isVisible"] ?? false

        result.merge(await drive(config)) { $1 }

        let tabsAtEnd = await link.send(["op": "tabs", "session": session])
        let ownWindow = ((tabsAtEnd["tabs"] as? [[String: Any]])?.first { $0["tab"] as? String == tab })?["window"] as? [String: Any] ?? [:]
        result["tabsAtEnd"] = tabsAtEnd
        result["windowIsKey"] = ownWindow["isKey"] ?? false
        result["windowFrameAfter"] = ownWindow["frame"] ?? NSNull()
        result["appIsActive"] = NSApp.isActive
        result["appActivations"] = focusWatch.activationCount - activationsBefore
        // Another app coming to the front is the user working, not a steal; only this process becoming frontmost counts.
        let frontmostAfter = FocusWatch.frontmostProcessID()
        result["frontmostChanged"] = frontmostAfter != frontmostBefore
        result["frontmostBecameSelf"] = frontmostAfter == ProcessInfo.processInfo.processIdentifier && frontmostBefore != frontmostAfter
        result["onScreenWindows"] = ownOnScreenWindows()
        result["displayEventsDuringTrial"] = displayWatch.events(since: displayEventMark)
        result["displaysAtEnd"] = currentDisplays()
        // Closed while the sampler still runs, so a window shown on the way out is caught too.
        activeSampler.currentStep = "close"
        result["closed"] = await link.send(["op": "close", "session": session])
        activeSampler.end()
        result["windowSamples"] = activeSampler.sampleCount
        if let violation = activeSampler.violation { result["windowViolation"] = violation }
        result["frontmostBefore"] = FocusWatch.frontmostName(frontmostBefore)
        result["frontmostAfter"] = FocusWatch.frontmostName(frontmostAfter)
        let scopeAfter = await scopeCounts()
        result["injectionSpans"] = scopeAfter.opened - scopeBefore.opened
        result["injectionRefusals"] = scopeAfter.refused - scopeBefore.refused
        // The gate's own private calls during the cell (SPIGate records every name it is asked about): none is the
        // expected answer, since every step goes through the product.
        result["gateSPIUsed"] = Array(SPIGate.queriedNames.subtracting(spiMark)).sorted()
        return result
    }

    // MARK: The steps

    private func drive(_ config: ProductCellConfig) async -> [String: Any] {
        var steps: [String: Any] = [:]
        sampler?.currentStep = "read"
        let read = await link.send(["op": "read", "tab": tab, "timeoutMs": 10_000])
        steps["read"] = read
        refs = [:]
        let lines = read["refs"] as? [[String: Any]] ?? []
        for (id, name) in Self.targets {
            let line = lines.first { $0["name"] as? String == name } ?? lines.first { $0["inline"] as? String == name }
            if let ref = line?["ref"] as? String { refs[id] = ref }
        }
        steps["targets"] = refs
        steps["pageBefore"] = await probe("return __spike.report()")
        steps["cadence"] = await probe("return await __spike.cadence(ms)", arguments: ["ms": 1000], timeoutMs: 10_000)

        let afterDwell = config.dwellCapSeconds > 0
        if afterDwell {
            steps["processAfterLoad"] = await processState()
            let dwell = await dwellUntilSuspended(capSeconds: config.dwellCapSeconds)
            steps["processAfterDwell"] = dwell.state
            steps["dwellSeconds"] = dwell.elapsed
            steps["dwellHitCap"] = dwell.hitCap
            if config.mode == "live" {
                // The suspended hidden page goes live (the product's `setHostingMode`), then takes the input.
                sampler?.currentStep = "host"
                steps["hosted"] = await link.send(["op": "host", "session": session, "hosting": "live"])
            }
            steps["processBeforeInput"] = await processState()
        }
        // After a dwell the first thing the page gets is the product's click: the fixture's log is still empty (nothing
        // was sent since the load), so it is not reset by a script first.
        steps["click"] = await step("click", resetFirst: !afterDwell) { await self.perform("click", "clickTarget") }
        steps["type"] = await step("type") { await self.perform("fill", "textField", text: "Hi!") }
        if config.isNSEvent {
            // A named key at the field (the caret kept at the end), then a chord: Shift+ArrowLeft selects the last letter.
            steps["press"] = await step("press") { await self.perform("press", "textField", keys: "Backspace") }
            steps["chord"] = await step("chord") { await self.perform("press", "textField", keys: "Shift+ArrowLeft") }
            // Meta chords: Meta+ArrowRight moves the caret to the end by WebKit's key bindings; Meta+k is bound to
            // nothing, so WebKit hands it back to AppKit, where the app (no main menu, no key window) must do nothing.
            steps["meta"] = await step("meta") { await self.perform("press", "textField", keys: "Meta+ArrowRight") }
            steps["metaUnbound"] = await step("metaUnbound") { await self.perform("press", "textField", keys: "Meta+k") }
        }
        steps["popup"] = await step("popup") { await self.popup() }
        steps["fileChooser"] = await step("fileChooser") { await self.fileChooser() }
        steps["hover"] = await step("hover") { await self.perform("hover", "hoverTarget") }
        _ = await probe("document.querySelectorAll('.digit').forEach(d => { d.value = '' }); return true")
        steps["otp"] = await step("otp") { await self.perform("fill", "otp0", text: "123456") }
        steps["select"] = await step("select") { await self.perform("select", "menu", value: "Bravo") }
        steps["confirm"] = await step("confirm") { await self.confirm() }
        steps["alert"] = await step("alert") { await self.alert() }
        if config.isNSEvent {
            steps["scroll"] = await step("scroll") { await self.perform("scroll", "clickTarget", direction: "down") }
        }
        return steps
    }

    /// The product's injection-scope counts (`InjectionScope.spanCounts`, through its facts).
    private func scopeCounts() async -> (opened: Int, refused: Int) {
        let reply = await link.send(["op": "facts"])
        // "activeAppOverride" is the key an older app (before ofs-4uw) reports the same counts under.
        let facts = reply["injectionScope"] as? [String: Any] ?? reply["activeAppOverride"] as? [String: Any] ?? [:]
        return (facts["spansOpened"] as? Int ?? 0, facts["spansRefused"] as? Int ?? 0)
    }

    /// Resets the page log (unless asked not to), runs one step, waits for it to settle and reads back what the page saw.
    private func step(_ name: String, resetFirst: Bool = true, _ action: () async -> [String: Any]) async -> [String: Any] {
        guard sampler?.violation == nil else { return ["note": "not run: a window was on a display, the run is aborted"] }
        sampler?.currentStep = name
        if resetFirst { _ = await probe("__spike.reset(); return true") }
        var entry = await action()
        await pause(milliseconds: 400)
        entry["page"] = await probe("return __spike.report()")
        return entry
    }

    /// One action through `WebKitEngine.perform` at the ref the product's read gave the element.
    private func perform(_ kind: String, _ id: String, text: String? = nil, value: String? = nil, keys: String? = nil,
                         direction: String? = nil) async -> [String: Any] {
        guard let ref = refs[id] else {
            let note = "no ref for \(Self.targets[id] ?? id) in the product's read"
            return ["note": note, "error": note]
        }
        var request: [String: Any] = ["op": "perform", "tab": tab, "action": kind, "ref": ref, "timeoutMs": 10_000]
        if let text { request["text"] = text }
        if let value { request["value"] = value }
        if let keys { request["keys"] = keys }
        if let direction { request["direction"] = direction }
        let reply = await link.send(request, timeout: 20)
        var entry: [String: Any] = ["ref": ref, "outcome": reply]
        if let error = reply["error"] {
            entry["error"] = error
            entry["errorKind"] = reply["errorKind"] ?? NSNull()
        }
        return entry
    }

    /// The popup button: the page's `window.open` must become a tab of the session, hosted like the session.
    private func popup() async -> [String: Any] {
        var entry = await perform("click", "popupTarget")
        await pause(milliseconds: 300)
        let listed = await link.send(["op": "tabs", "session": session])
        let popups = (listed["tabs"] as? [[String: Any]] ?? []).filter { $0["tab"] as? String != tab }
        entry["popupTabs"] = popups
        entry["sessionHosting"] = listed["hosting"] ?? NSNull()
        for popup in popups { _ = await link.send(["op": "closeTab", "tab": popup["tab"] ?? ""]) }
        return entry
    }

    /// The file input: the chooser must reach the product's delegate, which holds it for the agent and shows no panel
    /// (ofs-xqd.6); the gate then cancels it through the product's answer path, which counts it, and the page gets no file.
    private func fileChooser() async -> [String: Any] {
        let before = await link.send(["op": "fileChoosers", "tab": tab])["refused"] as? Int
        var entry = await perform("click", "fileInput")
        await pause(milliseconds: 300)
        let held = await link.send(["op": "fileChoosers", "tab": tab])["held"] as? Int
        entry["heldFileChoosers"] = held ?? NSNull()
        entry["cancel"] = await link.send(["op": "cancelFileChooser", "tab": tab])
        await pause(milliseconds: 100)
        let after = await link.send(["op": "fileChoosers", "tab": tab])["refused"] as? Int
        entry["refusedFileChoosers"] = before.flatMap { first in after.map { $0 - first } } ?? NSNull()
        return entry
    }

    /// The confirm button: the product holds the confirm for the agent (the action returns it), and the gate answers it
    /// OK through the product's dialog path.
    private func confirm() async -> [String: Any] {
        var entry = await perform("click", "confirmTarget")
        entry["heldDialogs"] = (await link.send(["op": "dialogs", "tab": tab]))["dialogs"] ?? NSNull()
        entry["answer"] = await link.send(["op": "answer", "tab": tab, "accept": true])
        return entry
    }

    /// The alert button: the product accepts an alert at once and says so in the page notices.
    private func alert() async -> [String: Any] {
        _ = await link.send(["op": "notices", "session": session]) // earlier notices out of the way
        var entry = await perform("click", "alertTarget")
        await pause(milliseconds: 200)
        entry["notices"] = await link.send(["op": "notices", "session": session])
        return entry
    }

    // MARK: Probe and process

    /// The fixture's `window.__spike` helpers, through the product's `evaluate` in the page world. The value, or
    /// `{"error": ...}`.
    private func probe(_ script: String, arguments: [String: Any] = [:], timeoutMs: Int = 4000) async -> Any {
        let reply = await link.send(["op": "evaluate", "tab": tab, "script": script, "arguments": arguments, "timeoutMs": timeoutMs])
        if let error = reply["error"] { return ["error": error] }
        return reply["value"] ?? NSNull()
    }

    /// The tab's WebContent process as the product's session diagnostics report it (no page call).
    private func processState() async -> [String: Any] {
        let reply = await link.send(["op": "process", "session": session])
        if let error = reply["error"] { return ["error": error] }
        guard let first = (reply["processes"] as? [[String: Any]])?.first else { return ["error": "no WebContent process listed"] }
        return first
    }

    /// Polls the process state every 250 ms and stops at the first "suspended" reading, or at the cap.
    private func dwellUntilSuspended(capSeconds: Int) async -> (state: [String: Any], elapsed: Double, hitCap: Bool) {
        let start = Date()
        sampler?.currentStep = "dwell"
        var state = await processState()
        while (state["state"] as? String) != "suspended", sampler?.violation == nil {
            if Date().timeIntervalSince(start) >= Double(capSeconds) {
                return (state, Date().timeIntervalSince(start), true)
            }
            await pause(milliseconds: 250)
            state = await processState()
        }
        return (state, Date().timeIntervalSince(start), false)
    }
}
