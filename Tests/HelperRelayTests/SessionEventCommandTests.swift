import Foundation
import Testing
@testable import HelperRelay

@Suite("offstage-mcp session-event")
struct SessionEventCommandTests {
    @Test("a SessionStart payload becomes an event with the ancestors attached")
    func buildsEvent() throws {
        let payload = Data("""
        {"session_id":"abc","transcript_path":"/t/abc.jsonl","cwd":"/work","hook_event_name":"SessionStart","source":"clear","model":"x"}
        """.utf8)

        let event = try #require(SessionEventCommand.makeEvent(from: payload, ancestorPIDs: [10, 20]))

        #expect(event.sessionID == "abc" && event.source == "clear" && event.currentDirectory == "/work")
        #expect(event.transcriptPath == "/t/abc.jsonl" && event.ancestorPIDs == [10, 20])
    }

    @Test("a payload with no session id, or no JSON, yields no event")
    func rejectsBadPayloads() {
        #expect(SessionEventCommand.makeEvent(from: Data(#"{"source":"clear"}"#.utf8), ancestorPIDs: [1]) == nil)
        #expect(SessionEventCommand.makeEvent(from: Data(#"{"session_id":""}"#.utf8), ancestorPIDs: [1]) == nil)
        #expect(SessionEventCommand.makeEvent(from: Data("not json".utf8), ancestorPIDs: [1]) == nil)
    }

    @Test("ancestry walks parents nearest first and stops at launchd, a missing process or a loop")
    func ancestryWalk() {
        let parents: [Int32: Int32] = [100: 90, 90: 80, 80: 1]
        #expect(ProcessAncestry.ancestors(of: 100, parentOf: { parents[$0] }) == [90, 80])
        #expect(ProcessAncestry.ancestors(of: 5, parentOf: { _ in nil }) == [])
        #expect(ProcessAncestry.ancestors(of: 1, parentOf: { _ in 2 }).count == 1)
    }

    @Test("the real ancestry of this process starts with its parent")
    func realAncestry() {
        #expect(ProcessAncestry.ancestors().first == Int(getppid()))
    }
}

@Suite("offstage-mcp --dev-hosting")
struct DevHostingCommandTests {
    @Test("the wire command carries the mode and this process's Claude session id")
    func buildsCommand() {
        #expect(HelperCommands.hostingCommand(mode: "live", sessionID: "abc-123") == "dev-hosting=live:abc-123")
        #expect(HelperCommands.hostingCommand(mode: "hidden", sessionID: "abc-123") == "dev-hosting=hidden:abc-123")
    }

    @Test("an unknown mode or a missing session id builds nothing, and the command exits 64")
    func refusesBadInput() {
        #expect(HelperCommands.hostingCommand(mode: "sideways", sessionID: "abc") == nil)
        #expect(HelperCommands.hostingCommand(mode: "live", sessionID: nil) == nil)
        #expect(HelperCommands.hostingCommand(mode: "live", sessionID: "") == nil)
        #expect(HelperCommands.hostingForTests("live", environment: [:]) == 64)
    }
}

@Suite("offstage-mcp --dev-input-route")
struct DevInputRouteCommandTests {
    @Test("the wire command carries this process's Claude session id, the route and the symbols as JSON")
    func buildsCommand() {
        #expect(HelperCommands.inputRouteCommand(["nsevent"], sessionID: "abc-123")
                == #"dev-input-route={"missing":[],"route":"nsevent","session":"abc-123"}"#)
        #expect(HelperCommands.inputRouteCommand(["spi", "--missing", "_performInteraction:, _exampleSymbol:"], sessionID: "abc")
                == #"dev-input-route={"missing":["_performInteraction:","_exampleSymbol:"],"route":"spi","session":"abc"}"#)
        #expect(HelperCommands.inputRouteCommand(["auto"], sessionID: "abc")?.contains(#""route":"auto""#) == true)
    }

