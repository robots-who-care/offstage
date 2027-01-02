import Darwin
import Foundation
import OffstageIdentity
import RelayWire

/// The helper as Claude Code runs it: a stdio MCP server that relays to the app.
public enum StdioRelay {
    /// Runs until Claude Code closes stdin, a signal arrives, or the parent exits. Never returns.
    /// `profileFlag` is the `--profile` value from the arguments; it goes to the app in every hello.
    public static func run(profileFlag: String? = nil) -> Never {
        for warning in RelayArguments.warnings(profileFlag: profileFlag, environment: ProcessInfo.processInfo.environment) {
            FileHandle.standardError.write(Data((warning + "\n").utf8))
        }
        let log = FileRelayLog()
        let queue = DispatchQueue(label: "offstage-mcp.relay")
        let terminate: @Sendable (Int32, String) -> Void = { code, reason in
            log.event("exit", ["code": String(code), "reason": reason])
            if code != 0 { FileHandle.standardError.write(Data("offstage-mcp: \(reason)\n".utf8)) }
            exit(code)
        }
        let core = RelayCore(
            queue: queue,
            links: XPCAppLinkFactory(log: log),
            output: FileDescriptorSink(),
            log: log,
            makeHello: { HelperHello.forCurrentProcess(profileFlag: profileFlag, isReconnect: $0) },
            terminate: terminate,
            warn: { FileHandle.standardError.write(Data("offstage-mcp: \($0)\n".utf8)) }
        )
        log.event("start", ["ppid": String(getppid()), "session": ProcessInfo.processInfo.environment["CLAUDE_CODE_SESSION_ID"] ?? ""])
        // The lifetime watchers are Dispatch sources, which stop when released: keep them for the
        // life of the process.
        let lifetime = ProcessLifetime(log: log, terminate: terminate)
        lifetime.start()
        core.start()
        StdinReader.start(onFrame: core.receiveFromClaude, onEnd: core.claudeInputEnded)
        withExtendedLifetime((lifetime, core)) { dispatchMain() }
    }
}

/// The helper's command-line queries, which are not part of the relay.
public enum HelperCommands {
    /// `--status`: prints the app's session listing as JSON. Returns the exit code.
    public static func printStatus() -> Int32 {
        AppStatusQuery.run()
    }

    /// `--counters`: prints the app's invisibility counters as JSON (the harness reads them).
    public static func printCounters() -> Int32 {
        AppStatusQuery.run(command: "counters")
    }

    /// `--dev-icon-state <state>`: forces the menubar icon to a state (or `auto`) in a dev-signed app.
    public static func setIconStateForTests(_ state: String) -> Int32 {
        AppStatusQuery.run(command: "dev-icon-state=\(state)")
    }

