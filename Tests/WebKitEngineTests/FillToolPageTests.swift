import AppKit
import Foundation
import MCP
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The fill tool (ofs-vhe.19) over the real engine, in hidden product tabs (windowless views from `WebViewFactory`, with
/// beep and native popup suppression) fenced to a loopback fixture server, on `fill-form.html`: several fields in one call,
/// each with its own target kind, with the page's input and change events, then Enter to submit; a select by option label,
/// by value, and by a value that is another option's label, through WebKit's `selectMenuItem` with the menu gate in place
/// and no menu begun; per-key entry into a six-box code with six trusted keydowns; a secret field kept out of the reply;
/// the stop at a failing field; and the script route's documented refusals (per key, the submit's Enter).
///
/// Selects are chosen only with the menu gate present (`NativePopupSuppression.menuRoute == .menuGate`), and only through
/// the select action: nothing clicks or keys into one. No page here writes the clipboard. Every test ends with the
/// page-policy checks: no visible window, no panel or modal window, the app never active, no beep, no timer lease left.
@MainActor
@Suite("The fill tool in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct FillToolPageTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// An obviously fake secret.
    private static let secret = "fx-Fake-Pass-42"

    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer
        let tool: FillTool
        let caller = CallerIdentity(claudeSessionID: "fill-tool-page-tests", projectDirectory: nil, connectionID: 1)

        func fill(_ fields: [MCP.Value], submit: Bool? = nil) async throws -> ToolReply {
            var arguments: [String: MCP.Value] = ["fields": .array(fields)]
            if let submit { arguments["submit"] = .bool(submit) }
            return try await tool.run(ToolCall(tool: .fill, arguments: arguments, caller: caller))
        }

        func snapshot() async throws -> PageSnapshot {
            try #require(try await engine.read(tab, as: .snapshot, timeout: .seconds(20)).snapshot)
        }

        func ref(_ snapshot: PageSnapshot, _ role: String, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            try #require(snapshot.lines.first { $0.role == role && $0.name == name }?.ref, "no \(role) \"\(name)\" with a ref",
                         sourceLocation: sourceLocation)
        }

        /// A page-world value as JSON, or nil when the page does not answer in time.
        func pageJSON(_ expression: String) async -> String? {
            let view = self.view
            return try? await awaitCallback("page value", timeout: .seconds(3)) { (done: @escaping @Sendable (String?) -> Void) in
                view.callAsyncJavaScript("return JSON.stringify(\(expression))", arguments: [:], in: nil, in: .page) { result in
                    done((try? result.get()) as? String)
                }
            }
        }

        func value(_ expression: String) async throws -> Any {
            let json = try #require(await pageJSON(expression), "the page did not answer")
            return try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
        }

        /// The fixture's state (`common.js` and the page's `liveState`): the event counters, the submits and the values.
        func state() async throws -> [String: Any] {
            try #require(try await value("__fixture.report().state") as? [String: Any])
        }

        func reset() async { _ = await pageJSON("(__fixture.reset(), true)") }
    }

    private func rig(router: InputRouter? = nil) async throws -> Rig {
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        if let router { engine.inputRouter = router }
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url("fill-form.html")), timeout: .seconds(30))
        let tool = FillTool(engine: engine, tabs: FillTestTab(target: TabTarget(session: session, tab: tab)))
        return Rig(engine: engine, session: session, tab: tab, view: view, server: server, tool: tool)
    }

    private func finish(_ rig: Rig) async {
        try? await rig.engine.closeTab(rig.tab)
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
        #expect(TimerThrottlingLeases.activeCount(for: rig.view.configuration.preferences) == 0, "a settle's timer lease outlived it")
    }

    private static func field(_ target: [String: MCP.Value], _ value: String, perKey: Bool? = nil, secret: Bool? = nil) -> MCP.Value {
        var object = target
        object["value"] = .string(value)
        if let perKey { object["perKey"] = .bool(perKey) }
        if let secret { object["secret"] = .bool(secret) }
        return .object(object)
    }

    // MARK: Several fields

    @Test("five fields in one call, by role and name, by text and by ref, two of them selects (by label and by value): input and change events fire, Enter submits by the SPI route",
          .runLimit(.minutes(2)))
    func severalFields() async throws {
        let rig = try await rig()
        // WebViewFactory installs the gate with the first product view.
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before a select is chosen")
        let snapshot = try await rig.snapshot()
        let message = try rig.ref(snapshot, "textbox", "Message")
        let size = try rig.ref(snapshot, "combobox", "Size")
        let menus = NativePopupSuppression.suppressedMenuCount
        let catches = NativePopupSuppression.safetyNetCancellationCount
        await rig.reset()
        let reply = try await rig.fill([
            Self.field(["role": "textbox", "name": "Full name"], "Fx Person"),
            Self.field(["text": "Fx email address"], "fx-person"),
            Self.field(["ref": .string(message)], "Fx note,\nsecond line"),
            Self.field(["role": "combobox", "name": "Country"], "France"),
            Self.field(["ref": .string(size)], "l"),
        ], submit: true)
        #expect(!reply.isError, "\(reply)")
        #expect(reply.outcome == "Filled 5 fields. Pressed Enter in field 2 to submit.", "\(reply.outcome)")
        #expect(reply.inputRoute == .spi && reply.failedInputRoutes.isEmpty, "every field and the Enter went by the SPI route: \(reply.details)")
        #expect(reply.details.contains("field 4 option: chosen by its label, the text given"), "\(reply.details)")
        #expect(reply.details.contains("field 5 option: chosen by its value, the text given"), "\(reply.details)")
        #expect(reply.details.contains { $0.hasPrefix("submit: pressed Enter in field 2 (ref ") }, "\(reply.details)")
        #expect(reply.details.last?.hasPrefix("settled in ") == true, "\(reply.details)")
        #expect(reply.details.contains { $0.hasPrefix("field 1 target: role textbox named \"Full name\" resolved to ref ") })
        #expect(reply.details.contains { $0.hasPrefix("field 2 target: text \"Fx email address\" resolved to ref ") })
        #expect(reply.page?.body?.contains("field 2: textbox \"Fx email address\" [ref=") == true, "\(String(describing: reply.page))")

        let state = try await rig.state()
        #expect(state["fullName"] as? String == "Fx Person" && state["email"] as? String == "fx-person")
        #expect(state["message"] as? String == "Fx note,\nsecond line")
        #expect(state["country"] as? String == "fr" && state["size"] as? String == "l", "\(state)")
        // Text fields: trusted input events, and one trusted change when the focus leaves the field after the edit (the next
        // field's fill), the last one's with the Enter that submits. Selects: WebKit's selectMenuItem fires nothing, so the
        // engine dispatches input and change from script, untrusted (harness/fixtures/notes/select-change.md).
        for (id, trusted) in [("fullName", true), ("email", true), ("message", true), ("country", false), ("size", false)] {
            #expect(state["input_\(id)"] as? Int == 1 && state["input_\(id)_trusted"] as? Bool == trusted, "\(id): \(state)")
            #expect(state["change_\(id)"] as? Int == 1 && state["change_\(id)_trusted"] as? Bool == trusted, "\(id): \(state)")
        }
        #expect(reply.details.filter { $0.hasSuffix("events: input and change dispatched by script (untrusted), as WebKit's option choice fires none") }.count == 2,
                "\(reply.details)")
        #expect(state["submit_profile"] as? Int == 1, "\(state)")
        #expect(state["submit_profile_trusted"] as? Bool == true && state["submit_profile_submitter"] as? String == "save", "\(state)")
        #expect(NativePopupSuppression.suppressedMenuCount == menus, "no menu began to open")
        #expect(NativePopupSuppression.safetyNetCancellationCount == catches)
        await finish(rig)
    }

    @Test("a select by label, by value, and by a value that is another option's label (the value wins, and the reply says so); an option it lacks is refused, with nothing chosen",
          .runLimit(.minutes(2)))
    func selects() async throws {
        let rig = try await rig()
        // WebViewFactory installs the gate with the first product view.
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before a select is chosen")
        let snapshot = try await rig.snapshot()
        let country = try rig.ref(snapshot, "combobox", "Country")
        let menus = NativePopupSuppression.suppressedMenuCount
        await rig.reset()

        let byLabel = try await rig.fill([Self.field(["ref": .string(country)], "Japan")])
        #expect(!byLabel.isError && byLabel.outcome == "Chose an option in the select at ref \(country).", "\(byLabel)")
        #expect(byLabel.inputRoute == .spi && byLabel.details.first == "option: chosen by its label, the text given", "\(byLabel.details)")
        #expect(try await rig.state()["country"] as? String == "jp")

        let byValue = try await rig.fill([Self.field(["role": "combobox", "name": "Country"], "ca")])
        #expect(!byValue.isError && byValue.details.contains("option: chosen by its value, the text given"), "\(byValue)")
        #expect(try await rig.state()["country"] as? String == "ca")

        let both = try await rig.fill([Self.field(["role": "combobox", "name": "Shelf"], "Top")])
        #expect(both.details.contains("option: chosen by its value, the text given; another option has that text as its label, and values are matched first"),
                "\(both.details)")
        let state = try await rig.state()
        #expect(state["shelf"] as? String == "Top", "the option whose value is Top (labelled Bottom): \(state)")
        #expect(state["change_country"] as? Int == 2 && state["change_country_trusted"] as? Bool == false, "dispatched by script: \(state)")

        let missing = try await rig.fill([Self.field(["ref": .string(country)], "Atlantis")])
        #expect(missing.isError && missing.outcome.hasPrefix("action failed: the select has no option with that value or label"), "\(missing.outcome)")
        #expect(try await rig.state()["country"] as? String == "ca", "nothing was chosen")
        #expect(NativePopupSuppression.suppressedMenuCount == menus, "no menu began to open")
        await finish(rig)
    }

    // MARK: Per key

    @Test("per key into a six-box code: six trusted keydowns, one per box, by the SPI route; the reply names the group", .runLimit(.minutes(2)))
    func perKeyCode() async throws {
        let rig = try await rig()
        await rig.reset()
        let reply = try await rig.fill([Self.field(["role": "textbox", "name": "Code digit 1"], "482915", perKey: true)])
        #expect(!reply.isError && reply.inputRoute == .spi, "\(reply)")
        #expect(reply.details.contains("entry: per-key (a one-time-code group of 6 boxes, typed per key from the first box)"), "\(reply.details)")
        #expect(reply.details.contains("verified: yes, the field's value read back is what the fill should have produced"))
        let keydowns = try #require(try await rig.value("__ff.keydowns()") as? [[String: Any]])
        #expect(keydowns.count == 6 && keydowns.allSatisfy { $0["trusted"] as? Bool == true }, "\(keydowns)")
        #expect(keydowns.compactMap { $0["id"] as? String } == ["code0", "code1", "code2", "code3", "code4", "code5"], "\(keydowns)")
        #expect(try await rig.state()["code"] as? String == "482915")
        await finish(rig)
    }

    // MARK: Secrets and failures

    @Test("a secret field: typed, Enter pressed in it, the page holds it, and the reply never shows it", .runLimit(.minutes(2)))
    func secretField() async throws {
        let rig = try await rig()
        await rig.reset()
        let reply = try await rig.fill([
            Self.field(["role": "textbox", "name": "Full name"], "Fx Person"),
            Self.field(["role": "textbox", "name": "Profile password"], Self.secret, secret: true),
        ], submit: true)
        #expect(!reply.isError, "\(reply)")
        #expect(reply.outcome == "Filled 2 fields. Pressed Enter in field 2 to submit.")
        #expect(!String(describing: reply).contains(Self.secret), "the secret is in the reply")
        let check = try #require(try await rig.value("__ff.secretCheck('password')") as? [String: Any])
        #expect(check["length"] as? Int == Self.secret.count)
        #expect(try await rig.state()["submit_profile"] as? Int == 1)

        // The read-only password field: the category only, after the actionability wait.
        let locked = try await rig.fill([Self.field(["role": "textbox", "name": "Locked password"], Self.secret, secret: true)])
        #expect(locked.isError && locked.outcome == "fill failed: target not actionable", "\(locked.outcome)")
        #expect(!String(describing: locked).contains(Self.secret))
        #expect(try await rig.state()["lockedSecretLength"] as? Int == 0)
        await finish(rig)
    }

    @Test("a fill at a button stops the call there: the fields before it went in, the ones after were not attempted, nothing was submitted",
          .runLimit(.minutes(2)))
    func stopsAtButton() async throws {
        let rig = try await rig()
        await rig.reset()
        let reply = try await rig.fill([
            Self.field(["role": "textbox", "name": "Full name"], "Fx Person"),
            Self.field(["role": "button", "name": "Save profile"], "x"),
            Self.field(["text": "Fx email address"], "fx-person"),
        ], submit: true)
        #expect(reply.isError)
        #expect(reply.outcome == "Filled 1 of 3 fields: field 2 failed, so field 3 was not attempted. Nothing was submitted.", "\(reply.outcome)")
        #expect(reply.details.contains { $0.hasPrefix("field 2: failed: invalid request: fill needs a text field, a text area or an editing host") },
                "\(reply.details)")
        #expect(reply.details.contains("field 3: not attempted"))
        let state = try await rig.state()
        #expect(state["fullName"] as? String == "Fx Person" && state["email"] as? String == "", "\(state)")
        #expect(state["submit_profile"] == nil, "\(state)")
        await finish(rig)
    }

    // MARK: The script route

    @Test("script route: text fields go in by WebKit's editing command, a select by script events; per key and the submit's Enter are refused with the route's reasons",
          .runLimit(.minutes(2)))
    func scriptRoute() async throws {
        let rig = try await rig(router: .scriptOnly)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before a select is chosen")
        let menus = NativePopupSuppression.suppressedMenuCount
        await rig.reset()
        let reply = try await rig.fill([
            Self.field(["role": "textbox", "name": "Full name"], "Fx Person"),
            Self.field(["text": "Fx email address"], "fx-person"),
            Self.field(["role": "combobox", "name": "Country"], "France"),
        ], submit: true)
        #expect(reply.isError, "the submit was refused")
        #expect(reply.outcome == "Filled 3 fields. Did not submit: pressing Enter in field 2 failed (see the submit line); click the form's submit button instead.",
                "\(reply.outcome)")
        // The text fields went by WebKit's editing command, the select by script events: the least trusted is named.
        #expect(reply.inputRoute == .js, "\(reply)")
        #expect(reply.details.contains("field 1 input: js-edit (WebKit's editing command from script; the page sees trusted input events but no key or pointer events)"))
        #expect(reply.details.contains("field 3 input: js (script events; the page sees them as untrusted input)"))
        #expect(!reply.details.contains { $0.hasPrefix("field 3 events:") }, "the input line already says the select's events were untrusted")
        #expect(reply.details.contains { $0.hasPrefix("submit: failed: ") && $0.contains("press is not available on the script route") }, "\(reply.details)")
        var state = try await rig.state()
        #expect(state["fullName"] as? String == "Fx Person" && state["email"] as? String == "fx-person" && state["country"] as? String == "fr", "\(state)")
        // Measured: the editing command's input events are trusted, and so is the change when the focus leaves the field;
        // the select's input and change are script events.
        for (id, trusted) in [("fullName", true), ("email", true), ("country", false)] {
            #expect(state["input_\(id)"] as? Int == 1 && state["input_\(id)_trusted"] as? Bool == trusted, "\(id): \(state)")
            #expect(state["change_\(id)"] as? Int == 1 && state["change_\(id)_trusted"] as? Bool == trusted, "\(id): \(state)")
        }
        #expect(state["submit_profile"] == nil)
        #expect(NativePopupSuppression.suppressedMenuCount == menus, "no menu began to open")

        let code = try await rig.fill([Self.field(["role": "textbox", "name": "Code digit 1"], "482915", perKey: true)])
        #expect(code.isError && code.outcome.contains("cannot type per key"), "\(code.outcome)")
        state = try await rig.state()
        #expect(state["code"] as? String == "", "nothing went into the boxes")
        await finish(rig)
    }
}

private struct FillTestTab: TabResolving {
    let target: TabTarget
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget { target }
}
