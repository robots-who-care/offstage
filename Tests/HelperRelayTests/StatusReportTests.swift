import Foundation
import RelayWire
import Testing

@testable import HelperRelay

private func sampleReport(windows: [WindowStatus]? = nil) -> StatusReport {
    let process = ProcessStatus(pid: 4567, role: "web-content", state: "suspended", cpuSeconds: 1.25, footprintMb: 85.5, responsiblePid: 100)
    let browser = SessionStatus.Browser(
        hosting: "hidden", timeInState: TimeInState(hidden: 12, live: 0, suspended: 3, unloaded: 1.5), processes: [process],
        footprintMb: 85.5, isAudioMuted: true, audioMuteMethod: "page-mute", beepsSuppressed: 0)
    let session = SessionStatus(
        claudeSessionId: "abc", projectDirectory: "/work", state: "attached", helperPid: 77, isHelperAlive: true, profile: "default",
        toolCalls: ["navigate": 2, "read": 3], tabs: [.init(id: "t1", url: "https://example.com/", title: "Example")],
        browser: browser, browserProblem: nil)
    let app = AppStatus(
        pid: 100, version: "0.1", iconState: "waiting", iconReasons: [],
        counters: ["activations": 0, "frontmost_changes": 2, "own_windows_on_display": 0, "active_outside_injection": 0, "alert_beeps_suppressed": 0],
        suppression: ["menus": 1, "popovers": 0, "refused_child_windows": 0, "alert_beeps": 0],
        footprint: FootprintStatus(hostMb: 50, totalFootprintMb: 140, responsibleProcesses: [.init(pid: 4567, name: "WebContent", footprintMb: 85.5)]),
        sharedProcesses: [.init(pid: 4568, role: "networking", state: "foreground", cpuSeconds: 0.5, footprintMb: 4.5, responsiblePid: 100)],
        windows: windows)
    return StatusReport(app: app, connections: 1, refusals: 0, sessions: [session])
}

@Suite("Status report")
struct StatusReportTests {
    @Test("the report survives a JSON round trip and uses snake_case keys")
    func roundTrip() throws {
        let report = sampleReport()
        let json = report.jsonString()
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        for key in ["total_footprint_mb", "icon_state", "time_in_state", "claude_session_id", "tool_calls_total", "responsible_pid", "shared_processes"] {
            #expect(json.contains("\"\(key)\""), "missing \(key)")
        }
        #expect(json.contains("\"frontmost_changes\":2"), "counter keys are left alone")
    }

    @Test("a process's WebKit suspended total round-trips as suspended_seconds and is left out when absent (ofs-3jg.1)")
    func suspendedSeconds() throws {
        var report = sampleReport()
        report.sessions[0].browser?.processes[0].suspendedSeconds = 93.5
        let json = report.jsonString()
        #expect(json.contains("\"suspended_seconds\":93.5"))
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)