    /// `--dev-pause on|off|status`: in a dev-signed app, pauses every session, resumes them, or only reads the pause, as the
    /// status menu's Pause Agents and Resume Agents do (ofs-ml8.13): stored, logged and shown on the icon. The
    /// e2e runner turns it off at the start of a run, and the act suite's pause case on and off. Prints the app's answer as
    /// JSON (`PauseStatus`).
    public static func pauseForTests(_ state: String) -> Int32 {
        guard let command = pauseCommand(state: state) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-pause takes on, off or status\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-pause`, or nil for anything but `on`, `off` or `status`.
    static func pauseCommand(state: String) -> String? {
        ["on", "off", "status"].contains(state) ? "dev-pause=\(state)" : nil
    }

    /// `--dev-approval list|allow|allow-once|deny`: in a dev-signed app, answers the oldest pending approval of the session
    /// named by this process's `CLAUDE_CODE_SESSION_ID` as the person's Allow for This Session, Allow Once or Deny in the
    /// status menu would, or only lists the session's pending approvals (ofs-ml8.8). The credentials suite answers a login's
    /// first fill and a passkey's questions (ofs-0y0.19) with it. Prints the app's answer as JSON.
    public static func approvalForTests(_ action: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard let command = approvalCommand(action: action, sessionID: environment["CLAUDE_CODE_SESSION_ID"]) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-approval takes list, allow, allow-once or deny, and needs CLAUDE_CODE_SESSION_ID in the environment\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-approval`, or nil for an action other than `list`, `allow`, `allow-once` or `deny`, or
    /// no session id.
    static func approvalCommand(action: String, sessionID: String?) -> String? {
        guard ["list", "allow", "allow-once", "deny"].contains(action), let sessionID, !sessionID.isEmpty else { return nil }
        return "dev-approval=\(action):\(sessionID)"
    }

    /// `--dev-handback <claude session id> [--result handed-back|couldnt|status]`: in a dev-signed app, ends the session's
    /// pending `request_human` handoff as the person's Hand Back (`handed-back`, the default) or Couldn't Do It (`couldnt`)
    /// in the session's window would, or only reads the session's handoff and its history rows (`status`) (ofs-ml8.6). The
    /// handoff suite's cases use it, since no agent path opens the window. Prints the app's answer as JSON.
    public static func handBackForTests(session: String, result: String = "handed-back") -> Int32 {
        guard let command = handBackCommand(session: session, result: result) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-handback needs a Claude session id, and --result takes handed-back, couldnt or status\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-handback`, or nil for an empty session id or a result other than `handed-back`,
    /// `couldnt` or `status`.
    static func handBackCommand(session: String, result: String) -> String? {
        guard ["handed-back", "couldnt", "status"].contains(result), !session.isEmpty, !session.hasPrefix("-") else { return nil }
        return "dev-handback=\(result):\(session)"
    }

    /// `--dev-login-offer list|carry|decline [<folder profile>]`: in a dev-signed app, answers the offer of a moved folder's
    /// saved logins for the profile of the session named by this process's `CLAUDE_CODE_SESSION_ID` as the person's Carry
    /// Over or Not Now on the offer's notification or in Settings would, about the candidate named by its folder profile (needed when the offer
    /// lists several), or only lists the offer (ofs-bkw). The persistence suite's moved-folder case uses it. Prints the
    /// app's answer as JSON.
    public static func loginOfferForTests(_ action: String, candidate: String? = nil,
                                          environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard let command = loginOfferCommand(action: action, candidate: candidate, sessionID: environment["CLAUDE_CODE_SESSION_ID"]) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-login-offer takes list, carry or decline and an optional folder profile (no colon or white space), and needs CLAUDE_CODE_SESSION_ID in the environment\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-login-offer` (the session id last, since it may hold a colon), or nil for another action,
    /// a candidate with a colon, white space or control characters, or no session id.
    static func loginOfferCommand(action: String, candidate: String?, sessionID: String?) -> String? {
        guard ["list", "carry", "decline"].contains(action), let sessionID, !sessionID.isEmpty else { return nil }
        if let candidate {
            guard !candidate.isEmpty, candidate.count <= 80,
                  !candidate.unicodeScalars.contains(where: { $0 == ":" || CharacterSet.whitespacesAndNewlines.contains($0)
                      || CharacterSet.controlCharacters.contains($0) }) else { return nil }
        }
        return "dev-login-offer=\(action):\(candidate ?? ""):\(sessionID)"
    }

    /// `--dev-status-item hidden|auto|status`: in a dev-signed app, makes a reopen count the menubar icon as hidden, so it
    /// shows the fallback window (`hidden`), follows the app's own reading again (`auto`), or only reads the switch
    /// (ofs-wfs). In memory only: nothing of the person's or the system's changes, and a relaunch is back to `auto`.
    /// Prints the app's answer as JSON (`StatusItemStatus`).
    public static func statusItemForTests(_ state: String) -> Int32 {
        guard let command = statusItemCommand(state: state) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-status-item takes hidden, auto or status\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-status-item`, or nil for anything but `hidden`, `auto` or `status`.
    static func statusItemCommand(state: String) -> String? {
        ["hidden", "auto", "status"].contains(state) ? "dev-status-item=\(state)" : nil
    }

    /// `--dev-notifications off|on|status`: in a dev-signed app, turns the system notifications of the waits on the person
    /// off for a test run, back on, or only reads them (ofs-ml8.5). The e2e runner and the gate send `off` at the start of
    /// each run and stop unless the answer says `"posting":"off_for_tests"`. In memory only: a relaunch is back on. Prints
    /// the app's answer as JSON (`NotificationsStatus`).
    public static func notificationsForTests(_ state: String) -> Int32 {
        guard let command = notificationsCommand(state: state) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-notifications takes off, on or status\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-notifications`, or nil for anything but `off`, `on` or `status`.
    static func notificationsCommand(state: String) -> String? {
        ["off", "on", "status"].contains(state) ? "dev-notifications=\(state)" : nil
    }

    /// `--dev-notification-click <id>`: in a dev-signed app, rehearses a click on the notification of a wait on the person
    /// (ofs-ml8.5): the menu at its session, decided as a click decides it, without opening anything or holding the person's
    /// span. The id is one of `status --json`'s `app.notifications.waits`. Prints the app's answer as JSON
    /// (`DevNotificationClickAnswer`).
    public static func notificationClickForTests(_ id: String) -> Int32 {
        guard let command = notificationClickCommand(id: id) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-notification-click takes a notification id from status --json\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-notification-click`, or nil for an empty id or one with white space or control
    /// characters.
    static func notificationClickCommand(id: String) -> String? {
        guard isNotificationID(id) else { return nil }
        return "dev-notification-click=\(id)"
    }

    /// `--dev-notification-click <id> --action <show-in-menu|allow|allow-once|deny> [--answer]`: in a dev-signed app,
    /// rehearses an action in the Options of the notification of a wait on the person (ofs-ab4). Show in Menu is rehearsed
    /// as a click; an answer (`allow` is Allow for This Session) is decided as the person's would be and answers nothing,
    /// unless `--answer` asks the app to answer the question through `--dev-approval`'s path. Prints the app's answer as
    /// JSON (`DevNotificationClickAnswer`).
    public static func notificationActionForTests(_ id: String, action: String, answer: Bool) -> Int32 {
        guard let command = notificationActionCommand(id: id, action: action, answer: answer) else {
            FileHandle.standardError.write(Data(("offstage-mcp: --dev-notification-click <id> --action takes show-in-menu, allow, allow-once "
                + "or deny; --answer only follows allow, allow-once or deny\n").utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-notification-click <id> --action <action> [--answer]`, or nil for a bad id, an action
    /// that is not one of the four, or `--answer` after `show-in-menu`.
    static func notificationActionCommand(id: String, action: String, answer: Bool) -> String? {
        guard isNotificationID(id), ["show-in-menu", "allow", "allow-once", "deny"].contains(action),
              !(answer && action == "show-in-menu") else { return nil }
        return "dev-notification-action=\(action):\(answer ? "answer" : "rehearse"):\(id)"
    }

    /// A notification id as `status --json` lists them: not empty, at most 300 characters, no white space or control
    /// characters.
    private static func isNotificationID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 300
            && !id.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.properties.generalCategory == .control })
    }

    /// `--dev-force-activation`: asks a dev-signed app to count one activation without activating
    /// (the e2e runner's `OFFSTAGE_TEST_ACTIVATE=1` hook). Prints the app's answer as JSON.
    public static func forceActivationForTests() -> Int32 {
        AppStatusQuery.run(command: "dev-force-activation")
    }

    /// `--dev-silent-sound`: asks a dev-signed app to play a system sound of all-zero samples, one inaudible request to
    /// the sound server (`OFFSTAGE_TEST_SILENT_SOUND=1` in harness/gate.zsh and harness/e2e.zsh, ofs-285.15). Prints the
    /// app's answer as JSON.
    public static func silentSoundForTests() -> Int32 {
        AppStatusQuery.run(command: "dev-silent-sound")
    }

    /// `--dev-hosting live|hidden`: switches the tabs of the session named by this process's
    /// `CLAUDE_CODE_SESSION_ID` between live and hidden hosting in a dev-signed app. Prints the
    /// app's answer as JSON.
    public static func hostingForTests(_ mode: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard let command = hostingCommand(mode: mode, sessionID: environment["CLAUDE_CODE_SESSION_ID"]) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-hosting takes live or hidden, and needs CLAUDE_CODE_SESSION_ID in the environment\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-hosting`, or nil when the mode is unknown or there is no session id.
    static func hostingCommand(mode: String, sessionID: String?) -> String? {
        guard mode == "live" || mode == "hidden", let sessionID, !sessionID.isEmpty else { return nil }
        return "dev-hosting=\(mode):\(sessionID)"
    }

    /// `--dev-spi-disable <name>[,<name>...]`: in a dev-signed app, treats those private symbols as missing from now until
    /// the app quits, as `OFFSTAGE_SPI_DISABLE` would at launch (the e2e harness's way to show a case failing with a
    /// feature stubbed out). Prints the app's answer as JSON.
    public static func spiDisableForTests(_ names: String) -> Int32 {
        guard let command = spiDisableCommand(names: names) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-spi-disable takes one or more symbol names separated by commas\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-spi-disable`, or nil when the list has no names or an empty one. Names may hold spaces
    /// (`-[WKWebView _name:]`); the app splits on commas only.
    static func spiDisableCommand(names: String) -> String? {
        let entries = names.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !entries.isEmpty, entries.allSatisfy({ !$0.isEmpty && !$0.contains("\n") }) else { return nil }
        return "dev-spi-disable=" + entries.joined(separator: ",")
    }

    /// `--dev-store <uuid>`: in a dev-signed app, gives the browser of the session named by this
    /// process's `CLAUDE_CODE_SESSION_ID`, once created, the persistent store with that identifier
    /// (ofs-1t4.22's end-to-end check). Prints the app's answer as JSON.
    public static func storeForTests(_ store: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard let command = storeCommand(store: store, sessionID: environment["CLAUDE_CODE_SESSION_ID"]) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-store takes a store UUID, and needs CLAUDE_CODE_SESSION_ID in the environment\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-store`, or nil when the store is no UUID or there is no session id.
    static func storeCommand(store: String, sessionID: String?) -> String? {
        guard let uuid = UUID(uuidString: store), let sessionID, !sessionID.isEmpty else { return nil }
        return "dev-store=\(uuid.uuidString):\(sessionID)"
    }

    /// `--dev-input-route <auto|spi|nsevent|script> [--missing sym,sym] [--fault name,name]`: in a dev-signed app, pins the
    /// input route of the session named by this process's `CLAUDE_CODE_SESSION_ID` (ofs-5uz.3): its actions take that
    /// route alone, with the named interaction symbols treated as missing and the named dev faults injected (the app's
    /// `InputFault`, ofs-57v.10); `auto` alone clears the pin. Prints the app's answer as JSON.
    public static func inputRouteForTests(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard let command = inputRouteCommand(arguments, sessionID: environment["CLAUDE_CODE_SESSION_ID"]) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-input-route takes auto, spi, nsevent or script, then optionally --missing <symbol>[,<symbol>...] and --fault <name>[,<name>...], and needs CLAUDE_CODE_SESSION_ID in the environment\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-input-route`, or nil when the route is unknown, the options are malformed or there is
    /// no session id. The app checks the fault names.
    static func inputRouteCommand(_ arguments: [String], sessionID: String?) -> String? {
        guard let route = arguments.first, ["auto", "spi", "nsevent", "script"].contains(route),
              let sessionID, !sessionID.isEmpty, arguments.count % 2 == 1 else { return nil }
        var options: [String: [String]] = [:]
        for index in stride(from: 1, to: arguments.count, by: 2) {
            let name = arguments[index]
            guard ["--missing", "--fault"].contains(name), options[name] == nil else { return nil }
            let values = arguments[index + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard !values.isEmpty, values.allSatisfy({ !$0.isEmpty }) else { return nil }
            options[name] = values
        }
        var object: [String: Any] = ["session": sessionID, "route": route, "missing": options["--missing"] ?? []]
        if let faults = options["--fault"] { object["faults"] = faults }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return "dev-input-route=" + String(decoding: data, as: UTF8.self)
    }

    /// `--dev-end-session`: in a dev-signed app, ends the session named by this process's
    /// `CLAUDE_CODE_SESSION_ID` as `/clear` does (a hard unload). Prints the app's answer as JSON.
    public static func endSessionForTests(environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard let command = endSessionCommand(sessionID: environment["CLAUDE_CODE_SESSION_ID"]) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-end-session needs CLAUDE_CODE_SESSION_ID in the environment\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-end-session`, or nil when there is no session id.
    static func endSessionCommand(sessionID: String?) -> String? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return "dev-end-session=\(sessionID)"
    }

    /// `--dev-forget-profile-store`: in a dev-signed app, ends the session named by this process's
    /// `CLAUDE_CODE_SESSION_ID` and removes its profile's entry from the app's store map, so an end-to-end run that made a
    /// profile's store on purpose leaves no entry behind (ofs-5mq.2). Prints the app's answer as JSON, with the store's
    /// identifier for the caller to delete after a quit.
    public static func forgetProfileStoreForTests(environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard let command = forgetProfileStoreCommand(sessionID: environment["CLAUDE_CODE_SESSION_ID"]) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-forget-profile-store needs CLAUDE_CODE_SESSION_ID in the environment\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-forget-profile-store`, or nil when there is no session id.
    static func forgetProfileStoreCommand(sessionID: String?) -> String? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return "dev-forget-profile-store=\(sessionID)"
    }

    /// `--dev-quit`: asks a dev-signed app to quit as the menubar's Quit item does, so a test can
    /// exercise the helpers' stand-down without AppleScript (ofs-gck). Prints the app's answer.
    public static func quitForTests() -> Int32 {
        AppStatusQuery.run(command: "dev-quit")
    }

    /// `--dev-quit-reason <reason>`: asks a dev-signed app to send itself the quit Apple Event of a
    /// logout, restart or shutdown with that reason (`logout`, `really-logout`, `restart`,
    /// `shutdown`, ..., or `none`; then `:parameter` and `:run-loop`, see the app's
    /// `dev-quit-reason`), so a test can measure that quit without logging anyone out
    /// (ofs-285.11). The app checks the name. Prints its answer.
    public static func quitWithReasonForTests(_ reason: String) -> Int32 {
        guard let command = quitReasonCommand(reason: reason) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-quit-reason takes a reason name, such as logout, shutdown or none\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-quit-reason`, or nil for an empty name or one with a character
    /// no reason name has.
    static func quitReasonCommand(reason: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz-:")
        guard !reason.isEmpty, reason.allSatisfy(allowed.contains) else { return nil }
        return "dev-quit-reason=\(reason)"
    }

    /// `--dev-opbridge-self-test`: asks a dev-signed app to run the 1Password SDK core's self-test inside itself
    /// (`opbridge_wasm_self_test` with `{"runtime":"sdk-core"}`), proving the core runs in the signed bundle without
    /// contacting 1Password (ofs-57v.2). Prints the app's answer as JSON.
    public static func opbridgeSelfTestForTests() -> Int32 {
        AppStatusQuery.run(command: "dev-opbridge-self-test")
    }

    /// `--dev-credential-provider <name>`: in a dev-signed app, makes the named credential provider (`1password`, or
    /// `fixture` in a dev build, ofs-57v.3) the app's until it quits. The e2e runner's `--provider fixture` sends
    /// `fixture` at the start of a run and `1password` at the end. The app checks the name. Prints its answer as JSON.
    public static func credentialProviderForTests(_ name: String) -> Int32 {
        guard let command = credentialProviderCommand(name: name) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-credential-provider takes a provider name, such as 1password or fixture\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-credential-provider`, or nil for an empty name or one with a character no provider
    /// name has (lowercase letters, digits and `-`).
    static func credentialProviderCommand(name: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        guard !name.isEmpty, name.count <= 64, name.allSatisfy(allowed.contains) else { return nil }
        return "dev-credential-provider=\(name)"
    }

    /// `--dev-credentials-probe <origin> [--resolve]`: asks a dev-signed app's credential provider for the items matching
    /// an `http` or `https` origin, and with `resolve` reads the first one's password (ofs-57v.2's sitting). The app
    /// answers counts, states and times only. It may wait on the password manager's approval prompt (60 s for the list,
    /// again for the read), so this waits longer than the other hooks. Prints the app's answer as JSON.
    public static func credentialsProbeForTests(origin: String, resolve: Bool) -> Int32 {
        guard let command = credentialsProbeCommand(origin: origin, resolve: resolve) else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-credentials-probe takes an origin such as https://example.com, then optionally --resolve\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command, timeout: .seconds(200))
    }

    /// The wire command for `--dev-credentials-probe`, or nil unless `origin` is an `http` or `https` URL with a host
    /// and nothing but an optional port and path after it.
    static func credentialsProbeCommand(origin: String, resolve: Bool) -> String? {
        guard origin.count <= 2048, let url = URL(string: origin), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host(percentEncoded: false), !host.isEmpty,
              url.query == nil, url.fragment == nil, url.user == nil, url.password == nil else { return nil }
        let request: [String: Any] = ["origin": origin, "resolve": resolve]
        guard let data = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return "dev-credentials-probe=" + String(decoding: data, as: UTF8.self)
    }

    /// `--dev-gate <command>`: sends `dev-gate-run=<json>` or `dev-gate-status` to a dev-signed app
    /// (harness/gate.zsh --bundle). Anything else is refused here, so the flag is no general channel.
    public static func gateCommandForTests(_ command: String) -> Int32 {
        guard command == "dev-gate-status" || command.hasPrefix("dev-gate-run=") else {
            FileHandle.standardError.write(Data("offstage-mcp: --dev-gate takes dev-gate-status or dev-gate-run=<json>\n".utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }
}
