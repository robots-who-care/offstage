import AppKit
import Foundation
import MCPTools
import OffstageEngine
import SPIGuard
@_spi(Check) import WebKitEngine

/// The product half of `harness/gate.zsh --target app` (ofs-vhe.21): the gate's cells drive this app's own engine
/// through it, never a copy of it.
///
/// `DevGateHook` makes one for each gate run, after its dev-signature and dylib checks, and hands `link` to the gate's
/// dylib (`DevGateLoader`). The gate sends one JSON request at a time on the main thread and gets one JSON reply. What it
/// reaches is the product's public engine surface, the one the tools use: sessions and tabs made by `WebKitEngine`
/// (`WebViewFactory` views, hidden or live hosting through `TabHost`), `read` (snapshot refs), `perform` (the
/// actionability checks, the input router and the production `SPIInputDriver` or `NSEventInputDriver`), `evaluate` in the
/// page world (the gate's page probe), the dialog answer, page notices, the session diagnostics (the WebContent process
/// state), the hosting mode and `unload`.
/// Three `@_spi(Check)` reads are for the gate's checks only: the router pin, a tab's window (hidden means none) and the
/// file choosers a tab refused.
///
/// The engine is the run's own (`WebKitEngine(redactingWith:)` as the app makes its own), so its pin to the SPI route
/// (`pinInputRoute(.spi)`: the gate asks whether trusted input works, with no script fallback) and, for the red proof,
/// the symbols it treats as missing (`treatAsMissing`) change nothing else in the app: not the tools' engine, not the
/// process-wide SPI registry. The `production-nsevent` cells (ofs-5uz.3) open with `route: "nsevent"`: their session is
/// pinned to the NSEvent route with the interaction SPI treated as missing (`pinInputRoute(_:treatingAsMissing:for:)`,
/// the same pin the dev host command sets), so every input is the production `NSEventInputDriver`, inside the product's
/// injection scope. Its sessions are ephemeral; the gate releases their pages after each cell (never a hard unload: the
/// gate ends no process the app could be using), and the engine goes when the run ends.
@MainActor
final class DevGateProduct {
    /// A request the bridge cannot run.
    struct BadRequest: Error, CustomStringConvertible {
        let description: String
    }

    let engine: WebKitEngine
    let spiDisable: [String]

    init(spiDisable: [String]) {
        self.spiDisable = spiDisable
        engine = WebKitEngine(redactingWith: { RedactionSet.shared.redact($0) })
        engine.pinInputRoute(.spi)
        engine.treatAsMissing(SPIDisableList(entries: spiDisable))
    }

    /// The interaction SPI a `production-nsevent` cell's session treats as missing, so nothing can reach the SPI route.
    static let nseventCellMissing = ["_performInteraction:"]

    /// The block the gate calls: one JSON request, one JSON reply, both on the main thread.
    var link: DevGateLoader.ProductLink {
        { [weak self] request, reply in
            let box = ReplyBox(reply)
            let text = String(request)
            MainActor.assumeIsolated {
                guard let self else { return box.send(Self.encode(["error": "the gate run's product link was released"])) }
                Task { @MainActor in box.send(await self.answer(text)) }
            }
        }
    }

    /// The reply JSON for one request JSON.
    func answer(_ requestJSON: String) async -> String {
        guard let data = requestJSON.data(using: .utf8),
              let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let op = request["op"] as? String else {
            return Self.encode(["error": "the request is not a JSON object with an op"])
        }
        do {
            return Self.encode(try await handle(op, request))
        } catch let error as EngineError {
            return Self.encode(["error": error.description, "errorKind": Self.kind(of: error)])
        } catch {
            return Self.encode(["error": "\(error)", "errorKind": "badRequest"])
        }
    }

    // MARK: Operations

