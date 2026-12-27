import AppKit
import Foundation
import OffstageEngine
import WebKit

/// The probe's state: named sessions, the output folder, remembered secrets, the window
/// watchdog and the focus ledger. Each `Commands+*.swift` file adds one group of commands.
@MainActor
final class Probe {
    let options: ServeOptions
    let output: ProbeOutput
    let router: CommandRouter
    let watchdog = WindowWatchdog()
    let focus = FocusLedger()
    let startedAt = Date()
    private(set) var sessions: [String: ProbeSession] = [:]
    /// Secrets the user typed into `offstage-probe secret --remember`. Memory only: never
    /// written, logged or returned, and gone at `forget-secrets` or quit.
    var secrets: [String: String] = [:]

    init(options: ServeOptions) throws {
        self.options = options
        output = try ProbeOutput(directory: options.resolvedOutputDirectory)
        router = CommandRouter(log: ActionLog(file: output.directory.appendingPathComponent("actions.jsonl")))
        registerCommands()
    }

    /// Starts the watchdogs, then opens the `main` session unless told not to.
    func start() async throws {
        watchdog.start(abortFile: output.directory.appendingPathComponent("abort.json"),
                       allowedOnDisplay: { [weak self] in self?.revealedSessionCount ?? 0 },
                       repark: { [weak self] in self?.reparkAll() })
        focus.start(isRevealing: { [weak self] in (self?.revealedSessionCount ?? 0) > 0 })
        guard options.opensMainSession else { return }
        try await openSession(named: "main", config: options.config, store: options.store)
    }

    // MARK: Sessions

    @discardableResult
    func openSession(named name: String, config: HostingConfig, store: StoreSlot) async throws -> ProbeSession {
        guard sessions[name] == nil else { throw ProbeError.refused("a session called \(name) is already open") }
        let session = try await ProbeSession.open(name: name, config: config, store: store)
        sessions[name] = session
        return session
    }

    func closeSession(named name: String) async throws {
        guard let session = sessions.removeValue(forKey: name) else { throw ProbeError.notFound("session \(name)") }
        await session.close()
    }

    func session(_ arguments: ProbeArguments) throws(ProbeError) -> ProbeSession {
        try session(named: arguments.sessionName)
    }

    func session(named name: String) throws(ProbeError) -> ProbeSession {
        guard let session = sessions[name] else {
            throw .notFound("session \(name); open ones: \(sessions.keys.sorted().joined(separator: ", "))")
        }
        return session
    }

    /// Sessions other than `session` that use the same store.
    func sharers(of session: ProbeSession) -> [String] {
        guard session.store != .ephemeral else { return [] }
        return sessions.values.filter { $0 !== session && $0.store == session.store }.map(\.name).sorted()
    }

    /// Refuses a hard unload while other sessions exist: it ends the network process that every
    /// session in the probe shares, which the product's engine would only do with nothing loaded.
    func refuseHardUnload(besides session: ProbeSession) throws(ProbeError) {
        let others = sessions.values.filter { $0 !== session }.map(\.name).sorted()
        guard others.isEmpty else {
            throw .refused("--kill ends the network process every probe session shares; close \(others.joined(separator: ", ")) first")
        }
    }

    // MARK: Windows

    var revealedSessionCount: Int {
        sessions.values.filter { $0.placement == .visible }.count
    }

    private func reparkAll() {
        for session in sessions.values { session.parking.repark() }
    }

    /// Everything a reply says about one session without touching its page.
    func describe(_ session: ProbeSession) -> [String: Any] {
        let webView = try? session.webView
        return [
            "session": session.name, "config": session.config.letter, "store": session.store.description,
            "placement": session.placement.rawValue, "tabGeneration": session.tabGeneration,
            "navigation": session.counters.json, "url": JSONValues.describe(webView?.url, full: options.showsFullURLs),
            "process": webView.map(PageProcess.describe) ?? ["state": "none"],
        ]
    }
}
