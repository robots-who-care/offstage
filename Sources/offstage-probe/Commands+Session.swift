import AppKit
import Foundation
import WebKit

extension Probe {
    /// Every command the probe answers. `offstage-probe help` describes them.
    func registerCommands() {
        let table: [(String, CommandRouter.Handler)] = [
            ("ping", { [unowned self] in try await ping($0) }),
            ("sessions", { [unowned self] _ in listSessions() }),
            ("session-open", { [unowned self] in try await openSessionCommand($0) }),
            ("session-close", { [unowned self] in try await closeSessionCommand($0) }),
            ("wait", { try await Self.wait($0) }),
            ("quit", { [unowned self] in await quit($0) }),
            ("remember-secret", { [unowned self] in try rememberSecret($0) }),
            ("forget-secrets", { [unowned self] _ in forgetSecrets() }),
            ("navigate", { [unowned self] in try await navigate($0) }),
            ("state", { [unowned self] in try await state($0) }),
            ("cadence", { [unowned self] in try await cadence($0) }),
            ("frames", { [unowned self] in try await frames($0) }),
            ("text", { [unowned self] in try await text($0) }),
            ("snapshot", { [unowned self] in try await snapshot($0) }),
            ("eval", { [unowned self] in try await evaluate($0) }),
            ("eval-all", { [unowned self] in try await evaluateConcurrently($0) }),
            ("click", { [unowned self] in try await click($0) }),
            ("type", { [unowned self] in try await type($0) }),
            ("press", { [unowned self] in try await press($0) }),
            ("screenshot", { [unowned self] in try await screenshot($0) }),
            ("cookies", { [unowned self] in try await cookies($0) }),
            ("stores", { [unowned self] _ in await stores() }),
            ("delete-store", { [unowned self] in try await deleteStore($0) }),
            ("flush-cookies", { [unowned self] in try await flushCookies($0) }),
            ("wait-suspended", { [unowned self] in try await waitSuspended($0) }),
            ("tier1", { [unowned self] in try await waitSuspended($0) }),
            ("tier2", { [unowned self] in try await tier2($0) }),
            ("tier3", { [unowned self] in try await tier3($0) }),
            ("reveal", { [unowned self] in try await reveal($0) }),
            ("settle", { [unowned self] in try await settleCommand($0) }),
        ]
        for (name, handler) in table { router.register(name, handler) }
    }

    func ping(_ arguments: ProbeArguments) async throws -> [String: Any] {
        [
            "pid": Int(getpid()), "probe": options.probeName, "outDir": output.directory.path,
            "uptimeSeconds": Date().timeIntervalSince(startedAt).rounded(toPlaces: 1),
            "sessions": sessions.keys.sorted(), "allowsReveal": options.allowsReveal,
            "nseventRoute": options.enablesNSEventRoute, "windowsOnDisplay": WindowCensus.ownWindowsOnDisplay(),
            "focus": focus.json, "processes": PageProcess.counts(),
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "webKit": Bundle(for: WKWebView.self).infoDictionary?["CFBundleVersion"] as Any,
        ]
    }

    func listSessions() -> [String: Any] {
        ["sessions": sessions.values.sorted { $0.name < $1.name }.map(describe)]
    }

    func openSessionCommand(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let name = try arguments.required("name")
        let config = try HostingConfig(argument: arguments.string("config") ?? "a")
        let store = try StoreCatalog.slot(named: arguments.string("store") ?? "ephemeral")
        let session = try await openSession(named: name, config: config, store: store)
        var reply = describe(session)
        reply["storeSharedWith"] = sharers(of: session)
        return reply
    }

    func closeSessionCommand(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let name = try arguments.required("name")
        try await closeSession(named: name)
        return ["closed": name, "processes": PageProcess.counts()]
    }

    /// Sleeps inside the probe, for callers that cannot sleep themselves.
    static func wait(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let duration = try arguments.seconds("seconds", default: 1)
        try await Task.sleep(for: duration)
        return ["waitedMs": duration.milliseconds]
    }

    /// `quit [--graceful]`: closes every session (tabs released, no process killed) and ends the
    /// process 300 ms after the reply is sent. By default that is `exit(0)`: no
    /// `NSApplication.willTerminateNotification`, no AppKit teardown. `--graceful` calls
    /// `NSApp.terminate(nil)` instead, which posts `willTerminate` and then exits, as the app's
    /// own quit does (AppController.applicationShouldTerminate).
    func quit(_ arguments: ProbeArguments) async -> [String: Any] {
        let mode = QuitMode(arguments)
        let names = sessions.keys.sorted()
        for name in names { try? await closeSession(named: name) }
        secrets.removeAll()
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            switch mode {
            case .exit: exit(0)
            case .terminate: NSApp.terminate(nil)
            }
        }
        return ["closed": names, "mode": mode.rawValue]
    }

    func rememberSecret(_ arguments: ProbeArguments) throws -> [String: Any] {
        let name = try arguments.required("name")
        let value = try arguments.required("value")
        secrets[name] = value
        return ["remembered": name, "characters": value.count]
    }

    func forgetSecrets() -> [String: Any] {
        let names = secrets.keys.sorted()
        secrets.removeAll()
        return ["forgot": names]
    }
}

/// How `quit` ends the probe process.
enum QuitMode: String, Equatable {
    /// `exit(0)`, the default since spike 7 began.
    case exit
    /// `NSApp.terminate(nil)` (`--graceful`): AppKit's quit, with `willTerminate`.
    case terminate

    init(_ arguments: ProbeArguments) {
        self = arguments.flag("graceful") ? .terminate : .exit
    }
}