    private func handle(_ op: String, _ request: [String: Any]) async throws -> [String: Any] {
        switch op {
        case "facts": return facts()
        case "open": return try await open(request)
        case "read": return try await read(tab(request), timeout: timeout(request))
        case "perform": return try await perform(request)
        case "evaluate": return try await evaluate(request)
        case "dialogs": return ["dialogs": try await engine.openDialogs(in: tab(request)).map(Self.json)]
        case "answer":
            let answer: DialogAnswer = (request["accept"] as? Bool ?? true) ? .accept(promptText: nil) : .dismiss
            return ["answered": Self.json(try await engine.answerDialog(answer, in: tab(request)))]
        case "notices": return Self.json(try await engine.takePageNotices(in: session(request)))
        case "tabs": return try await tabs(session(request))
        case "host":
            // A live dwell cell's move from hidden to live hosting, by the product's own path.
            guard let name = request["hosting"] as? String, let hosting = HostingMode(rawValue: name) else {
                throw BadRequest(description: "host needs hosting hidden or live")
            }
            try await engine.setHostingMode(hosting, for: session(request))
            return try await tabs(session(request))
        case "closeTab":
            try await engine.closeTab(tab(request))
            return ["closed": true]
        case "fileChoosers":
            let tab = try tab(request)
            return ["refused": try engine.refusedFileChoosers(in: tab), "held": try await engine.openFileChoosers(in: tab).count]
        case "cancelFileChooser":
            // An answer with no files cancels the held chooser, as the upload tool's cancel does (ofs-xqd.6).
            _ = try await engine.answerFileChooser(FileChooserAnswer(files: []), in: tab(request))
            return ["canceled": true]
        case "process": return try await process(session(request))
        case "close":
            // Pages only: the gate ends no process, so a run cannot disturb the tools' engine. (A hard unload would also
            // leave the network process every engine shares running while any engine has a page loaded.)
            try await engine.unload(session(request), depth: .releasePages)
            return ["closed": true]
        default: throw BadRequest(description: "unknown op \(op)")
        }
    }

    /// What the cells run on, for the results file.
    private func facts() -> [String: Any] {
        let record = SPIAvailability.evaluate(disableList: SPIDisableList(entries: SPIRegistry.availability.disableList.entries + spiDisable))
        let interaction: [SPIFeature] = [.interactionClick, .interactionKeyPress, .interactionByNode]
        let spans = InjectionScope.spanCounts
        return [
            "driver": "production",
            "engine": "WebKitEngine (the gate run's own instance, made by DevGateHook)",
            "inputRouter": "only(spi): WebKitEngine.pinInputRoute(.spi); SPIInputDriver, no script fallback",
            "nseventCellRouter": "only(nsevent) for the cell's session, \(Self.nseventCellMissing.joined(separator: ", ")) treated "
                + "as missing: WebKitEngine.pinInputRoute(.nsevent, treatingAsMissing:for:); NSEventInputDriver, no script fallback",
            "spiDisable": spiDisable,
            "launchSPIDisable": SPIRegistry.availability.disableList.entries,
            "interactionFeatures": Dictionary(uniqueKeysWithValues: interaction.map {
                ($0.rawValue, record.status(of: $0).isUsable && SPIRegistry.isUsable($0))
            }),
            "menuGate": SPIRegistry.isUsable(.popupMenuGate),
            "menuRoute": NativePopupSuppression.menuRoute?.rawValue ?? NSNull(),
            // The NSEvent route's unbound Meta chords go back to AppKit, where only a main menu or a key window could act on
            // them: the app has neither (ofs-5uz.3).
            // NSApp is nil in a test process that made no application.
            "mainMenuItems": NSApp?.mainMenu?.items.count ?? 0,
            // The injection scope's facts, under the type's name; no active-app override is installed (ofs-5uz.27).
            "injectionScope": [
                "scope": "InjectionScope.injecting around every send of the product's NSEvent route (NSEventSender)",
                "spansOpened": spans.opened,
                "spansRefused": spans.refused,
                "revealedSessions": InjectionScope.revealedCount,
            ] as [String: Any],
        ]
    }