    @Test("--fault adds the dev faults, before or after --missing (ofs-57v.10)")
    func buildsFaults() {
        #expect(HelperCommands.inputRouteCommand(["spi", "--fault", "whole-text-key-press"], sessionID: "abc")
                == #"dev-input-route={"faults":["whole-text-key-press"],"missing":[],"route":"spi","session":"abc"}"#)
        #expect(HelperCommands.inputRouteCommand(["spi", "--fault", "whole-text-key-press", "--missing", "_x:"], sessionID: "abc")
                == #"dev-input-route={"faults":["whole-text-key-press"],"missing":["_x:"],"route":"spi","session":"abc"}"#)
        #expect(HelperCommands.inputRouteCommand(["spi", "--missing", "_x:", "--fault", "a, b"], sessionID: "abc")
                == #"dev-input-route={"faults":["a","b"],"missing":["_x:"],"route":"spi","session":"abc"}"#)
    }

    @Test("an unknown route, malformed options or a missing session id build nothing, and the command exits 64")
    func refusesBadInput() {
        for arguments in [["js"], ["nsevent", "--missing"], ["nsevent", "--skip", "x"], ["nsevent", "--missing", ","], [],
                          ["spi", "--fault"], ["spi", "--fault", ","], ["spi", "--fault", "a", "--fault", "b"],
                          ["spi", "--missing", "x", "--missing", "y"]] {
            #expect(HelperCommands.inputRouteCommand(arguments, sessionID: "abc") == nil, "\(arguments)")
        }
        #expect(HelperCommands.inputRouteCommand(["nsevent"], sessionID: nil) == nil)
        #expect(HelperCommands.inputRouteCommand(["nsevent"], sessionID: "") == nil)
        #expect(HelperCommands.inputRouteForTests(["nsevent"], environment: [:]) == 64)
    }
}

@Suite("offstage-mcp --dev-credential-provider")
struct DevCredentialProviderCommandTests {
    @Test("the wire command carries the provider's name; the app checks it")
    func buildsCommand() {
        #expect(HelperCommands.credentialProviderCommand(name: "fixture") == "dev-credential-provider=fixture")
        #expect(HelperCommands.credentialProviderCommand(name: "1password") == "dev-credential-provider=1password")
    }

    @Test("an empty name or one with a character no provider name has builds nothing, and the command exits 64")
    func refusesBadInput() {
        for name in ["", "Fixture", "fix ture", "fixture=1password", "a/b", String(repeating: "a", count: 65)] {
            #expect(HelperCommands.credentialProviderCommand(name: name) == nil, "\(name)")
        }
        #expect(HelperCommands.credentialProviderForTests("") == 64)
    }
}

@Suite("offstage-mcp --dev-pause (ofs-ml8.13)")
struct DevPauseCommandTests {
    @Test("on, off and status each become the app's dev-pause command")
    func buildsCommand() {
        #expect(HelperCommands.pauseCommand(state: "on") == "dev-pause=on")
        #expect(HelperCommands.pauseCommand(state: "off") == "dev-pause=off")
        #expect(HelperCommands.pauseCommand(state: "status") == "dev-pause=status")
    }

    @Test("anything else builds nothing, and the command exits 64 without asking the app")
    func refusesBadInput() {
        for state in ["", "On", "true", "pause", "on=off", "status "] {
            #expect(HelperCommands.pauseCommand(state: state) == nil, "\(state)")
        }
        #expect(HelperCommands.pauseForTests("resume") == 64)
    }
}

@Suite("offstage-mcp --dev-approval (ofs-ml8.8, ofs-0y0.19)")
struct DevApprovalFlagTests {
    @Test("list, allow, allow-once and deny each become the app's dev-approval command for this process's Claude session")
    func buildsCommand() {
        #expect(HelperCommands.approvalCommand(action: "list", sessionID: "claude-a") == "dev-approval=list:claude-a")
        #expect(HelperCommands.approvalCommand(action: "allow", sessionID: "claude-a") == "dev-approval=allow:claude-a")
        #expect(HelperCommands.approvalCommand(action: "allow-once", sessionID: "claude-a") == "dev-approval=allow-once:claude-a")
        #expect(HelperCommands.approvalCommand(action: "deny", sessionID: "claude-a") == "dev-approval=deny:claude-a")
    }

    @Test("another action, or no session id, builds nothing, and the command exits 64 without asking the app")
    func refusesBadInput() {
        for action in ["", "Allow", "allow_once", "Allow-Once", "yes", "allow "] {
            #expect(HelperCommands.approvalCommand(action: action, sessionID: "claude-a") == nil, "\(action)")
        }
        #expect(HelperCommands.approvalCommand(action: "allow", sessionID: nil) == nil)
        #expect(HelperCommands.approvalCommand(action: "allow", sessionID: "") == nil)
        #expect(HelperCommands.approvalForTests("allow", environment: [:]) == 64)
        #expect(HelperCommands.approvalForTests("maybe", environment: ["CLAUDE_CODE_SESSION_ID": "claude-a"]) == 64)
    }
}

