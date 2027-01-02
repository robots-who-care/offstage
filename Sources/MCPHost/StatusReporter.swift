import Darwin
import Foundation
import MCPTools
import OffstageEngine
import RelayWire

/// Builds the `StatusReport` behind `offstage-mcp status --json`.
///
/// The sessions come from the ledger and, for the browser each one owns, from the engine through
/// the registry. The facts only the app knows come from the host's command answerer
/// (`app-status`), so this type imports no AppKit or WebKit.
struct StatusReporter: Sendable {
    /// What the answerer is asked for; `app-status:windows` adds the window listing.
    static let appStatusCommand = "app-status"
    static let appStatusWithWindowsCommand = "app-status:windows"

    let ledger: AttachmentLedger
    let registry: SessionRegistry?
    let commands: (any HostCommandAnswering)?
    var isProcessAlive: @Sendable (Int) -> Bool = StatusReporter.processIsAlive
    /// Applied to each tab's address and title, which came from the web: the report leaves the app (the helper prints it, and
    /// an agent can run `offstage-mcp status`), so a resolved secret a page put in its title or address is replaced here as
    /// in every tool reply (ofs-57v.6).
    var redaction: RedactionSet = .shared

    func report(includeWindows: Bool) async -> StatusReport {
        let snapshot = ledger.snapshot()
        var sessions: [SessionStatus] = []
        for record in snapshot.sessions { sessions.append(await status(of: record)) }
        return StatusReport(
            app: appStatus(includeWindows: includeWindows), connections: snapshot.liveConnections,
            refusals: snapshot.refusals, sessions: sessions, profileMap: ledger.profiles.mapStatus(),
            idleUnload: registry?.idleUnloadStatus())
    }

    // MARK: Sessions

    private func status(of record: AttachmentLedger.SessionRecord) async -> SessionStatus {
        let (browser, problem) = await browser(of: record)
        return SessionStatus(
            claudeSessionId: record.claudeSessionID, projectDirectory: record.projectDirectory,
            state: record.state.rawValue, helperPid: record.lastHelperPID,
            // Whatever the session's state: a detached session's helper may have exited or moved on to another session
            // after /clear (ofs-faf.30). Asked at each report, so an exited helper shows as gone at once.
            isHelperAlive: isProcessAlive(record.lastHelperPID),
            profile: record.profile, toolCalls: record.calls, toolCallsByMode: record.callsByMode,
            toolCallsInSteps: record.callsInSteps.isEmpty ? nil : record.callsInSteps,
            tabs: record.tabs.map {
                SessionStatus.Tab(id: $0.tab.rawValue, url: $0.url.map { redaction.redact($0.absoluteString) }, title: $0.title.map(redaction.redact))
            },
            browser: browser, browserProblem: problem, sessionName: record.sessionName,
            profileSource: record.profileChoice?.resolution.source.rawValue,
            profileProblem: record.profileChoice?.resolution.problem?.message,
            savedLogins: record.engineSessionID == nil ? nil : record.isPersistent,
            endsAt: record.state == .detached ? record.keepUntil : nil,
            profilePeers: Optional(ledger.peerIDs(of: record)).flatMap { $0.isEmpty ? nil : $0 },
            readOnly: record.readOnly.map(Self.readOnlyStatus), savedLoginsOff: record.savedLoginsOff?.rawValue,
            savedLoginsOffers: savedLoginsOffers(of: record), idle: registry?.idleStatus(ofClaudeSession: record.claudeSessionID))
    }

    /// The pending offer of a moved folder's saved logins for the session's profile (ofs-bkw), by folder names and profile
    /// names only; nil when there is none.
    private func savedLoginsOffers(of record: AttachmentLedger.SessionRecord) -> [SavedLoginsOfferStatus]? {
        guard let storeKey = record.profileChoice?.resolution.profile?.identity.storeKey,
              let offer = ledger.carryOver?.offer(for: storeKey), !offer.candidates.isEmpty else { return nil }
        return offer.candidates.map { SavedLoginsOfferStatus(folder: $0.folderName, profile: $0.profile) }
    }