    private func open(_ request: [String: Any]) async throws -> [String: Any] {
        guard let hostingName = request["hosting"] as? String, let hosting = HostingMode(rawValue: hostingName) else {
            throw BadRequest(description: "open needs hosting hidden or live")
        }
        guard let address = request["url"] as? String, let url = URL(string: address), url.host == "127.0.0.1" else {
            throw BadRequest(description: "open needs a loopback url (http://127.0.0.1:<port>/...)")
        }
        let route = request["route"] as? String ?? "spi"
        guard route == "spi" || route == "nsevent" else { throw BadRequest(description: "open takes route spi or nsevent") }
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        if hosting != .hidden { try await engine.setHostingMode(hosting, for: session) }
        var pin: InputRoutePin?
        if route == "nsevent" {
            pin = try await engine.pinInputRoute(.nsevent, treatingAsMissing: Self.nseventCellMissing, for: session)
        }
        let tab = try await engine.openTab(in: session)
        let navigation = try await engine.navigate(tab, to: .url(url), timeout: timeout(request))
        return [
            "session": session.rawValue, "tab": tab.rawValue,
            "hosting": try await engine.hostingMode(of: session).rawValue,
            "inputRoute": pin.map { ["route": $0.route?.rawValue ?? "auto", "missing": $0.missing] as [String: Any] }
                ?? ["route": "spi", "missing": spiDisable] as [String: Any],
            "statusCode": navigation.statusCode ?? NSNull(),
            "window": try window(of: tab),
        ]
    }

    private func read(_ tab: TabID, timeout: Duration) async throws -> [String: Any] {
        let content = try await engine.read(tab, as: .snapshot, timeout: timeout)
        guard let snapshot = content.snapshot else { throw BadRequest(description: "the read returned no snapshot") }
        let lines: [[String: Any]] = snapshot.lines.compactMap { line in
            guard let ref = line.ref else { return nil }
            return ["ref": ref, "role": line.role, "name": line.name, "inline": line.inline, "frame": line.frame ?? NSNull(),
                    "inView": snapshot.isInView(line)]
        }
        return ["refs": lines, "lines": snapshot.lines.count, "degraded": snapshot.degraded, "body": String(content.body.prefix(8000))]
    }

    private func perform(_ request: [String: Any]) async throws -> [String: Any] {
        guard let kind = request["action"] as? String, let ref = request["ref"] as? String else {
            throw BadRequest(description: "perform needs action and ref")
        }
        let target = ElementTarget.ref(ref)
        let action: PageAction
        switch kind {
        case "click": action = .click(target)
        case "hover": action = .hover(target)
        case "fill":
            let entry = (request["entry"] as? String).flatMap(TextEntryMode.init(rawValue:)) ?? .automatic
            action = .fill(target, text: request["text"] as? String ?? "", replacing: true, entry: entry)
        case "select": action = .select(target, value: request["value"] as? String ?? "")
        case "press": action = .press(keys: request["keys"] as? String ?? "", target: target)
        case "scroll":
            let name = request["direction"] as? String ?? "down"
            guard let direction = ScrollDirection(rawValue: name) else { throw BadRequest(description: "unknown scroll direction \(name)") }
            action = .scroll(target, direction: direction)
        default: throw BadRequest(description: "unknown action \(kind)")
        }
        let started = ContinuousClock.now
        let outcome = try await engine.perform(action, in: tab(request), timeout: timeout(request))
        var reply = Self.json(outcome)
        reply["elapsedMs"] = Self.milliseconds(ContinuousClock.now - started)
        return reply
    }

    private func evaluate(_ request: [String: Any]) async throws -> [String: Any] {
        guard let script = request["script"] as? String else { throw BadRequest(description: "evaluate needs script") }
        let arguments = (request["arguments"] as? [String: Any] ?? [:]).mapValues(Self.scriptValue)
        let value = try await engine.evaluate(script, arguments: arguments, world: .page, in: tab(request), timeout: timeout(request))
        return ["value": Self.json(value)]
    }

    private func tabs(_ session: SessionID) async throws -> [String: Any] {
        var listed: [[String: Any]] = []
        for summary in try await engine.tabs(in: session) {
            listed.append(["tab": summary.tab.rawValue, "url": summary.url?.absoluteString ?? NSNull(), "window": try window(of: summary.tab)])
        }
        return ["tabs": listed, "hosting": try await engine.hostingMode(of: session).rawValue]
    }