@Suite("offstage-mcp --dev-status-item (ofs-wfs)")
struct DevStatusItemFlagTests {
    @Test("hidden, auto and status each become the app's dev-status-item command")
    func buildsCommand() {
        #expect(HelperCommands.statusItemCommand(state: "hidden") == "dev-status-item=hidden")
        #expect(HelperCommands.statusItemCommand(state: "auto") == "dev-status-item=auto")
        #expect(HelperCommands.statusItemCommand(state: "status") == "dev-status-item=status")
    }

    @Test("anything else builds nothing, and the command exits 64 without asking the app")
    func refusesBadInput() {
        for state in ["", "Hidden", "shown", "on", "hidden=auto", "auto "] {
            #expect(HelperCommands.statusItemCommand(state: state) == nil, "\(state)")
        }
        #expect(HelperCommands.statusItemForTests("shown") == 64)
    }
}

@Suite("offstage-mcp --dev-store and --dev-end-session")
struct DevSessionCommandTests {
    @Test("the wire commands carry the store (upper case) and this process's Claude session id")
    func buildsCommands() {
        #expect(HelperCommands.storeCommand(store: "0b7c2e4a-5d6f-4a1b-9c3d-2e1f0a9b8c7d", sessionID: "abc-123")
            == "dev-store=0B7C2E4A-5D6F-4A1B-9C3D-2E1F0A9B8C7D:abc-123")
        #expect(HelperCommands.endSessionCommand(sessionID: "abc-123") == "dev-end-session=abc-123")
    }

    @Test("a store that is no UUID or a missing session id builds nothing, and the commands exit 64")
    func refusesBadInput() {
        #expect(HelperCommands.storeCommand(store: "default", sessionID: "abc") == nil)
        #expect(HelperCommands.storeCommand(store: "0b7c2e4a-5d6f-4a1b-9c3d-2e1f0a9b8c7d", sessionID: nil) == nil)
        #expect(HelperCommands.endSessionCommand(sessionID: "") == nil)
        #expect(HelperCommands.storeForTests("0b7c2e4a-5d6f-4a1b-9c3d-2e1f0a9b8c7d", environment: [:]) == 64)
        #expect(HelperCommands.endSessionForTests(environment: [:]) == 64)
    }

    @Test("--dev-forget-profile-store carries this process's Claude session id, and exits 64 without one (ofs-5mq.2)")
    func forgetProfileStore() {
        #expect(HelperCommands.forgetProfileStoreCommand(sessionID: "abc-123") == "dev-forget-profile-store=abc-123")
        #expect(HelperCommands.forgetProfileStoreCommand(sessionID: "") == nil)
        #expect(HelperCommands.forgetProfileStoreCommand(sessionID: nil) == nil)
        #expect(HelperCommands.forgetProfileStoreForTests(environment: [:]) == 64)
    }
}

@Suite("offstage-mcp --dev-spi-disable")
struct DevSPIDisableCommandTests {
    @Test("the wire command carries the names as given, trimmed; a name may hold spaces")
    func buildsCommand() {
        #expect(HelperCommands.spiDisableCommand(names: "-[Example _name:]")
                == "dev-spi-disable=-[Example _name:]")
        #expect(HelperCommands.spiDisableCommand(names: "_a:, _b") == "dev-spi-disable=_a:,_b")
    }

    @Test("no names, an empty name or a newline builds nothing, and the command exits 64 without asking the app")
    func refusesBadInput() {
        for names in ["", ",", "_a,", ",_a", "_a,,_b", "  ", "_a\n_b"] {
            #expect(HelperCommands.spiDisableCommand(names: names) == nil, "\(names)")
        }
        #expect(HelperCommands.spiDisableForTests("") == 64)
    }
}

