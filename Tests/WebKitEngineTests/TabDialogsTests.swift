import AppKit
import Foundation
import OffstageEngine
import Testing
import WebKit
@testable import WebKitEngine

/// The dialog state machine on its own, with recorded completion handlers in place of WebKit's: every
/// handler is called exactly once on every path (ofs-vhe.17). No web view, no window.
@MainActor
@Suite("Tab dialogs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct TabDialogsTests {
    /// Stands in for the session.
    final class Reporter: TabPolicyReporting {
        var notices: [PageNotice] = []
        var held: [PageDialog] = []
        var lastID = 0
        func record(_ notice: PageNotice) { notices.append(notice) }
        func dialogHeld(_ dialog: PageDialog) { held.append(dialog) }
        func newDialogID() -> Int {
            lastID += 1
            return lastID
        }
    }

    /// Records what each completion handler received, and how often.
    final class Calls {
        var confirms: [Bool] = []
        var prompts: [String?] = []
        var alerts = 0
    }

    @MainActor
    private struct Rig {
        let reporter = Reporter()
        let calls = Calls()
        let events = EventLog()
        let dialogs: TabDialogs
        let tab = TabID("tab-under-test")

        init(holdLimit: Duration = .seconds(600)) {
            let events = self.events
            dialogs = TabDialogs(tab: tab, holdLimit: holdLimit, reporter: reporter, emit: { events.all.append($0) })
        }

        func confirm(_ message: String = "sure?", mainFrame: Bool = true) {
            let calls = calls
            dialogs.receive(.confirm, message: message, frame: .init(origin: "http://127.0.0.1:1", isMainFrame: mainFrame),
                            reply: .confirm { calls.confirms.append($0) })
        }

        func prompt(_ message: String = "name?", defaultText: String? = "fx-default") {
            let calls = calls
            dialogs.receive(.prompt, message: message, defaultText: defaultText, frame: .init(origin: nil, isMainFrame: true),
                            reply: .prompt(defaultText: defaultText) { calls.prompts.append($0) })
        }

        func alert(_ message: String = "saved") {
            let calls = calls
            dialogs.receive(.alert, message: message, frame: .init(origin: "http://127.0.0.1:1", isMainFrame: true),
                            reply: .alert { calls.alerts += 1 })
        }
    }

    final class EventLog: @unchecked Sendable { var all: [EngineEvent] = [] }

    @Test("an alert is accepted at once and reported, never held")
    func alertAccepted() {
        let rig = Rig()
        rig.alert("fx-saved")
        #expect(rig.calls.alerts == 1)
        #expect(rig.dialogs.openDialogs.isEmpty)
        #expect(rig.reporter.held.isEmpty)
        guard case .dialogClosed(let dialog, .acceptedAlert)? = rig.reporter.notices.first else {
            Issue.record("no alert notice: \(rig.reporter.notices)")
            return
        }
        #expect(dialog.message == "fx-saved" && dialog.kind == .alert && dialog.origin == "http://127.0.0.1:1")
        #expect(rig.events.all.count == 2, "dialogOpened then dialogClosed")
    }

    @Test("a confirm is held until answered, and answered exactly once")
    func confirmHeldThenAnswered() {
        let rig = Rig()
        rig.confirm("fx-delete?", mainFrame: false)
        #expect(rig.calls.confirms.isEmpty)
        #expect(rig.dialogs.openDialogs.map(\.message) == ["fx-delete?"])
        #expect(rig.dialogs.openDialogs.first?.isMainFrame == false)
        #expect(rig.reporter.held.count == 1)

        let answered = rig.dialogs.answer(.accept())
        #expect(answered?.message == "fx-delete?")
        #expect(rig.calls.confirms == [true])
        #expect(rig.dialogs.answer(.dismiss) == nil, "nothing left to answer")
        rig.dialogs.dismissAll(because: .tabClosed)
        #expect(rig.calls.confirms == [true], "no second call on any later path")
        #expect(rig.reporter.notices.isEmpty, "an answer the agent gave is not repeated as a notice")
    }

    @Test("a prompt sends the given text, the default, an empty string, or null")
    func promptAnswers() {
        let rig = Rig()
        rig.prompt()
        _ = rig.dialogs.answer(.accept(promptText: "typed"))
        rig.prompt()
        _ = rig.dialogs.answer(.accept())
        rig.prompt(defaultText: nil)
        _ = rig.dialogs.answer(.accept())
        rig.prompt()
        _ = rig.dialogs.answer(.dismiss)
        #expect(rig.calls.prompts == ["typed", "fx-default", "", nil])
        #expect(rig.dialogs.openDialogs.isEmpty)
    }

    @Test("acceptDialogs answers a confirm at once but holds a prompt; scopes nest and end")
    func preAnswers() {
        let rig = Rig()
        let outer = rig.dialogs.beginPreAnswer(.acceptDialogs)
        rig.confirm()
        #expect(rig.calls.confirms == [true])
        #expect(rig.dialogs.openDialogs.isEmpty)
        guard case .dialogClosed(_, .answeredInAdvance(.accept(nil)))? = rig.reporter.notices.last else {
            Issue.record("no answered-in-advance notice: \(rig.reporter.notices)")
            return
        }
        rig.prompt()
        #expect(rig.dialogs.openDialogs.map(\.kind) == [.prompt], "acceptDialogs does not cover prompts")
        _ = rig.dialogs.answer(.dismiss)

        let inner = rig.dialogs.beginPreAnswer(DialogPreAnswer(confirm: .dismiss, prompt: .accept(promptText: "x")))
        rig.confirm()
        rig.prompt()
        #expect(rig.calls.confirms == [true, false], "the innermost scope wins")
        #expect(rig.calls.prompts == [nil, "x"])
        rig.dialogs.endPreAnswer(inner)
        rig.confirm()
        #expect(rig.calls.confirms == [true, false, true], "the outer scope is back")
        rig.dialogs.endPreAnswer(outer)
        rig.confirm()
        #expect(rig.dialogs.openDialogs.count == 1, "with no scope a confirm is held")
        rig.dialogs.dismissAll(because: .tabClosed)
        #expect(rig.calls.confirms == [true, false, true, false])
    }

    @Test("a second dialog while one is held queues behind it; answers take the oldest")
    func secondDialogQueues() {
        let rig = Rig()
        rig.confirm("first")
        rig.prompt("second")
        #expect(rig.dialogs.openDialogs.map(\.message) == ["first", "second"])
        #expect(rig.dialogs.openDialogs[0].id < rig.dialogs.openDialogs[1].id)
        #expect(rig.dialogs.answer(.accept())?.message == "first")
        #expect(rig.dialogs.openDialogs.map(\.message) == ["second"])
        #expect(rig.dialogs.answer(.accept(promptText: "two"))?.message == "second")
        #expect(rig.calls.confirms == [true] && rig.calls.prompts == ["two"])
    }

    @Test("dialog ids count per session: tabs of one session share the count, another session starts at 1")
    func idsPerSession() {
        let session = Reporter()
        let other = Reporter()
        let first = TabDialogs(tab: TabID("a"), reporter: session, emit: { _ in })
        let second = TabDialogs(tab: TabID("b"), reporter: session, emit: { _ in })
        let elsewhere = TabDialogs(tab: TabID("c"), reporter: other, emit: { _ in })
        for dialogs in [first, second, first, elsewhere] {
            dialogs.receive(.alert, message: "m", frame: .init(origin: nil, isMainFrame: true), reply: .alert {})
        }
        let ids = session.notices.compactMap { notice -> Int? in
            guard case .dialogClosed(let dialog, _) = notice else { return nil }
            return dialog.id
        }
        #expect(ids == [1, 2, 3])
        guard case .dialogClosed(let dialog, _)? = other.notices.first else {
            Issue.record("no notice in the other session")
            return
        }
        #expect(dialog.id == 1, "another session's activity leaves no gap")
    }

    @Test("an unanswered dialog is dismissed after the hold limit, once")
    func timeout() async throws {
        let rig = Rig(holdLimit: .milliseconds(150))
        rig.confirm("fx-wait")
        rig.prompt("fx-wait-too")
        try await Task.sleep(for: .milliseconds(600))
        #expect(rig.calls.confirms == [false] && rig.calls.prompts == [nil])
        #expect(rig.dialogs.openDialogs.isEmpty)
        #expect(rig.dialogs.answer(.accept()) == nil)
        let reasons = rig.reporter.notices.compactMap { notice -> DialogDismissal? in
            guard case .dialogClosed(_, .dismissed(let reason)) = notice else { return nil }
            return reason
        }
        #expect(reasons == [.timedOut, .timedOut])
    }

    @Test("an answered dialog's timer does nothing later")
    func answerCancelsTimer() async throws {
        let rig = Rig(holdLimit: .milliseconds(100))
        rig.confirm()
        _ = rig.dialogs.answer(.accept())
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.calls.confirms == [true])
        #expect(rig.reporter.notices.isEmpty)
    }

    @Test("closing, unloading and a process end each dismiss every held dialog once, with the reason", arguments: DialogDismissal.allCases)
    func dismissals(reason: DialogDismissal) async throws {
        let rig = Rig(holdLimit: .milliseconds(150))
        rig.confirm()
        rig.prompt()
        rig.dialogs.dismissAll(because: reason)
        rig.dialogs.dismissAll(because: reason)
        try await Task.sleep(for: .milliseconds(400))
        #expect(rig.calls.confirms == [false] && rig.calls.prompts == [nil])
        let reasons = rig.reporter.notices.compactMap { notice -> DialogDismissal? in
            guard case .dialogClosed(_, .dismissed(let reason)) = notice else { return nil }
            return reason
        }
        #expect(reasons == [reason, reason], "and no timeout afterward")
    }

    @Test("releasing the tab without dismissing still calls every held handler once, with Cancel")
    func releaseAnswers() async throws {
        let calls = Calls()
        do {
            let dialogs = TabDialogs(tab: TabID("released"), holdLimit: .milliseconds(200), reporter: nil, emit: { _ in })
            dialogs.receive(.confirm, message: "m", frame: .init(origin: nil, isMainFrame: true), reply: .confirm { calls.confirms.append($0) })
            dialogs.receive(.prompt, message: "m", frame: .init(origin: nil, isMainFrame: true), reply: .prompt(defaultText: nil) { calls.prompts.append($0) })
            #expect(calls.confirms.isEmpty)
        }
        try await Task.sleep(for: .milliseconds(400))
        #expect(calls.confirms == [false])
        #expect(calls.prompts == [nil])
    }

    @Test("a reply sends once, however often it is asked")
    func replyOnce() {
        var received: [Bool] = []
        let reply = TabDialogs.Reply.confirm { received.append($0) }
        #expect(reply.send(.accept()))
        #expect(!reply.send(.dismiss))
        #expect(reply.isSent)
        #expect(received == [true])
    }

    // MARK: Permissions

    @Test("camera, microphone and location are always denied, never prompted", arguments: PermissionKind.allCases)
    func permissionDecision(kind: PermissionKind) {
        #expect(PermissionPolicy.decision(for: kind) == .deny)
    }

    /// WebKit refuses speech recognition (exposed as `webkitSpeechRecognition`) before any system
    /// prompt when the app's Info.plist has no microphone or speech recognition usage string and TCC
    /// has not decided yet (`SpeechRecognitionPermissionManager`, `computeMicrophoneAccess`). The app
    /// bundle must keep it that way; camera and location strings are refused for the same reason.
    @Test("the app bundle declares no camera, microphone, speech recognition or location usage string")
    func noCaptureUsageStrings() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appending(path: "scripts/bundle.zsh"), encoding: .utf8)
        #expect(script.contains("write_info_plist()"), "the Info.plist is no longer written by bundle.zsh; move this check")
        for key in ["NSCameraUsageDescription", "NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription",
                    "NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription"] {
            #expect(!script.contains(key), "\(key) removes a barrier between a page and a system prompt")
        }
    }

    @Test("media capture types map to the kinds the reply names")
    func captureKinds() {
        #expect(PermissionPolicy.kind(of: .camera) == .camera)
        #expect(PermissionPolicy.kind(of: .microphone) == .microphone)
        #expect(PermissionPolicy.kind(of: .cameraAndMicrophone) == .cameraAndMicrophone)
    }

    /// The media-capture decision tested in isolation: no test calls getUserMedia, because WebKit asks
    /// the system for camera access before it asks this delegate (docs/architecture.md, "Page policies").
    @Test("the delegate's refusal denies, emits an event and queues a notice")
    func delegateRefusal() {
        _ = NSApplication.shared
        let reporter = SessionStandIn()
        let events = EventLog()
        let tab = TabID("tab-perm")
        let dialogs = TabDialogs(tab: tab, reporter: reporter, emit: { _ in })
        let delegate = TabUIDelegate(tab: tab, lifecycle: reporter, dialogs: dialogs, emit: { events.all.append($0) })
        var decisions: [WKPermissionDecision] = []
        delegate.refuse(.cameraAndMicrophone, origin: "https://cam.example", isMainFrame: false) { decisions.append($0) }
        #expect(decisions == [.deny])
        let refusal = PermissionRefusal(tab: tab, kind: .cameraAndMicrophone, origin: "https://cam.example", isMainFrame: false)
        #expect(reporter.notices == [.permissionRefused(refusal)])
        #expect(events.all == [.permissionRefused(tab, refusal)])
    }

    @Test("the UI delegate answers every dialog and permission callback itself")
    func delegateResponds() {
        _ = NSApplication.shared
        let dialogs = TabDialogs(tab: TabID("t"), reporter: nil, emit: { _ in })
        let delegate = TabUIDelegate(tab: TabID("t"), lifecycle: nil, dialogs: dialogs, emit: { _ in })
        for selector in [
            "webView:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:",
            "webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:",
            "webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:",
            "webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:",
            "webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:",
            "webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:",
        ] {
            #expect(delegate.responds(to: Selector(selector)), "\(selector)")
        }
    }

    /// The file chooser's holding tested in isolation: no test clicks a real file input here (docs/architecture.md, "Script
    /// input route", native pickers); `NativeSurfaceTests` does, on real pages.
    @Test("the delegate holds a file chooser for the agent, one at a time, and every end answers WebKit's handler once")
    func fileChooserHolding() {
        _ = NSApplication.shared
        let reporter = SessionStandIn()
        let tab = TabID("tab-files")
        let delegate = TabUIDelegate(tab: tab, lifecycle: reporter, dialogs: TabDialogs(tab: tab, reporter: reporter, emit: { _ in }),
                                     emit: { _ in })
        let webView = WKWebView(frame: .zero)
        var answers: [[URL]?] = []
        let request = FileChooserRequest(allowsMultipleSelection: true, acceptedTypes: ["image/png"])
        delegate.answerFileChooser(request, for: webView, frame: TabDialogs.Frame(origin: "https://files.test", isMainFrame: false)) { answers.append($0) }
        #expect(answers.isEmpty, "held: the page waits")
        let held = delegate.fileChoosers.openChoosers
        #expect(held.count == 1 && held[0].request == request && held[0].origin == "https://files.test" && !held[0].isMainFrame && held[0].tab == tab)
        #expect(delegate.openFileChoosers == 0, "no panel is open")

        // A newer chooser replaces the older: the page sees Cancel on it, and the reply is told.
        delegate.answerFileChooser(FileChooserRequest(), for: webView, frame: nil) { answers.append($0) }
        #expect(answers.count == 1 && answers[0] == nil && delegate.refusedFileChoosers == 1)
        #expect(reporter.notices == [.fileChooserDismissed(held[0], .replaced)])
        #expect(delegate.fileChoosers.openChoosers.count == 1)

        // The agent's answer gives the page its files, once.
        let file = URL(fileURLWithPath: "/private/tmp/offstage-chooser-fixture.txt")
        let answered = delegate.fileChoosers.answer([file])
        #expect(answered?.request == FileChooserRequest() && answers.count == 2 && answers[1] == [file])
        #expect(delegate.fileChoosers.answer([file]) == nil, "nothing is held now")
        #expect(delegate.refusedFileChoosers == 1, "an answered chooser is not canceled")

        // No files cancels it for the agent, with no notice: the agent asked.
        delegate.answerFileChooser(FileChooserRequest(), for: webView, frame: nil) { answers.append($0) }
        #expect(delegate.fileChoosers.answer([]) != nil && answers.count == 3 && answers[2] == nil)
        #expect(delegate.refusedFileChoosers == 2 && reporter.notices.count == 1)
    }

    @Test("a held file chooser ends by the time limit, with Cancel for the page and a notice")
    func fileChooserTimeLimit() async throws {
        let reporter = SessionStandIn()
        let tab = TabID("tab-timeout")
        let choosers = TabFileChoosers(tab: tab, holdLimit: .milliseconds(50), reporter: reporter)
        var answers: [[URL]?] = []
        let held = choosers.receive(FileChooserRequest(), frame: nil, reply: TabFileChoosers.Reply { answers.append($0) })
        try await Task.sleep(for: .milliseconds(400))
        #expect(answers.count == 1 && answers[0] == nil && choosers.openChoosers.isEmpty)
        #expect(reporter.notices == [.fileChooserDismissed(held, .timedOut)])
    }

    @Test("a held file chooser released without an answer still answers WebKit's handler, once")
    func fileChooserReleased() {
        var answers: [[URL]?] = []
        var choosers: TabFileChoosers? = TabFileChoosers(tab: TabID("t"), reporter: nil)
        choosers?.receive(FileChooserRequest(), frame: nil, reply: TabFileChoosers.Reply { answers.append($0) })
        choosers = nil
        #expect(answers.count == 1 && answers[0] == nil)
    }

    @Test("origins are written scheme://host[:port], and an opaque one is nil")
    func originText() {
        #expect(TabUIDelegate.originText(scheme: "http", host: "127.0.0.1", port: 8080) == "http://127.0.0.1:8080")
        #expect(TabUIDelegate.originText(scheme: "https", host: "example.com", port: 0) == "https://example.com")
        #expect(TabUIDelegate.originText(scheme: "", host: "", port: 0) == nil)
    }

    /// A session stand-in for the delegate test: lifecycle plus reporting.
    final class SessionStandIn: TabLifecycleHandling {
        var notices: [PageNotice] = []
        func record(_ notice: PageNotice) { notices.append(notice) }
        func dialogHeld(_ dialog: PageDialog) {}
        func newDialogID() -> Int { 1 }
        func tab(_ opener: TabID, wantsPopupWith configuration: WKWebViewConfiguration) -> WKWebView? { nil }
        func tabWindowDidClose(_ tab: TabID) {}
    }
}