        let without = sampleReport().jsonString()
        #expect(!without.contains("suspended_seconds"), "a process with no suspended total must not invent the key")
        #expect(try StatusJSON.decode(StatusReport.self, from: without).sessions[0].browser?.processes[0].suspendedSeconds == nil)
    }

    @Test("launch_ms round-trips when present")
    func launchMillisecondsPresent() throws {
        var report = sampleReport()
        report.app.launchMs = 812.5
        let json = report.jsonString()
        #expect(json.contains("\"launch_ms\":812.5"))
        #expect(try StatusJSON.decode(StatusReport.self, from: json).app.launchMs == 812.5)
    }

    @Test("is_active round-trips with the app's reading, the listing says it, and an app that predates it leaves both out (ofs-4k2)")
    func isActive() throws {
        for value in [false, true] {
            var report = sampleReport()
            report.app.isActive = value
            let json = report.jsonString()
            #expect(json.contains("\"is_active\":\(value)"))
            #expect(try StatusJSON.decode(StatusReport.self, from: json).app.isActive == value)
            #expect(StatusRenderer.render(report).contains("\nApp active: \(value ? "yes" : "no")\n"))
        }
        let older = sampleReport()
        #expect(!older.jsonString().contains("is_active") && !StatusRenderer.render(older).contains("App active"))
        #expect(try StatusJSON.decode(StatusReport.self, from: older.jsonString()).app.isActive == nil)
    }

    @Test("launch_ms is omitted when absent and decodes to nil")
    func launchMillisecondsAbsent() throws {
        let report = sampleReport()
        #expect(report.app.launchMs == nil)
        let json = report.jsonString()
        #expect(!json.contains("launch_ms"), "a report run that never listened must not invent the key")
        #expect(try StatusJSON.decode(StatusReport.self, from: json).app.launchMs == nil)
    }

    @Test("the session name and the status menu's rows round-trip under snake_case keys, and the listing shows the name")
    func sessionNameAndMenuRows() throws {
        var report = sampleReport()
        report.sessions[0].sessionName = "Docs research"
        report.app.menuSessions = [
            MenuSessionStatus(title: "Docs research", subtitle: "Example", badge: "idle", toolTip: "work · abc · default"),
            MenuSessionStatus(title: "notes · 0b2d44 · default", subtitle: nil, badge: "detached", toolTip: nil),
        ]
        let json = report.jsonString()
        for key in ["session_name", "menu_sessions", "tool_tip"] { #expect(json.contains("\"\(key)\""), "missing \(key)") }
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains("  name: Docs research"))

        let unnamed = sampleReport().jsonString()
        #expect(!unnamed.contains("session_name") && !unnamed.contains("menu_sessions"), "absent facts are left out, not invented")
    }

    @Test("a session's read-only switch round-trips as read_only, shows in the listing with its layers, and is left out when off (ofs-5uz.32)")
    func readOnly() throws {
        var report = sampleReport()
        report.sessions[0].readOnly = SessionStatus.ReadOnly(
            since: Date(timeIntervalSince1970: 1_797_508_800), turnedOnBy: "agent",
            layers: ["navigation-policy", "rule-list", "page-wrapper"],
            missingLayers: [.init(layer: "feature-flags", reason: "network.write-apis-off is unavailable")])
        let json = report.jsonString()
        for key in ["read_only", "turned_on_by", "missing_layers"] { #expect(json.contains("\"\(key)\""), "missing \(key)") }
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains(
            "  read-only: on (turned on by agent, layers: navigation-policy, rule-list, page-wrapper); missing: feature-flags (network.write-apis-off is unavailable)"))

        report.sessions[0].readOnly = SessionStatus.ReadOnly(since: Date(timeIntervalSince1970: 0), turnedOnBy: "profile", layers: nil, missingLayers: nil)
        #expect(StatusRenderer.render(report).contains("  read-only: on (turned on by profile, layers when its browser opens)"))

        let off = sampleReport()
        #expect(!off.jsonString().contains("read_only") && !StatusRenderer.render(off).contains("read-only"))
    }

    @Test("why a session keeps no saved logins round-trips as saved_logins_off, shows in the listing, and is left out when it keeps them (ofs-5mq.3)")
    func savedLoginsOff() throws {
        var report = sampleReport()
        report.sessions[0].savedLogins = false
        report.sessions[0].savedLoginsOff = "agent"
        let json = report.jsonString()
        #expect(json.contains(#""saved_logins_off":"agent""#))
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains("  saved logins: none (the agent asked)"))
        report.sessions[0].savedLoginsOff = "profile"
        #expect(StatusRenderer.render(report).contains("  saved logins: none (the profile's savedLogins setting is off)"))
        report.sessions[0].savedLoginsOff = "settings"
        #expect(StatusRenderer.render(report).contains("  saved logins: none (Offstage's settings can't be read)"))

        let kept = sampleReport()
        #expect(!kept.jsonString().contains("saved_logins_off") && !StatusRenderer.render(kept).contains("saved logins: none"))
    }

    @Test("a pending offer of a moved folder's saved logins round-trips as saved_logins_offers, shows in the listing, and is left out when none (ofs-bkw, ofs-507)")
    func savedLoginsOffers() throws {
        var report = sampleReport()
        report.sessions[0].savedLoginsOffers = [SavedLoginsOfferStatus(folder: "site", profile: "site~3f9a2c1d5e6b")]
        report.app.menuSessions = [MenuSessionStatus(title: "site · 9f3c1a · site~0a1b2c3d4e5f", subtitle: nil, badge: "idle", toolTip: nil)]
        let json = report.jsonString()
        #expect(json.contains(#""saved_logins_offers":[{"folder":"site","profile":"site~3f9a2c1d5e6b"}]"#))
        #expect(!json.contains("login_offers"), "the status menu's rows carry no offer: it left the menu")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains(
            "  saved logins offer: from site (site~3f9a2c1d5e6b), waiting for the person in Offstage's Settings"))
        // An app that predates the move still decodes: the rows' old key is ignored.
        let old = #"{"badge":"idle","title":"site","tool_tip":null,"login_offers":[{"choices":["Carry Over"],"folder":"site","profile":"p"}]}"#
        #expect(try StatusJSON.decode(MenuSessionStatus.self, from: old).title == "site")

        let none = sampleReport()
        #expect(!none.jsonString().contains("saved_logins_offers") && !StatusRenderer.render(none).contains("saved logins offer"))
    }

    @Test("the credential provider's state round-trips, shows in the listing, and is left out when absent")
    func credentials() throws {
        var report = sampleReport()
        report.app.credentials = CredentialStatus(provider: "1password", state: "needs_approval", detail: "no approval yet")
        let json = report.jsonString()
        #expect(json.contains(#""credentials":{"#))
        #expect(json.contains(#""state":"needs_approval""#))
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains("Credentials: 1password needs_approval (no approval yet)"))
        report.app.credentials = CredentialStatus(provider: "1password", state: "ready", detail: nil)
        #expect(StatusRenderer.render(report).contains("Credentials: 1password ready\n") || StatusRenderer.render(report).hasSuffix("Credentials: 1password ready"))
        #expect(!sampleReport().jsonString().contains("credentials"), "an app without a provider reports none")
        #expect(!StatusRenderer.render(sampleReport()).contains("Credentials:"))
    }

    @Test("the pause of every session round-trips under snake_case keys, shows in the listing, and is left out when absent (ofs-ml8.13)")
    func pause() throws {
        var report = sampleReport()
        report.app.pause = PauseStatus(paused: true, refusedCalls: 5, refusedSincePaused: 3, refusedByTool: ["click": 2, "navigate": 3])
        let json = report.jsonString()
        #expect(json.contains(#""pause":{"paused":true,"refused_by_tool":{"click":2,"navigate":3},"refused_calls":5,"refused_since_paused":3}"#),
                "\(json)")
        #expect(!json.contains("changed"), "status leaves the dev hook's changed out")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains("Pause: agents paused from the menu bar icon, 3 call(s) refused since; 5 call(s) refused since launch"))
        report.app.pause = PauseStatus(paused: false, refusedCalls: 5, refusedSincePaused: 0, refusedByTool: ["click": 2, "navigate": 3])
        #expect(StatusRenderer.render(report).contains("Pause: off; 5 call(s) refused since launch"))
        #expect(!sampleReport().jsonString().contains("pause"), "an app that predates the pause reports none")
        #expect(!StatusRenderer.render(sampleReport()).contains("Pause:"))
    }

    @Test("the reveals round-trip under snake_case keys, show in the listing, and are left out when absent (ofs-925)")
    func reveal() throws {
        var report = sampleReport()
        report.app.reveal = RevealStatus(shown: 1, refusedCalls: 4, refusedByTool: ["click": 3, "fill": 1], personPastes: 2)
        report.app.menuSessions = [MenuSessionStatus(title: "Docs research", subtitle: nil, badge: "shown", toolTip: nil, shown: true),
                                   MenuSessionStatus(title: "notes", subtitle: nil, badge: "idle", toolTip: nil)]
        let json = report.jsonString()
        #expect(json.contains(#""reveal":{"cut_short_pastes":0,"person_pastes":2,"refused_by_tool":{"click":3,"fill":1},"refused_calls":4,"refused_paste_commands":0,"shown":1}"#),
                "\(json)")
        #expect(json.contains(#""shown":true"#), "the shown row says so")
        #expect(json.components(separatedBy: #""shown":"#).count == 3, "only the shown row and the app-level count carry it")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains("Reveal: 1 session(s) shown; 4 call(s) refused since launch; 2 paste(s) lent"))
        report.app.reveal = RevealStatus(shown: 0, refusedCalls: 4, refusedByTool: [:], personPastes: 2, refusedPasteCommands: 1, cutShortPastes: 1)
        #expect(StatusRenderer.render(report).contains("Reveal: 0 session(s) shown; 4 call(s) refused since launch; 2 paste(s) lent, 1 cut short; 1 paste command(s) refused into other views"))
        #expect(!sampleReport().jsonString().contains("reveal"), "an app that predates the reveal reports none")
        #expect(!StatusRenderer.render(sampleReport()).contains("Reveal:"))
    }

    @Test("a menu row's questions round-trip with their text and answers, and are left out when there are none (ofs-ml8.8)")
    func approvals() throws {
        var report = sampleReport()
        report.app.menuSessions = [
            MenuSessionStatus(title: "Docs research", subtitle: nil, badge: "needs you", toolTip: nil, approvals: [MenuApprovalStatus(
                prompt: "Use the login \u{201C}Docs\u{201D} on https://docs.example?", detail: "An agent wants to sign in with it.",
                choices: ["Allow for This Session", "Deny"])]),
            MenuSessionStatus(title: "notes", subtitle: nil, badge: "idle", toolTip: nil),
        ]
        let json = report.jsonString()
        #expect(json.contains(#""approvals":[{"choices":["Allow for This Session","Deny"],"detail":"An agent wants to sign in with it.","prompt":"Use the login"#), "\(json)")
        #expect(json.components(separatedBy: #""approvals":"#).count == 2, "only the row with a question carries them")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(!sampleReport().jsonString().contains("approvals"))
    }

    @Test("a question's answers also come as ids that do not depend on the menu's language, left out by an app that predates them (ofs-aoz)")
    func approvalChoiceIDs() throws {
        let status = MenuApprovalStatus(prompt: "Sign in?", detail: nil, choices: ["Autoriser une fois", "Refuser"], choiceIDs: ["allow_once", "deny"])
        let json = StatusJSON.string(from: status)
        #expect(json.contains(#""choice_ids":["allow_once","deny"]"#) && json.contains(#""choices":["Autoriser une fois","Refuser"]"#), "\(json)")
        #expect(try StatusJSON.decode(MenuApprovalStatus.self, from: json) == status)
        let old = #"{"choices":["Allow Once","Deny"],"prompt":"Sign in?"}"#
        #expect(try StatusJSON.decode(MenuApprovalStatus.self, from: old).choiceIDs == nil)
        #expect(!StatusJSON.string(from: MenuApprovalStatus(prompt: "p", detail: nil, choices: [])).contains("choice_ids"))
    }

    @Test("the redesigned menu's fields round-trip under snake_case keys and are left out when absent (ofs-l9d)")
    func menuRedesignFields() throws {
        var report = sampleReport()
        report.app.menuSessions = [
            MenuSessionStatus(title: "shop", subtitle: "Sign in", badge: "needs you", toolTip: "shop · 9f3c1a · shop", approvals: [MenuApprovalStatus(
                prompt: "Sign in to login.example.net with the agent's passkey?", detail: "A page asks. It comes from a frame of a inside b.",
                choices: ["Allow Once", "Deny"], frameLine: "It comes from a frame of a inside b.")],
                claudeSessionID: "9f3c1a7e-0000", menuSubtitle: "Needs you · Sign in to login.example.net with the agent's passkey?"),
        ]
        report.app.statusItem = StatusItemStatus(mode: "auto", shown: true, realShown: true, realReasons: [], menuDrawing: "cards")
        let json = report.jsonString()
        #expect(json.contains(#""claude_session_id":"9f3c1a7e-0000""#), "\(json)")
        #expect(json.contains(#""menu_subtitle":"Needs you · Sign in"#), "\(json)")
        #expect(json.contains(#""frame_line":"It comes from a frame of a inside b.""#), "\(json)")
        #expect(json.contains(#""menu_drawing":"cards""#), "\(json)")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        let old = #"{"badge":"idle","title":"shop","tool_tip":null}"#
        let decoded = try StatusJSON.decode(MenuSessionStatus.self, from: old)
        #expect(decoded.claudeSessionID == nil && decoded.menuSubtitle == nil, "an app that predates them reports none")
        #expect(!StatusJSON.string(from: StatusItemStatus(mode: "auto", shown: true, realShown: true, realReasons: [])).contains("menu_drawing"))
    }

    @Test("the status item reports how many sessions wait on a decision and the person's last answer in the menu (ofs-ly1)")
    func menuFlowFields() throws {
        var report = sampleReport()
        report.app.statusItem = StatusItemStatus(
            mode: "auto", shown: true, realShown: true, realReasons: [], menuDrawing: "cards", waitingSessions: 2,
            lastSwap: MenuSwapStatus(route: "in_place", from: "card", next: "question", motion: "drop", waitingSessions: 2))
        let json = report.jsonString()
        #expect(json.contains(#""waiting_sessions":2"#), "\(json)")
        #expect(json.contains(#""last_swap":{"from":"card","motion":"drop","next":"question","route":"in_place","waiting_sessions":2}"#), "\(json)")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        let bare = StatusJSON.string(from: StatusItemStatus(mode: "auto", shown: true, realShown: true, realReasons: []))
        #expect(!bare.contains("waiting_sessions") && !bare.contains("last_swap"), "left out without a status item's menu")
    }

    @Test("the status item's presence and dev switch round-trip under snake_case keys, show in the listing, and are left out when absent (ofs-wfs)")
    func statusItem() throws {
        var report = sampleReport()
        report.app.statusItem = StatusItemStatus(mode: "hidden", shown: false, realShown: true, realReasons: [])
        let json = report.jsonString()
        #expect(json.contains(#""status_item":{"mode":"hidden","real_reasons":[],"real_shown":true,"shown":false}"#), "\(json)")
        #expect(!json.contains("changed"), "status leaves the dev hook's changed out")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains(
            "Status item: counted as hidden by the dev switch (hidden), so a reopen shows the fallback window; the app's own reading: shown"))
        report.app.statusItem = StatusItemStatus(mode: "auto", shown: true, realShown: true, realReasons: [])
        #expect(StatusRenderer.render(report).contains("Status item: shown, so a reopen opens the menu"))
        report.app.statusItem = StatusItemStatus(mode: "auto", shown: false, realShown: false, realReasons: ["one", "two"])
        #expect(StatusRenderer.render(report).contains("Status item: hidden (one; two), so a reopen shows the fallback window"))
        let answer = StatusItemStatus(mode: "auto", shown: true, realShown: true, realReasons: [], changed: true)
        #expect(StatusJSON.string(from: answer) == #"{"changed":true,"mode":"auto","real_reasons":[],"real_shown":true,"shown":true}"#)
        #expect(!sampleReport().jsonString().contains("status_item"), "an app that predates the switch reports none")
        #expect(!StatusRenderer.render(sampleReport()).contains("Status item:"))
    }

    @Test("the agent's passkeys round-trip as counts per site, show in the listing, and are left out when absent (ofs-0y0.19)")
    func passkeys() throws {
        #expect(!sampleReport().jsonString().contains("passkeys"), "an app that predates the store reports none")
        #expect(!StatusRenderer.render(sampleReport()).contains("Passkeys:"))
        var report = sampleReport()
        report.app.passkeys = PasskeyStatus(total: 3, sites: [.init(site: "a.test", profile: nil, passkeys: 1),
                                                             .init(site: "example.com", profile: "work", passkeys: 2)])
        let json = report.jsonString()
        #expect(json.contains(#""passkeys":{"sites":[{"passkeys":1,"site":"a.test"},{"passkeys":2,"profile":"work","site":"example.com"}],"total":3}"#),
                "\(json)")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains("Passkeys: 3 stored: a.test 1, example.com 2 (work)"))
        report.app.passkeys = PasskeyStatus(total: 0, sites: [])
        #expect(StatusRenderer.render(report).contains("Passkeys: none stored"))
        report.app.passkeys = PasskeyStatus(total: 0, sites: [], problem: "the Keychain is locked")
        #expect(StatusRenderer.render(report).contains("Passkeys: not listed (the Keychain is locked)"))
        #expect(report.jsonString().contains(#""problem":"the Keychain is locked""#))
    }

    @Test("the notifications round-trip under snake_case keys, show in the listing, and are left out when absent (ofs-ml8.5)")
    func notifications() throws {
        #expect(!sampleReport().jsonString().contains("notifications"), "an app that predates them reports none")
        #expect(!StatusRenderer.render(sampleReport()).contains("Notifications:"))
        var report = sampleReport()
        report.app.notifications = NotificationsStatus(
            authorization: "not_determined", authorizationRequested: false, posting: "off_for_tests",
            waits: [.init(id: "offstage.approval.2", session: "abc", kind: "login_approval", title: "Wi-Fi check",
                          body: "Waiting for your approval to use a saved login", state: "withheld_for_tests")],
            began: 1, posted: 0, withdrawn: 0, withheldForTests: 1, clicks: 1,
            lastClick: .init(id: "offstage.approval.2", session: "abc", response: "status_menu", rehearsal: true, personSpan: true,
                             firstRowSession: "abc"))
        let json = report.jsonString()
        #expect(json.contains(#""notifications":{"authorization":"not_determined","authorization_requested":false,"began":1,"clicks":1,"#
            + #""last_click":{"first_row_session":"abc","id":"offstage.approval.2","person_span":true,"rehearsal":true,"response":"status_menu","#
            + #""session":"abc"},"posted":0,"posting":"off_for_tests","waits":[{"body":"Waiting for your approval to use a saved login","#
            + #""id":"offstage.approval.2","kind":"login_approval","session":"abc","state":"withheld_for_tests","title":"Wi-Fi check"}],"#
            + #""withdrawn":0,"withheld_for_tests":1}"#), "\(json)")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains(
            "Notifications: off for a test run, permission not determined; 1 wait(s) on the person now, 0 posted since launch"))
        report.app.notifications?.posting = "on"
        report.app.notifications?.authorization = "authorized"
        report.app.notifications?.authorizationRequested = true
        #expect(StatusRenderer.render(report).contains("Notifications: on, permission authorized, asked this run;"))
        let click = DevNotificationClickAnswer(clicked: false, reason: "no wait on the person has that notification id")
        #expect(StatusJSON.string(from: click) == #"{"clicked":false,"reason":"no wait on the person has that notification id"}"#)
    }

    @Test("a click's Show in Menu and highlight, and the answers chosen in notifications, round-trip under snake_case keys (ofs-ab4, ofs-4hx)")
    func notificationAnswers() throws {
        var report = sampleReport()
        report.app.notifications = NotificationsStatus(
            authorization: "authorized", authorizationRequested: true, posting: "on", waits: [], began: 1, posted: 1, withdrawn: 1,
            withheldForTests: 0, clicks: 1,
            lastClick: .init(id: "offstage.approval.2", session: "abc", response: "status_menu", rehearsal: false, personSpan: true,
                             firstRowSession: "abc", action: "show_in_menu", highlight: "allow_for_session", highlightRoute: "menu_highlight",
                             highlightResult: "applied"),
            answers: 1,
            lastAnswer: .init(id: "offstage.approval.2", session: "abc", choice: "deny", approval: 2, offered: true, rehearsal: false,
                              personSpan: true, answered: true))
        let json = report.jsonString()
        #expect(json.contains(#""answers":1,"#), "\(json)")
        #expect(json.contains(#""last_answer":{"answered":true,"approval":2,"choice":"deny","id":"offstage.approval.2","offered":true,"#
            + #""person_span":true,"rehearsal":false,"session":"abc"}"#), "\(json)")
        #expect(json.contains(#""action":"show_in_menu","first_row_session":"abc","highlight":"allow_for_session","#
            + #""highlight_result":"applied","highlight_route":"menu_highlight","#), "\(json)")
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        // An app that predates the highlight's result reports none; its report still decodes.
        let noResult = json.replacingOccurrences(of: #""highlight_result":"applied","#, with: "")
        #expect(try StatusJSON.decode(StatusReport.self, from: noResult).app.notifications?.lastClick?.highlightResult == nil)
        // An app that predates the answers reports neither; its report still decodes.
        let older = json.replacingOccurrences(of: #""answers":1,"#, with: "")
        #expect(try StatusJSON.decode(StatusReport.self, from: older).app.notifications?.answers == nil)
        let answer = DevNotificationClickAnswer(clicked: true, answer: .init(
            id: "offstage.approval.2", session: "abc", choice: "allow_for_session", approval: 2, offered: true, rehearsal: true,
            personSpan: true, answered: false))
        #expect(StatusJSON.string(from: answer) == #"{"answer":{"answered":false,"approval":2,"choice":"allow_for_session","id":"offstage.approval.2","#
            + #""offered":true,"person_span":true,"rehearsal":true,"session":"abc"},"clicked":true}"#)
    }

    @Test("the listing names the processes, footprints, state times and non-zero counters")
    func rendering() {
        let text = StatusRenderer.render(sampleReport())
        #expect(text.contains("icon waiting"))
        #expect(text.contains("frontmost_changes 2"))
        #expect(text.contains("140.0 MB total, host 50.0 MB"))
        #expect(text.contains("pid 4567 web-content suspended, cpu 1.2 s, footprint 85.5 MB") || text.contains("pid 4567 web-content suspended, cpu 1.3 s, footprint 85.5 MB"))
        #expect(text.contains("time hidden 12.0 s, live 0.0 s, suspended 3.0 s, unloaded 1.5 s"))
        #expect(text.contains("navigate 2, read 3"))
        #expect(text.contains("shared: pid 4568 networking"))
    }

    @Test("automatic hosting switches (ofs-zrb) round-trip as automatic_switches, are omitted when none, and are listed")
    func automaticSwitches() throws {
        #expect(!sampleReport().jsonString().contains("automatic_switches"))
        var report = sampleReport()
        report.sessions[0].browser?.automaticSwitches = [
            .init(tab: "t1", from: "hidden", to: "hidden", method: "replaced", reason: "a script call that timed out still held the page's process awake",
                  willSuspend: true, elapsedMilliseconds: 80),
        ]
        let json = report.jsonString()
        for key in ["automatic_switches", "will_suspend", "elapsed_ms"] { #expect(json.contains("\"\(key)\""), "missing \(key)") }
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        #expect(StatusRenderer.render(report).contains("automatic switch: tab t1 replaced (a script call that timed out still held the page's process awake)"))
    }

    @Test("a dead helper and an error icon are spelled out")
    func problems() {
        var report = sampleReport()
        report.app.iconState = "paused_or_error"
        report.app.iconReasons = ["capability popups.menu-gate is unavailable"]
        report.sessions[0].isHelperAlive = false
        let text = StatusRenderer.render(report)
        #expect(text.contains("icon reason: capability popups.menu-gate is unavailable"))
        #expect(text.contains("helper 77 is gone"))
    }

    @Test("windows are listed only when present")
    func windows() {
        let window = WindowStatus(
            number: 9, windowClass: "HostWindow", isVisible: true, sharingType: "none", collectionBehaviorRaw: 72,
            collectionBehavior: ["transient", "ignoresCycle"], level: 0, frame: [-30000, -30000, 1280, 800])
        #expect(!StatusRenderer.render(sampleReport()).contains("Windows:"))
        let text = StatusRenderer.render(sampleReport(windows: [window]))
        #expect(text.contains("#9 HostWindow visible true, sharing none, collection transient+ignoresCycle (72)"))
        #expect(!text.contains("web views"), "an app that does not count web views says nothing about them")
    }

    @Test("a session window's web views are counted, in the text and as web_views in JSON (ofs-ml8.2)")
    func windowWebViews() throws {
        let window = WindowStatus(
            number: 9, windowClass: "HostWindow", isVisible: true, sharingType: "none", collectionBehaviorRaw: 72,
            collectionBehavior: ["transient", "ignoresCycle"], level: 0, frame: [-30000, -30000, 1280, 800], webViews: 2)
        let text = StatusRenderer.render(sampleReport(windows: [window]))
        #expect(text.contains("level 0, web views 2"))
        let data = try JSONEncoder().encode(window)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["web_views"] as? Int == 2)
        #expect(try JSONDecoder().decode(WindowStatus.self, from: data) == window)
        // A report from an app that predates the count decodes with none.
        var older = object ?? [:]
        older["web_views"] = nil
        let decoded = try JSONDecoder().decode(WindowStatus.self, from: JSONSerialization.data(withJSONObject: older))
        #expect(decoded.webViews == nil)
    }

    @Test("the command line accepts --json and --windows and nothing else")
    func parsing() {
        #expect(StatusCommand.parse([]) == StatusCommand.Options())
        #expect(StatusCommand.parse(["--json", "--windows"]) == StatusCommand.Options(wantsJSON: true, wantsWindows: true))
        #expect(StatusCommand.parse(["--bogus"]) == nil)
    }
}
