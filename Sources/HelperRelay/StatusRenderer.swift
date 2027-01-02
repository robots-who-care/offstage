import Foundation
import RelayWire

/// The human listing `offstage-mcp status` prints without `--json`.
public enum StatusRenderer {
    public static func render(_ report: StatusReport) -> String {
        var lines = headerLines(of: report.app)
        lines += memoryLines(of: report.app)
        lines += report.app.windows.map(windowLines(of:)) ?? []
        lines.append("")
        lines.append("Sessions: \(report.sessions.count), connections: \(report.connections), refused peers: \(report.refusals)")
        if let map = report.profileMap {
            lines.append("Profile map: \(map.state)" + (map.state == ProfileMapStatus.loaded ? ", \(map.entries) usable entries" : ""))
            lines += map.problems.map { "  map problem: \($0)" }
        }
        if let unload = report.idleUnload { lines += idleUnloadLines(of: unload) }
        for session in report.sessions { lines += sessionLines(of: session) }
        return lines.joined(separator: "\n")
    }

    // MARK: Sections

    private static func headerLines(of app: AppStatus) -> [String] {
        var lines = ["Offstage \(app.version), pid \(app.pid), icon \(app.iconState)"]
        if let description = app.iconDescription { lines.append("  icon description: \(description)") }
        lines += app.iconReasons.map { "  icon reason: \($0)" }
        let active = app.counters.filter { $0.value != 0 }.sorted { $0.key < $1.key }
        lines.append("Invisibility counters: " + (active.isEmpty ? "all zero" : active.map { "\($0.key) \($0.value)" }.joined(separator: ", ")))
        if let isActive = app.isActive { lines.append("App active: " + (isActive ? "yes" : "no")) }
        let suppressed = app.suppression.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        lines.append("Suppressed: " + suppressed.joined(separator: ", "))
        if let credentials = app.credentials {
            lines.append("Credentials: \(credentials.provider) \(credentials.state)" + (credentials.detail.map { " (\($0))" } ?? ""))
        }
        if let pause = app.pause { lines.append(pauseLine(pause)) }
        if let reveal = app.reveal { lines.append(revealLine(reveal)) }
        if let statusItem = app.statusItem { lines.append(statusItemLine(statusItem)) }
        if let passkeys = app.passkeys { lines.append(passkeysLine(passkeys)) }
        if let notifications = app.notifications { lines.append(notificationsLine(notifications)) }
        return lines
    }

    /// The notifications of the waits on the person (ofs-ml8.5): whether they post, the permission and the waits now.
    static func notificationsLine(_ status: NotificationsStatus) -> String {
        let posting = switch status.posting {
        case "off_for_tests": "off for a test run"
        case "unavailable": "unavailable"
        default: "on"
        }
        let asked = status.authorizationRequested ? ", asked this run" : ""
        return "Notifications: \(posting), permission \(status.authorization.replacingOccurrences(of: "_", with: " "))\(asked); "
            + "\(status.waits.count) wait(s) on the person now, \(status.posted) posted since launch"
    }

    /// The agent's stored passkeys per site (ofs-0y0.19): counts only.
    static func passkeysLine(_ passkeys: PasskeyStatus) -> String {
        if let problem = passkeys.problem { return "Passkeys: not listed (\(problem))" }
        guard !passkeys.sites.isEmpty else { return "Passkeys: none stored" }
        let sites = passkeys.sites.map { "\($0.site) \($0.passkeys)" + ($0.profile.map { " (\($0))" } ?? "") }
        return "Passkeys: \(passkeys.total) stored: " + sites.joined(separator: ", ")
    }

    /// Whether a reopen counts the menubar icon as shown, and the dev switch that can count it as hidden (ofs-wfs).
    static func statusItemLine(_ status: StatusItemStatus) -> String {
        let real = status.realShown ? "shown" : "hidden (" + status.realReasons.joined(separator: "; ") + ")"
        guard status.mode == "auto" else {
            return "Status item: counted as \(status.shown ? "shown" : "hidden") by the dev switch (\(status.mode)), so a reopen "
                + (status.shown ? "opens the menu" : "shows the fallback window") + "; the app's own reading: \(real)"
        }
        return "Status item: \(real), so a reopen " + (status.shown ? "opens the menu" : "shows the fallback window")
    }