    /// The read-only switch as status shows it (ofs-5uz.32).
    static func readOnlyStatus(_ readOnly: AttachmentLedger.ReadOnlyRecord) -> SessionStatus.ReadOnly {
        SessionStatus.ReadOnly(
            since: readOnly.since, turnedOnBy: readOnly.source.rawValue, layers: readOnly.layers.map { $0.active.map(\.rawValue) },
            missingLayers: readOnly.layers.flatMap { layers in
                layers.missing.isEmpty ? nil : layers.missing.map { SessionStatus.ReadOnly.MissingLayer(layer: $0.layer.rawValue, reason: $0.reason) }
            })
    }

    private func browser(of record: AttachmentLedger.SessionRecord) async -> (SessionStatus.Browser?, String?) {
        guard let registry, let session = record.engineSessionID else { return (nil, nil) }
        do {
            guard let diagnostics = try await registry.diagnostics(ofEngineSession: session) else {
                return (nil, "the engine does not report diagnostics")
            }
            return (Self.browser(from: diagnostics), nil)
        } catch {
            return (nil, String(describing: error))
        }
    }

    static func browser(from diagnostics: EngineSessionDiagnostics) -> SessionStatus.Browser {
        let processes = diagnostics.processes.map(process(from:))
        let suspended = diagnostics.processes.compactMap(\.suspendedSeconds).reduce(0, +)
        return SessionStatus.Browser(
            hosting: diagnostics.hosting.rawValue,
            timeInState: TimeInState(
                hidden: diagnostics.times.hidden, live: diagnostics.times.live, suspended: suspended,
                unloaded: diagnostics.times.unloaded),
            processes: processes, footprintMb: processes.reduce(0) { $0 + $1.footprintMb },
            isAudioMuted: diagnostics.silence?.isAudioMuted, audioMuteMethod: diagnostics.silence?.audioMuteMethod.rawValue,
            beepsSuppressed: diagnostics.silence?.beepsSuppressed,
            automaticSwitches: diagnostics.automaticSwitches.flatMap { $0.isEmpty ? nil : $0.map(automaticSwitch(from:)) })
    }

    /// The wire form of a hosting switch the engine made on its own (ofs-zrb, ofs-5uz.11).
    static func automaticSwitch(from report: HostingSwitchReport) -> SessionStatus.AutomaticSwitch {
        SessionStatus.AutomaticSwitch(
            tab: report.tab.rawValue, from: report.from.rawValue, to: report.to.rawValue, method: report.method.rawValue,
            reason: report.reason, willSuspend: report.willSuspend, elapsedMilliseconds: report.elapsedMilliseconds)
    }

    /// The wire form of an engine process. The app target uses it for the shared processes too.
    static func process(from process: EngineProcess) -> ProcessStatus {
        ProcessStatus(
            pid: process.pid, role: process.role.rawValue, state: process.state.rawValue, cpuSeconds: process.cpuSeconds,
            footprintMb: Double(process.footprintBytes) / FootprintStatus.bytesPerMegabyte, responsiblePid: process.responsiblePID,
            suspendedSeconds: process.suspendedSeconds)
    }

    // MARK: The app's own facts

    private func appStatus(includeWindows: Bool) -> AppStatus {
        let command = includeWindows ? Self.appStatusWithWindowsCommand : Self.appStatusCommand
        guard let json = commands?.answer(command: command),
              let status = try? StatusJSON.decode(AppStatus.self, from: json) else { return Self.unavailableAppStatus }
        return status
    }

    /// What a report says about the app when nothing answered for it (the tests' hosts).
    static let unavailableAppStatus = AppStatus(
        pid: Int(getpid()), version: "unknown", iconState: "unknown", iconReasons: ["the host has no app status answerer"],
        counters: [:], suppression: [:], footprint: FootprintStatus(hostMb: 0, totalFootprintMb: 0, responsibleProcesses: []),
        sharedProcesses: [], windows: nil)

    /// True when `pid` is running (or exists but is not ours to signal). A pid of 0 or less is no helper: `kill` would
    /// signal a process group.
    @Sendable static func processIsAlive(_ pid: Int) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid_t(pid), 0) == 0 || errno == EPERM
    }
}
