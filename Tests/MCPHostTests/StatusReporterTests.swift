import Foundation
import MCPTools
import OffstageEngine
import RelayWire
import Testing
@testable import MCPHost

/// Answers `app-status` with a fixed document, like the app does.
private struct FixedAppStatus: HostCommandAnswering {
    var asked = Locked<[String]>([])

    func answer(command: String) -> String? {
        asked.withLock { $0.append(command) }
        guard command.hasPrefix("app-status") else { return nil }
        return StatusJSON.string(from: AppStatus(
            pid: 1, version: "t", iconState: "waiting", iconReasons: [], counters: ["activations": 0], suppression: ["menus": 0],
            footprint: FootprintStatus(hostMb: 1, totalFootprintMb: 2, responsibleProcesses: []), sharedProcesses: [],
            windows: command.hasSuffix(":windows") ? [] : nil))
    }
}

/// A minimal lock box, because the answerer is `Sendable`.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<Result>(_ body: (inout Value) -> Result) -> Result { lock.lock(); defer { lock.unlock() }; return body(&value) }
}

@Suite("Status reporter")
struct StatusReporterTests {
    private let diagnostics = EngineSessionDiagnostics(
        hosting: .hidden, tabCount: 1, times: HostingTimes(hidden: 30, live: 4, unloaded: 2),
        processes: [
            EngineProcess(pid: 900, role: .webContent, state: .suspended, cpuSeconds: 2.5, footprintBytes: 52_428_800, suspendedSeconds: 7, responsiblePID: 1),
            EngineProcess(pid: 901, role: .webContent, state: .foreground, cpuSeconds: 1, footprintBytes: 10_485_760, suspendedSeconds: 1, responsiblePID: 1),
        ],
        silence: SilenceDiagnostics(isAudioMuted: true, audioMuteMethod: .pageMute, beepsSuppressed: 3))

    @Test("a session's browser reports processes, footprint, time in each state and silence")
    func sessionBrowser() async throws {
        let fixture = RegistryFixture()
        await fixture.engine.setDiagnostics(diagnostics)
        let caller = fixture.attach("claude-1")
        _ = try await fixture.registry.openTab(for: caller)
        _ = try await fixture.registry.engineSession(for: caller)
        fixture.registry.ledger.recordCall(tool: "navigate", connectionID: caller.connectionID)
        fixture.registry.ledger.recordCall(tool: "navigate", connectionID: caller.connectionID)
        fixture.registry.ledger.recordCall(tool: "read", connectionID: caller.connectionID)

        let reporter = StatusReporter(ledger: fixture.registry.ledger, registry: fixture.registry, commands: FixedAppStatus())
        let report = await reporter.report(includeWindows: false)

        let session = try #require(report.sessions.first)
        #expect(session.claudeSessionId == "claude-1" && session.state == "attached")
        #expect(session.toolCalls == ["navigate": 2, "read": 1] && session.toolCallsTotal == 3)
        let browser = try #require(session.browser)
        #expect(browser.hosting == "hidden")
        #expect(browser.timeInState == TimeInState(hidden: 30, live: 4, suspended: 8, unloaded: 2))
        #expect(browser.processes.map(\.pid) == [900, 901])
        #expect(browser.footprintMb == 60)
        #expect(browser.processes[0].responsiblePid == 1 && browser.processes[0].state == "suspended")
        #expect(browser.processes.map(\.suspendedSeconds) == [7, 1], "each process carries WebKit's own suspended total (ofs-3jg.1)")
        #expect(browser.isAudioMuted == true && browser.audioMuteMethod == "page-mute" && browser.beepsSuppressed == 3)
        #expect(report.app.iconState == "waiting")
        #expect(report.connections == 1)
    }