    /// How many sessions the person has in a reveal window (ofs-925), what their reveals refused and what they lent.
    static func revealLine(_ reveal: RevealStatus) -> String {
        var line = "Reveal: \(reveal.shown) session(s) shown; \(reveal.refusedCalls) call(s) refused since launch; "
            + "\(reveal.personPastes) paste(s) lent"
        if reveal.cutShortPastes > 0 { line += ", \(reveal.cutShortPastes) cut short" }
        if reveal.refusedPasteCommands > 0 { line += "; \(reveal.refusedPasteCommands) paste command(s) refused into other views" }
        return line
    }

    /// Whether every session is paused (ofs-ml8.13) and how many calls the pause refused.
    static func pauseLine(_ pause: PauseStatus) -> String {
        let state = pause.paused
            ? "agents paused from the menu bar icon, \(pause.refusedSincePaused) call(s) refused since"
            : "off"
        return "Pause: \(state); \(pause.refusedCalls) call(s) refused since launch"
    }

    private static func memoryLines(of app: AppStatus) -> [String] {
        let footprint = app.footprint
        var lines = ["Footprint: \(megabytes(footprint.totalFootprintMb)) total, host \(megabytes(footprint.hostMb)), \(footprint.responsibleProcesses.count) other process(es)"]
        for process in footprint.responsibleProcesses {
            lines.append("  pid \(process.pid) \(process.name) \(megabytes(process.footprintMb))")
        }
        for process in app.sharedProcesses { lines.append("  shared: " + processLine(process)) }
        return lines
    }

    private static func windowLines(of windows: [WindowStatus]) -> [String] {
        var lines = ["Windows: \(windows.count)"]
        for window in windows {
            let behavior = window.collectionBehavior.isEmpty ? "none" : window.collectionBehavior.joined(separator: "+")
            let views = window.webViews.map { $0 > 0 ? ", web views \($0)" : "" } ?? ""
            lines.append("  #\(window.number) \(window.windowClass) visible \(window.isVisible), sharing \(window.sharingType), collection \(behavior) (\(window.collectionBehaviorRaw)), level \(window.level)\(views)")
        }
        return lines
    }

    /// Why a session keeps no saved logins, from `saved_logins_off` (ofs-5mq.3).
    static func savedLoginsOffWords(_ reason: String) -> String {
        switch reason {
        case "agent": "the agent asked"
        case "profile": "the profile's savedLogins setting is off"
        case "settings": "Offstage's settings can't be read"
        default: reason
        }
    }