@Suite("offstage-mcp --dev-quit-reason")
struct DevQuitReasonCommandTests {
    @Test("the wire command carries the reason name as given; the app checks it")
    func buildsCommand() {
        #expect(HelperCommands.quitReasonCommand(reason: "logout") == "dev-quit-reason=logout")
        #expect(HelperCommands.quitReasonCommand(reason: "really-logout:parameter") == "dev-quit-reason=really-logout:parameter")
        #expect(HelperCommands.quitReasonCommand(reason: "none") == "dev-quit-reason=none")
    }

    @Test("an empty name, or one with a character no reason name has, builds nothing and exits 64 without asking the app")
    func refusesBadInput() {
        for reason in ["", "Logout", "log out", "logout=1", "shut\ndown"] {
            #expect(HelperCommands.quitReasonCommand(reason: reason) == nil, "\(reason)")
        }
        #expect(HelperCommands.quitWithReasonForTests("") == 64)
    }
}

@Suite("offstage-mcp --dev-credentials-probe")
struct DevCredentialsProbeCommandTests {
    @Test("the wire command carries the origin and whether to resolve, as JSON; the app checks the origin again")
    func buildsCommand() {
        #expect(HelperCommands.credentialsProbeCommand(origin: "https://example.com", resolve: false)
                == #"dev-credentials-probe={"origin":"https://example.com","resolve":false}"#)
        #expect(HelperCommands.credentialsProbeCommand(origin: "http://127.0.0.1:8080/login", resolve: true)
                == #"dev-credentials-probe={"origin":"http://127.0.0.1:8080/login","resolve":true}"#)
    }

    @Test("anything but an http or https URL with a host, and nothing after its path, builds nothing; the command exits 64")
    func refusesBadInput() {
        for origin in ["", "example.com", "ftp://example.com", "https://", "file:///etc/hosts", "https://example.com/?q=1",
                       "https://example.com/#a", "https://user:pw@example.com", "javascript:alert(1)",
                       "https://" + String(repeating: "a", count: 2048) + ".com"] {
            #expect(HelperCommands.credentialsProbeCommand(origin: origin, resolve: false) == nil, "\(origin)")
        }
        #expect(HelperCommands.credentialsProbeForTests(origin: "example.com", resolve: false) == 64)
    }
}

@Suite("offstage-mcp --dev-notifications and --dev-notification-click (ofs-ml8.5, ofs-ab4)")
struct DevNotificationFlagTests {
    @Test("off, on and status each become the app's dev-notifications command; an id becomes dev-notification-click")
    func buildsCommand() {
        #expect(HelperCommands.notificationsCommand(state: "off") == "dev-notifications=off")
        #expect(HelperCommands.notificationsCommand(state: "on") == "dev-notifications=on")
        #expect(HelperCommands.notificationsCommand(state: "status") == "dev-notifications=status")
        #expect(HelperCommands.notificationClickCommand(id: "offstage.approval.3") == "dev-notification-click=offstage.approval.3")
        #expect(HelperCommands.notificationClickCommand(id: "offstage.handoff.abc123-e2e") == "dev-notification-click=offstage.handoff.abc123-e2e")
    }

    @Test("anything else builds nothing, and the command exits 64 without asking the app")
    func refusesBadInput() {
        for state in ["", "OFF", "yes", "off ", "auto"] {
            #expect(HelperCommands.notificationsCommand(state: state) == nil, "\(state)")
        }
        for id in ["", "a b", "a\nb", "a\u{0007}", String(repeating: "x", count: 301)] {
            #expect(HelperCommands.notificationClickCommand(id: id) == nil, "\(id.debugDescription)")
        }
        #expect(HelperCommands.notificationsForTests("maybe") == 64)
        #expect(HelperCommands.notificationClickForTests("") == 64)
    }