    private func process(_ session: SessionID) async throws -> [String: Any] {
        let diagnostics = try await engine.diagnostics(of: session)
        return [
            "hosting": diagnostics.hosting.rawValue,
            "processes": diagnostics.processes.map { process in
                ["pid": process.pid, "state": process.state.rawValue, "suspendedSeconds": process.suspendedSeconds ?? NSNull(),
                 "footprintMB": Double(process.footprintBytes) / 1_048_576] as [String: Any]
            },
        ]
    }

    /// Where the tab's web view lives: no window (hidden), or the live window's facts, with whether it is the product's
    /// live host window (`NativePopupSuppression.HostWindow`, made by `TabHost`).
    private func window(of tab: TabID) throws -> [String: Any] {
        guard let window = try engine.webView(of: tab).window else { return ["windowless": true] }
        return [
            "windowless": false, "class": NSStringFromClass(type(of: window)),
            "productHostWindow": window is NativePopupSuppression.HostWindow, "frame": NSStringFromRect(window.frame),
            "alpha": window.alphaValue, "isVisible": window.isVisible, "ignoresMouseEvents": window.ignoresMouseEvents,
            "isKey": window.isKeyWindow, "number": window.windowNumber,
        ]
    }

    // MARK: Request fields

    private func tab(_ request: [String: Any]) throws -> TabID {
        guard let raw = request["tab"] as? String else { throw BadRequest(description: "the request needs a tab") }
        return TabID(raw)
    }

    private func session(_ request: [String: Any]) throws -> SessionID {
        guard let raw = request["session"] as? String else { throw BadRequest(description: "the request needs a session") }
        return SessionID(raw)
    }

    private func timeout(_ request: [String: Any]) -> Duration {
        .milliseconds(max(100, min(120_000, request["timeoutMs"] as? Int ?? 15_000)))
    }

    // MARK: JSON