    private static func sessionLines(of session: SessionStatus) -> [String] {
        let helper = session.isHelperAlive ? "" : " (helper \(session.helperPid) is gone)"
        var lines = ["", "\(session.claudeSessionId)  \(session.state)\(helper)  \(session.projectDirectory ?? "no project")"]
        if let name = session.sessionName { lines.append("  name: \(name)") }
        if let readOnly = session.readOnly {
            let layers = readOnly.layers.map { ", layers: " + $0.joined(separator: ", ") } ?? ", layers when its browser opens"
            let missing = (readOnly.missingLayers ?? []).map { "\($0.layer) (\($0.reason))" }
            lines.append("  read-only: on (turned on by \(readOnly.turnedOnBy)\(layers))" + (missing.isEmpty ? "" : "; missing: " + missing.joined(separator: "; ")))
        }
        if let profile = session.profile {
            lines.append("  profile: \(profile)" + (session.profileSource.map { " (from \($0))" } ?? ""))
        } else if let problem = session.profileProblem {
            lines.append("  profile refused" + (session.profileSource.map { " (\($0))" } ?? "") + ": \(problem)")
        }
        if let off = session.savedLoginsOff { lines.append("  saved logins: none (\(Self.savedLoginsOffWords(off)))") }
        if let peers = session.profilePeers { lines.append("  shares its profile with: \(peers.joined(separator: ", "))") }
        if let offers = session.savedLoginsOffers, !offers.isEmpty {
            let folders = offers.map { "\($0.folder) (\($0.profile))" }.joined(separator: ", ")
            lines.append("  saved logins offer: from \(folders), waiting for the person in Offstage's Settings")
        }
        let calls = session.toolCalls.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        lines.append("  tool calls: \(session.toolCallsTotal)" + (calls.isEmpty ? "" : " (\(calls))"))
        let modes = Dictionary(session.toolCallsByMode.values.flatMap { $0 }, uniquingKeysWith: +)
            .sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        if !modes.isEmpty { lines.append("  by hosting mode: \(modes)") }
        for tab in session.tabs { lines.append("  tab \(tab.id) \(tab.url ?? "blank")") }
        if let idle = session.idle { lines += idleLines(of: idle) }
        if let problem = session.browserProblem { lines.append("  browser unreadable: \(problem)") }
        guard let browser = session.browser else { return lines }
        let times = browser.timeInState
        lines.append("  hosting \(browser.hosting); time hidden \(seconds(times.hidden)), live \(seconds(times.live)), suspended \(seconds(times.suspended)), unloaded \(seconds(times.unloaded))")
        for process in browser.processes { lines.append("  " + processLine(process)) }
        lines.append("  session footprint \(megabytes(browser.footprintMb))")
        for change in browser.automaticSwitches ?? [] {
            lines.append("  automatic switch: tab \(change.tab) \(change.method)" + (change.reason.map { " (\($0))" } ?? ""))
        }
        return lines
    }

    /// The session's idle clock and its last tier 1 (ofs-3jg.4, ofs-3jg.5).
    static func idleLines(of idle: SessionIdleStatus) -> [String] {
        let timestamp = { (date: Date?) in date.map { ISO8601DateFormatter().string(from: $0) } ?? "?" }
        var line = switch idle.state {
        case .notStarted: "  idle: not started (no call has ended yet)"
        case .running: "  idle: since \(timestamp(idle.idleSince)), tier \(idle.nextTier.map(String.init) ?? "?") due \(timestamp(idle.dueAt))"
        case .paused: "  idle: paused (" + (idle.pausedBecause ?? []).map(idlePauseWords).joined(separator: ", ") + ")"
        case .done: "  idle: since \(timestamp(idle.idleSince)), every tier reached"
        }
        if idle.timeouts.source == "dev" {
            line += "; dev timeouts \(seconds(idle.timeouts.tier1Seconds)), \(seconds(idle.timeouts.tier2Seconds)), \(seconds(idle.timeouts.tier3Seconds))"
        }
        var lines = [line]
        if let last = idle.lastTier1 {
            lines.append("  last idle tier 1: \(timestamp(last.at)) after \(seconds(last.idleSeconds)) idle, \(last.tabs.count) page(s) switched"
                + (last.problem.map { "; did not run: \($0)" } ?? ""))
            for tab in last.tabs {
                lines.append("    tab \(tab.tab) \(tab.from) -> \(tab.to) \(tab.method), " + (tab.willSuspend ? "will suspend" : "will not suspend"))
            }
        }
        lines += idleTierTwoLines(of: idle)
        return lines
    }

    static func idlePauseWords(_ pause: SessionIdleStatus.Pause) -> String {
        switch pause {
        case .call: "a call in flight"
        case .revealed: "the person has its window open"
        case .handoff: "a request_human handoff is open"
        case .question: "a question waits for the person"
        }
    }

    // MARK: Formatting

    private static func processLine(_ process: ProcessStatus) -> String {
        "pid \(process.pid) \(process.role) \(process.state), cpu \(seconds(process.cpuSeconds)), footprint \(megabytes(process.footprintMb))"
    }

    private static func megabytes(_ value: Double) -> String { String(format: "%.1f MB", value) }

    private static func seconds(_ value: Double) -> String { String(format: "%.1f s", value) }
}