    @Test("--action rehearses an action of the notification's Options; --answer asks for the answer to be given (ofs-ab4)")
    func buildsActionCommand() {
        let id = "offstage.approval.3"
        #expect(HelperCommands.notificationActionCommand(id: id, action: "show-in-menu", answer: false)
            == "dev-notification-action=show-in-menu:rehearse:offstage.approval.3")
        #expect(HelperCommands.notificationActionCommand(id: id, action: "allow", answer: false) == "dev-notification-action=allow:rehearse:offstage.approval.3")
        #expect(HelperCommands.notificationActionCommand(id: id, action: "allow-once", answer: true)
            == "dev-notification-action=allow-once:answer:offstage.approval.3")
        #expect(HelperCommands.notificationActionCommand(id: id, action: "deny", answer: true) == "dev-notification-action=deny:answer:offstage.approval.3")
    }

    @Test("an unknown action, --answer after show-in-menu or a bad id builds nothing, and the command exits 64 without asking the app")
    func refusesBadAction() {
        for action in ["", "Allow", "allow_for_session", "allow_once", "click", "dismiss"] {
            #expect(HelperCommands.notificationActionCommand(id: "offstage.approval.3", action: action, answer: false) == nil, "\(action)")
        }
        #expect(HelperCommands.notificationActionCommand(id: "offstage.approval.3", action: "show-in-menu", answer: true) == nil)
        for id in ["", "a b", "a\nb", String(repeating: "x", count: 301)] {
            #expect(HelperCommands.notificationActionCommand(id: id, action: "deny", answer: true) == nil, "\(id.debugDescription)")
        }
        #expect(HelperCommands.notificationActionForTests("offstage.approval.3", action: "maybe", answer: false) == 64)
        #expect(HelperCommands.notificationActionForTests("offstage.approval.3", action: "show-in-menu", answer: true) == 64)
    }
}

@Suite("offstage-mcp --dev-login-offer (ofs-bkw)")
struct DevLoginOfferFlagTests {
    @Test("list, carry and decline become the app's dev-login-offer command, the candidate before the session id")
    func buildsCommand() {
        #expect(HelperCommands.loginOfferCommand(action: "list", candidate: nil, sessionID: "claude-a") == "dev-login-offer=list::claude-a")
        #expect(HelperCommands.loginOfferCommand(action: "carry", candidate: "site~3f9a2c1d5e6b", sessionID: "id:with:colon")
            == "dev-login-offer=carry:site~3f9a2c1d5e6b:id:with:colon")
        #expect(HelperCommands.loginOfferCommand(action: "decline", candidate: nil, sessionID: "claude-a") == "dev-login-offer=decline::claude-a")
    }

    @Test("another action, a candidate with a colon, white space or control characters, or no session id builds nothing; the command exits 64")
    func refusesBadInput() {
        for action in ["", "accept", "Carry", "carry "] {
            #expect(HelperCommands.loginOfferCommand(action: action, candidate: nil, sessionID: "claude-a") == nil, "\(action)")
        }
        for candidate in ["", "a:b", "a b", "a\u{7}b", String(repeating: "a", count: 81)] {
            #expect(HelperCommands.loginOfferCommand(action: "carry", candidate: candidate, sessionID: "claude-a") == nil, "\(candidate)")
        }
        #expect(HelperCommands.loginOfferCommand(action: "list", candidate: nil, sessionID: nil) == nil)
        #expect(HelperCommands.loginOfferCommand(action: "list", candidate: nil, sessionID: "") == nil)
        #expect(HelperCommands.loginOfferForTests("list", environment: [:]) == 64)
        #expect(HelperCommands.loginOfferForTests("maybe", environment: ["CLAUDE_CODE_SESSION_ID": "claude-a"]) == 64)
    }
}

@Suite("offstage-mcp --dev-handback (ofs-ml8.6)")
struct DevHandBackFlagTests {
    @Test("handed-back, couldnt and status each become the app's dev-handback command for the named Claude session")
    func buildsCommand() {
        #expect(HelperCommands.handBackCommand(session: "claude-a", result: "handed-back") == "dev-handback=handed-back:claude-a")
        #expect(HelperCommands.handBackCommand(session: "claude-a", result: "couldnt") == "dev-handback=couldnt:claude-a")
        #expect(HelperCommands.handBackCommand(session: "claude-a", result: "status") == "dev-handback=status:claude-a")
    }

    @Test("another result, an empty session or a flag in its place builds nothing, and the command exits 64 without asking the app")
    func refusesBadInput() {
        for result in ["", "handed_back", "Couldnt", "couldnt_do_it", "cancel", "timed-out"] {
            #expect(HelperCommands.handBackCommand(session: "claude-a", result: result) == nil, "\(result)")
        }
        #expect(HelperCommands.handBackCommand(session: "", result: "handed-back") == nil)
        #expect(HelperCommands.handBackCommand(session: "--result", result: "couldnt") == nil)
        #expect(HelperCommands.handBackForTests(session: "claude-a", result: "done") == 64)
        #expect(HelperCommands.handBackForTests(session: "") == 64)
    }
}