    static func encode(_ object: [String: Any]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"the reply could not be encoded"}"#
    }

    static func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return (Double(seconds) * 1000 + Double(attoseconds) / 1e15).rounded()
    }

    /// The error's case, without its text: `capabilityUnavailable(noInputRoute)`, `targetRefused(covered)`.
    static func kind(of error: EngineError) -> String {
        switch error {
        case .capabilityUnavailable(_, let gap): "capabilityUnavailable(\(gap))"
        case .targetRefused(_, let reason): "targetRefused(\(reason.check))"
        case .notActionable(let failure): "notActionable(\(failure.finding.check))"
        default: Mirror(reflecting: error).children.first?.label ?? "\(error)"
        }
    }

    static func json(_ outcome: ActionOutcome) -> [String: Any] {
        [
            "route": outcome.route?.rawValue ?? NSNull(),
            "failedRoutes": outcome.failedRoutes.map { ["route": $0.route.rawValue, "reason": $0.reasonText] },
            "summary": outcome.summary ?? NSNull(),
            "openedDialog": outcome.openedDialog.map(json) ?? NSNull(),
            "textEntry": outcome.textEntry.map(json) ?? NSNull(),
            "actionability": outcome.actionability.map { report in
                ["checks": report.checks.map(\.rawValue), "elapsedMs": milliseconds(report.elapsed),
                 "waitedMs": report.waited.map(milliseconds) ?? NSNull(), "attempts": report.attempts] as [String: Any]
            } ?? NSNull(),
        ]
    }

    static func json(_ report: TextEntryReport) -> [String: Any] {
        let target: String = switch report.target {
        case .field: "field"
        case .oneTimeCodeField: "one-time-code field"
        case .oneTimeCodeGroup(let boxes): "one-time-code group of \(boxes) boxes"
        }
        return [
            "entry": report.entry.rawValue, "target": target, "attempts": report.attempts, "verified": report.verified,
            "noRetry": report.noRetry?.rawValue ?? NSNull(), "unreadable": report.unreadable?.rawValue ?? NSNull(),
            "mismatch": report.mismatch.map { ["shownLength": $0.shownLength, "expectedLength": $0.expectedLength, "cause": $0.causeText] as [String: Any] } ?? NSNull(),
            "stopped": report.stopped.map { ["typed": $0.typed, "characters": $0.characters] } ?? NSNull(), "short": report.isShort,
        ]
    }

    static func json(_ dialog: PageDialog) -> [String: Any] {
        ["id": dialog.id, "kind": dialog.kind.rawValue, "isMainFrame": dialog.isMainFrame]
    }

    static func json(_ notices: PageNotices) -> [String: Any] {
        let events: [[String: Any]] = notices.events.map { notice in
            switch notice {
            case .dialogClosed(let dialog, let resolution):
                ["kind": "dialogClosed", "dialog": json(dialog), "resolution": text(of: resolution)]
            case .permissionRefused(let refusal): ["kind": "permissionRefused", "permission": refusal.kind.rawValue]
            case .leftDespiteWarning: ["kind": "leftDespiteWarning"]
            case .surfaceRefused(let refusal): ["kind": "surfaceRefused", "surface": String(describing: refusal.surface), "count": refusal.count]
            case .fileChooserDismissed(let chooser, let reason): ["kind": "fileChooserDismissed", "id": chooser.id, "reason": reason.rawValue]
            case .download(let report): ["kind": "download", "id": report.id]
            case .pageReloaded: ["kind": "pageReloaded"]
            case .wentLive(let live): ["kind": "wentLive", "trigger": live.trigger.rawValue]
            case .passkey(let step):
                ["kind": "passkey", "action": step.action.rawValue, "site": step.relyingPartyID,
                 "phase": { if case .ended(let result) = step.phase { result.rawValue } else { "waiting" } }()]
            case .localNavigationRefused(let refusal):
                ["kind": "localNavigationRefused", "ways": refusal.kinds.map(\.rawValue), "count": refusal.count,
                 "whileRevealed": refusal.whileRevealed, "waitsOnPerson": refusal.waitsOnPerson]
            case .localNavigationAnswered(let answer):
                ["kind": "localNavigationAnswered", "outcome": String(describing: answer.outcome), "inSessionWindow": answer.inSessionWindow]
            case .writeRefused(let refusal):
                ["kind": "writeRefused", "route": refusal.route.rawValue, "method": refusal.method ?? NSNull(),
                 "layer": refusal.layer.rawValue, "wentOut": refusal.wentOut, "count": refusal.count]
            }
        }
        return ["openDialogs": notices.openDialogs.map(json), "openFileChoosers": notices.openFileChoosers.map { $0.id }, "events": events, "droppedEvents": notices.droppedEvents]
    }

    static func text(of resolution: DialogResolution) -> String {
        switch resolution {
        case .acceptedAlert: "acceptedAlert"
        case .answered(let answer): answer.isAccept ? "answered(accept)" : "answered(dismiss)"
        case .answeredInAdvance(let answer): answer.isAccept ? "answeredInAdvance(accept)" : "answeredInAdvance(dismiss)"
        case .dismissed(let reason): "dismissed(\(reason.rawValue))"
        }
    }

    static func json(_ value: ScriptValue) -> Any {
        switch value {
        case .null: NSNull()
        case .bool(let flag): flag
        case .number(let number): number
        case .string(let text): text
        case .array(let values): values.map(json)
        case .object(let fields): fields.mapValues(json)
        }
    }

    static func scriptValue(_ value: Any) -> ScriptValue {
        switch value {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): .bool(number.boolValue)
        case let number as NSNumber: .number(number.doubleValue)
        case let text as String: .string(text)
        case let values as [Any]: .array(values.map(scriptValue))
        case let fields as [String: Any]: .object(fields.mapValues(scriptValue))
        default: .null
        }
    }
}

/// The gate's reply block, carried into the task that answers it. It is called once, on the main thread.
private final class ReplyBox: @unchecked Sendable {
    private let reply: @convention(block) (NSString) -> Void

    init(_ reply: @escaping @convention(block) (NSString) -> Void) {
        self.reply = reply
    }

    func send(_ json: String) {
        reply(json as NSString)
    }
}