    @Test("hosting switches the engine made on its own (ofs-zrb) reach the session's browser as automatic switches")
    func automaticSwitches() async throws {
        let fixture = RegistryFixture()
        var withSwitch = diagnostics
        withSwitch.automaticSwitches = [HostingSwitchReport(tab: TabID("tab-1"), from: .hidden, to: .hidden, method: .unchanged,
                                                            reason: "not replaced: the page has 1 form field changed and not submitted",
                                                            willSuspend: false, elapsedMilliseconds: 6.5)]
        await fixture.engine.setDiagnostics(withSwitch)
        let caller = fixture.attach("claude-1")
        _ = try await fixture.registry.openTab(for: caller)
        _ = try await fixture.registry.engineSession(for: caller)
        let report = await StatusReporter(ledger: fixture.registry.ledger, registry: fixture.registry, commands: FixedAppStatus())
            .report(includeWindows: false)
        let browser = try #require(report.sessions.first?.browser)
        #expect(browser.automaticSwitches == [SessionStatus.AutomaticSwitch(
            tab: "tab-1", from: "hidden", to: "hidden", method: "unchanged",
            reason: "not replaced: the page has 1 form field changed and not submitted", willSuspend: false, elapsedMilliseconds: 6.5)])

        await fixture.engine.setDiagnostics(diagnostics)
        let none = await StatusReporter(ledger: fixture.registry.ledger, registry: fixture.registry, commands: FixedAppStatus())
            .report(includeWindows: false)
        #expect(none.sessions.first?.browser?.automaticSwitches == nil)
    }

    @Test("tool calls are counted by tool and by the hosting mode they started in")
    func callsByMode() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-modes")
        let ledger = fixture.registry.ledger
        #expect(await fixture.registry.hostingModeLabel(ofClaudeSession: "claude-modes") == "none", "no browser yet, and asking must not create one")
        #expect(fixture.registry.ledger.snapshot().sessions.first?.engineSessionID == nil)
        ledger.recordCall(tool: "navigate", mode: await fixture.registry.hostingModeLabel(ofClaudeSession: "claude-modes"), connectionID: caller.connectionID)

        let session = try await fixture.registry.engineSession(for: caller)
        #expect(await fixture.registry.hostingModeLabel(ofClaudeSession: "claude-modes") == "hidden")
        ledger.recordCall(tool: "navigate", mode: "hidden", connectionID: caller.connectionID)
        try await fixture.engine.setHostingMode(.live, for: session)
        let live = await fixture.registry.hostingModeLabel(ofClaudeSession: "claude-modes")
        #expect(live == "live")
        ledger.recordCall(tool: "navigate", mode: live, connectionID: caller.connectionID)
        ledger.recordCall(tool: "read", mode: live, connectionID: caller.connectionID)

        let report = await StatusReporter(ledger: ledger, registry: fixture.registry, commands: nil).report(includeWindows: false)
        let status = try #require(report.sessions.first)
        #expect(status.toolCalls == ["navigate": 3, "read": 1])
        #expect(status.toolCallsByMode == ["navigate": ["none": 1, "hidden": 1, "live": 1], "read": ["live": 1]])
        let decoded = try StatusJSON.decode(StatusReport.self, from: report.jsonString())
        #expect(decoded.sessions.first?.toolCallsByMode == status.toolCallsByMode)
    }

    @Test("the dev hosting switch routes to the Claude session's engine session and shows in the label")
    func devHostingSwitch() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-switch")
        do {
            try await fixture.registry.setHostingMode(.live, ofClaudeSession: "claude-switch")
            Issue.record("a session with no browser must not get one created by the switch")
        } catch {
            #expect(error == .unknownSession("claude-switch"))
        }
        _ = try await fixture.registry.engineSession(for: caller)
        try await fixture.registry.setHostingMode(.live, ofClaudeSession: "claude-switch")
        #expect(await fixture.registry.hostingModeLabel(ofClaudeSession: "claude-switch") == "live")
        try await fixture.registry.setHostingMode(.hidden, ofClaudeSession: "claude-switch")
        #expect(await fixture.registry.hostingModeLabel(ofClaudeSession: "claude-switch") == "hidden")
        #expect(await fixture.engine.sessionSwitches == ["live:-", "hidden:-"], "with no tab, no tab is named")
    }

    @Test("with tabs open, the dev hosting switch to live names the current tab, and back to hidden names none (ofs-3jg.3)")
    func devHostingSwitchNamesTheCurrentTab() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-tabs")
        let first = try await fixture.registry.openTab(for: caller)
        let second = try await fixture.registry.openTab(for: caller)
        let live = try await fixture.registry.setHostingMode(.live, ofClaudeSession: "claude-tabs")
        #expect(live.map(\.tab) == [second], "the current tab is the one last opened")
        #expect(await fixture.registry.hostingModeLabel(ofClaudeSession: "claude-tabs") == "live")
        let hidden = try await fixture.registry.setHostingMode(.hidden, ofClaudeSession: "claude-tabs")
        #expect(hidden.map(\.tab) == [second] && hidden.first?.method == .replaced)
        #expect(await fixture.registry.hostingModeLabel(ofClaudeSession: "claude-tabs") == "hidden")
        #expect(await fixture.engine.sessionSwitches == ["live:\(second.rawValue)", "hidden:-"])
        #expect(await fixture.engine.tabSwitches.isEmpty && first != second)
    }

    @Test("a session without an engine session has no browser section and no problem")
    func noBrowserYet() async {
        let fixture = RegistryFixture()
        fixture.attach("claude-2")
        let report = await StatusReporter(ledger: fixture.registry.ledger, registry: fixture.registry, commands: nil).report(includeWindows: false)
        #expect(report.sessions.first?.browser == nil && report.sessions.first?.browserProblem == nil)
        #expect(report.app.iconState == "unknown", "no answerer, so the app part says it is unavailable")
    }

    @Test("an engine that cannot answer is reported as a problem, not hidden")
    func engineFails() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-3")
        _ = try await fixture.registry.engineSession(for: caller)
        let report = await StatusReporter(ledger: fixture.registry.ledger, registry: fixture.registry, commands: nil).report(includeWindows: false)
        #expect(report.sessions.first?.browser == nil)
        #expect(report.sessions.first?.browserProblem?.contains("no diagnostics") == true)
    }

    @Test("a helper that is gone is flagged whether its session is attached or detached (ofs-faf.30)")
    func deadHelper() async {
        let fixture = RegistryFixture()
        fixture.attach("alive")
        fixture.detach(fixture.attach("detached"))
        var reporter = StatusReporter(ledger: fixture.registry.ledger, registry: nil, commands: nil)
        reporter.isProcessAlive = { _ in false }
        var byID = Dictionary(uniqueKeysWithValues: await reporter.report(includeWindows: false).sessions.map { ($0.claudeSessionId, $0) })
        #expect(byID["detached"]?.state == "detached", "the fixture detached the session")
        #expect(byID["alive"]?.isHelperAlive == false, "the fake pid is reported dead by the injected check")
        #expect(byID["detached"]?.isHelperAlive == false, "a detached session whose helper exited says so")
        // A detached session's helper can still run, attached to another session after /clear.
        reporter.isProcessAlive = { _ in true }
        byID = Dictionary(uniqueKeysWithValues: await reporter.report(includeWindows: false).sessions.map { ($0.claudeSessionId, $0) })
        #expect(byID["detached"]?.isHelperAlive == true)
        #expect(byID["alive"]?.isHelperAlive == true)
    }

    @Test("the real liveness check: this process is alive; an exited, reaped child and pid 0 are not")
    func realLiveness() throws {
        #expect(StatusReporter.processIsAlive(Int(getpid())))
        #expect(!StatusReporter.processIsAlive(0), "pid 0 would signal this process group")
        #expect(!StatusReporter.processIsAlive(-1))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        child.waitUntilExit()
        let pid = Int(child.processIdentifier)
        #expect(pid > 0)
        // Reaped by waitUntilExit; a new process could reuse the pid only in a vanishingly rare race.
        #expect(!StatusReporter.processIsAlive(pid), "the exited helper's pid \(pid) reads as gone at once")
    }

    @Test("the windows variant asks the app for windows")
    func windowsVariant() async {
        let fixture = RegistryFixture()
        let answerer = FixedAppStatus()
        let report = await StatusReporter(ledger: fixture.registry.ledger, registry: nil, commands: answerer).report(includeWindows: true)
        #expect(report.app.windows != nil)
        #expect(answerer.asked.withLock { $0 } == ["app-status:windows"])
    }
}
