import AppKit
import Foundation
import MCPTools
import OffstageEngine
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The person's question when the local network fence refuses a public page's navigation to a local address (ofs-e3o), in
/// hidden product tabs, asked through `LocalNavigationPersonApproval` over an in-memory `PersonApprovals`: no menu, no
/// notification and no window; the test answers as the menu would (`PersonApprovals.answer`).
///
/// As in `LocalNetworkFenceTests`, no test may reach a real local address or resolve a `.local` name: the engine runs with
/// a test's targets, where `localhost` stands in for a device on the LAN and a fixture page on `127.0.0.1` for a public
/// page. `[::1]` and `127.0.0.2` to `127.0.0.5` count as local too, as other hosts: every navigation to them is refused and
/// none is allowed, so nothing connects to them. No window is made and no system event is posted.
@MainActor
@Suite("Local navigation question (ofs-e3o)", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct LocalNavigationQuestionTests {
    init() { _ = NSApplication.shared }

    static let targets = LocalNetworkRules.Targets.testing(extra: [
        .init(name: "test: localhost", host: "localhost"),
        .init(name: "test: ::1", host: "\\[::1\\]"),
        .init(name: "test: 127.0.0.2", host: "127\\.0\\.0\\.2"),
        .init(name: "test: 127.0.0.3", host: "127\\.0\\.0\\.3"),
        .init(name: "test: 127.0.0.4", host: "127\\.0\\.0\\.4"),
        .init(name: "test: 127.0.0.5", host: "127\\.0\\.0\\.5"),
    ])

    nonisolated static let claudeSession = "claude-local-question"

    @MainActor
    final class Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer
        let approvals: PersonApprovals
        let paused: PauseFlag

        @MainActor
        static func make(timeLimit: Duration = PersonApprovals.defaultTimeLimit) async throws -> Rig {
            FixtureServer.inlinePages.withLock { $0["lan-page"] = LocalNetworkFenceTests.page }
            let approvals = PersonApprovals(timeLimit: timeLimit)
            let paused = PauseFlag()
            let asker = LocalNavigationPersonApproval(approver: approvals, session: { LocalNavigationQuestionTests.claudeSession },
                                                      isPaused: { paused.isOn })
            let engine = WebKitEngine()
            engine.localNetwork = LocalNavigationQuestionTests.targets
            engine.localNavigationQuestions = { _ in asker }
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            return Rig(engine: engine, session: session, tab: tab, approvals: approvals, paused: paused,
                       server: try await FixtureServer.start(serving: try LocalNetworkFenceTests.fixtureDirectory()))
        }

        private init(engine: WebKitEngine, session: SessionID, tab: TabID, approvals: PersonApprovals, paused: PauseFlag,
                     server: FixtureServer) {
            self.engine = engine
            self.session = session
            self.tab = tab
            self.approvals = approvals
            self.paused = paused
            self.server = server
        }

        func stop() {
            approvals.endSession(LocalNavigationQuestionTests.claudeSession)
            server.stop()
        }

        /// The fixture page on 127.0.0.1 (public under the test's targets).
        func publicPage(_ route: String = "page") -> URL {
            URL(string: "http://127.0.0.1:\(server.port)/lan-page?route=\(route)")!
        }

        /// A page on a local host of the test's targets, on the fixture server's port.
        func localAddress(_ route: String, host: String = "localhost") -> String {
            "http://\(host):\(server.port)/lan-page?route=\(route)"
        }

        @MainActor
        func load(_ url: URL, in tab: TabID? = nil) async throws {
            _ = try await engine.navigate(tab ?? self.tab, to: .url(url), timeout: .seconds(15))
        }

        @MainActor
        func view(_ tab: TabID? = nil) throws -> WKWebView { try engine.webView(of: tab ?? self.tab) }

        /// The page's own script sets `location.href`, then the test waits for what follows.
        @MainActor
        func pageNavigates(to address: String, in tab: TabID? = nil) async throws {
            _ = try await view(tab).callAsyncJavaScript("location.href = address", arguments: ["address": address], in: nil, contentWorld: .page)
            try await Task.sleep(for: .milliseconds(1500))
        }

        /// How many requests with `route` reached the server.
        func arrivals(_ route: String) -> Int {
            server.served.filter { URLComponents(string: $0.target)?.queryItems?.contains { $0.name == "route" && $0.value == route } == true }.count
        }

        /// How many requests for the root address reached the server: what an allow opens. No page of the tests asks for it.
        func rootArrivals() -> Int {
            server.served.filter { $0.target == "/" }.count
        }

        /// The root address of a local host of the test's targets on the fixture server's port: what an allow opens.
        func localRoot(host: String = "localhost") -> String {
            "http://\(host):\(server.port)/"
        }

        /// The page opens a confirm, which the tab holds until it is answered, and the test waits until it is held. The
        /// confirm comes a moment after the script's reply: WebKit answers a call only once the page runs again, and a held
        /// confirm pauses the page until the dialog's hold limit.
        @MainActor
        func holdConfirm() async throws {
            _ = try await view().callAsyncJavaScript("setTimeout(() => confirm('fx-hold'), 300)", arguments: [:], in: nil, contentWorld: .page)
            let deadline = ContinuousClock.now + .seconds(5)
            while try await engine.openDialogs(in: tab).isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(try await !engine.openDialogs(in: tab).isEmpty, "the page's confirm was not held")
        }

        /// Starts an action carrying a secret that stays in flight until the returned fill is released: `perform` counts it
        /// from its start and awaits the tab's hook before it sends anything. Its ref is of no read (none is held), so once
        /// released it fails before it sends anything.
        @MainActor
        func holdSecretFill() async throws -> HeldFill {
            let webKitTab = try engine.tab(tab)
            let held = HeldFill()
            webKitTab.secretActionHook = {
                held.entered = true
                while !held.released { try? await Task.sleep(for: .milliseconds(20)) }
            }
            let engine = self.engine, tab = self.tab
            held.task = Task { @MainActor in
                _ = try? await engine.perform(.fill(.ref("9999"), text: "fx-secret", replacing: true), sensitivity: .carriesSecret,
                                              in: tab, timeout: .seconds(5))
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while !held.entered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(held.entered && webKitTab.secretFills.inFlight == 1, "the secret fill did not start")
            return held
        }

        /// Lets a held fill end, and waits until it has.
        @MainActor
        func release(_ held: HeldFill) async throws {
            held.released = true
            await held.task?.value
            let webKitTab = try engine.tab(tab)
            webKitTab.secretActionHook = nil
            #expect(webKitTab.secretFills.inFlight == 0)
        }

        /// The questions waiting, once `count` of them are (or 5 s pass).
        func questions(count: Int) async -> [PendingApproval] {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while clock.now < deadline, approvals.pending().count != count { try? await Task.sleep(for: .milliseconds(20)) }
            return approvals.pending()
        }

        /// Waits until the tab's address has `host` (or 10 s pass).
        @MainActor
        func waitForHost(_ host: String, in tab: TabID? = nil) async throws -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(10)
            while clock.now < deadline {
                if try view(tab).url?.host() == host, try view(tab).isLoading == false { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        /// The notices queued since the last take, split into refusals and answers.
        @MainActor
        func notices() async throws -> (refusals: [LocalNavigationRefusal], answers: [LocalNavigationAnswer]) {
            let events = try await engine.takePageNotices(in: session).events
            return (events.compactMap { if case .localNavigationRefused(let refusal) = $0 { refusal } else { nil } },
                    events.compactMap { if case .localNavigationAnswered(let answer) = $0 { answer } else { nil } })
        }
    }

    @Test("a refusal queues one question naming the page's site and the local host; a second refusal for that host joins it",
          .runLimit(.minutes(1)))
    func oneQuestion() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.publicPage())
        _ = try await rig.notices()

        try await rig.pageNavigates(to: rig.localAddress("first"))
        let asked = await rig.questions(count: 1)
        let question = try #require(asked.first)
        #expect(asked.count == 1)
        #expect(question.request.session == Self.claudeSession)
        #expect(question.request.kind == LocalNavigationPersonApproval.kind)
        #expect(question.request.site == "127.0.0.1" && question.request.destinationHost == "localhost",
                "the page's site and the host only, never the path or query")
        #expect(question.request.prompt == "Let 127.0.0.1 open localhost on your local network?")
        #expect(question.request.choices == [.allowOnce, .allowForSession, .deny])
        #expect(!(question.request.prompt + (question.request.detail ?? "")).contains("route="))

        try await rig.pageNavigates(to: rig.localAddress("second"))
        #expect(await rig.questions(count: 2).map(\.id) == [question.id], "the second refusal for the host asked again")
        #expect(rig.arrivals("first") == 0 && rig.arrivals("second") == 0)
        #expect(try rig.view().url == rig.publicPage())
        let notices = try await rig.notices()
        #expect(notices.refusals == [LocalNavigationRefusal(tab: rig.tab, kinds: [.script], count: 2, waitsOnPerson: true)], "\(notices)")
        #expect(notices.answers.isEmpty)
        rig.approvals.answer(question.id, with: .deny)
    }

    @Test("Allow Once opens the host's root address once in the tab as Offstage's own navigation, never the page's path or query, and the next reply says so; the next refusal asks again",
          .runLimit(.minutes(1)))
    func allowOnce() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.publicPage())
        try await rig.pageNavigates(to: rig.localAddress("allow-once"))
        let question = try #require(await rig.questions(count: 1).first)
        _ = try await rig.notices()
        #expect(rig.approvals.answer(question.id, with: .allowOnce))
        #expect(try await rig.waitForHost("localhost"), "the allowed address did not open")
        #expect(rig.rootArrivals() == 1)
        #expect(rig.arrivals("allow-once") == 0, "the page's path and query were sent, which the question never showed")
        #expect(try rig.view().url?.absoluteString == rig.localRoot(), "the host's root address")
        let notices = try await rig.notices()
        #expect(notices.answers == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .opened(forSession: false))], "\(notices)")
        #expect(rig.approvals.pending().isEmpty)

        // Allow Once is not remembered: the same host from a public page asks again.
        try await rig.load(rig.publicPage("again"))
        try await rig.pageNavigates(to: rig.localAddress("allow-once-again"))
        let again = try #require(await rig.questions(count: 1).first)
        #expect(again.id != question.id)
        #expect(rig.arrivals("allow-once-again") == 0 && rig.rootArrivals() == 1)
        rig.approvals.answer(again.id, with: .deny)
    }

    @Test("Allow for This Session lets the session's next navigations to that host through without a question, in any tab; another host still asks",
          .runLimit(.minutes(1)))
    func allowForSession() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.publicPage())
        try await rig.pageNavigates(to: rig.localAddress("session-1"))
        let question = try #require(await rig.questions(count: 1).first)
        rig.approvals.answer(question.id, with: .allowForSession)
        #expect(try await rig.waitForHost("localhost"))
        #expect(rig.rootArrivals() == 1 && rig.arrivals("session-1") == 0)
        #expect(try await rig.notices().answers
            == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .opened(forSession: true))])

        try await rig.load(rig.publicPage("public-again"))
        try await rig.pageNavigates(to: rig.localAddress("session-2"))
        #expect(rig.arrivals("session-2") == 1, "the allowed host was refused")
        #expect(rig.approvals.pending().isEmpty)
        #expect(try await rig.notices().refusals.isEmpty)

        // Another tab of the session: the same host goes through there too.
        let other = try await rig.engine.openTab(in: rig.session)
        try await rig.load(rig.publicPage("other-tab"), in: other)
        try await rig.pageNavigates(to: rig.localAddress("session-3"), in: other)
        #expect(rig.arrivals("session-3") == 1)

        // A frame stays refused, as the rule list would block its load anyway: the reply says so, and nobody is asked again.
        try await rig.load(rig.publicPage("framing"))
        _ = try await rig.notices()
        _ = try await rig.view().callAsyncJavaScript(
            "const frame = document.createElement('iframe'); frame.src = address; document.body.append(frame)",
            arguments: ["address": rig.localAddress("session-frame")], in: nil, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(rig.arrivals("session-frame") == 0)
        #expect(try await rig.notices().refusals == [LocalNavigationRefusal(tab: rig.tab, kinds: [.frame])])
        #expect(rig.approvals.pending().isEmpty)

        // Another host still asks.
        try await rig.load(rig.publicPage("public-third"))
        try await rig.pageNavigates(to: rig.localAddress("other-host", host: "[::1]"))
        let another = try #require(await rig.questions(count: 1).first)
        #expect(another.request.destinationHost == "[::1]")
        #expect(rig.arrivals("other-host") == 0)
        rig.approvals.answer(another.id, with: .deny)
    }

    @Test("Deny keeps the refusal and the next reply says so; the same page's retry stays a plain refusal, another page asks again",
          .runLimit(.minutes(1)))
    func deny() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.publicPage())
        try await rig.pageNavigates(to: rig.localAddress("deny-1"))
        let question = try #require(await rig.questions(count: 1).first)
        _ = try await rig.notices()
        rig.approvals.answer(question.id, with: .deny)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try rig.view().url == rig.publicPage())
        #expect(rig.arrivals("deny-1") == 0)
        #expect(try await rig.notices().answers == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .denied)])

        try await rig.pageNavigates(to: rig.localAddress("deny-2"))
        #expect(rig.approvals.pending().isEmpty, "the denied page asked again")
        let retry = try await rig.notices()
        #expect(retry.refusals == [LocalNavigationRefusal(tab: rig.tab, kinds: [.script])], "\(retry)")

        try await rig.load(rig.publicPage("another-page"))
        try await rig.pageNavigates(to: rig.localAddress("deny-3"))
        let again = try #require(await rig.questions(count: 1).first)
        rig.approvals.answer(again.id, with: .deny)
        #expect(rig.arrivals("deny-2") == 0 && rig.arrivals("deny-3") == 0)
    }

    @Test("a navigation away or the tab's close withdraws the question (off the menu, and the next reply says so); the session's end ends it",
          .runLimit(.minutes(1)))
    func withdrawn() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.publicPage())
        try await rig.pageNavigates(to: rig.localAddress("away"))
        let first = try #require(await rig.questions(count: 1).first)
        _ = try await rig.notices()
        try await rig.load(rig.publicPage("elsewhere"))
        #expect(await rig.questions(count: 0).isEmpty, "the question stayed in the menu")
        #expect(!rig.approvals.answer(first.id, with: .allowOnce), "a withdrawn question could still be answered")
        #expect(try await rig.notices().answers == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .withdrawn(.leftPage))])
        #expect(rig.arrivals("away") == 0)

        // The same page loaded again (a reload) keeps its question.
        try await rig.pageNavigates(to: rig.localAddress("reloaded"))
        let kept = try #require(await rig.questions(count: 1).first)
        _ = try await rig.engine.navigate(rig.tab, to: .reload, timeout: .seconds(15))
        #expect(rig.approvals.pending().map(\.id) == [kept.id], "a reload of the page that asked withdrew its question")

        try await rig.engine.closeTab(rig.tab)
        #expect(await rig.questions(count: 0).isEmpty)
        #expect(try await rig.notices().answers.contains(LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .withdrawn(.tabClosed))))

        // The Claude session ends while a question waits: it goes, and nothing opens.
        let tab = try await rig.engine.openTab(in: rig.session)
        try await rig.load(rig.publicPage("last"), in: tab)
        try await rig.pageNavigates(to: rig.localAddress("session-end"), in: tab)
        #expect(await rig.questions(count: 1).count == 1)
        rig.approvals.endSession(Self.claudeSession)
        #expect(await rig.questions(count: 0).isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try rig.view(tab).url == rig.publicPage("last"))
        #expect(rig.arrivals("session-end") == 0)
        #expect(try await rig.notices().answers.isEmpty, "a question the session's end ended has no reply to carry it")
    }

    @Test("nobody answers in time: the refusal stands, the next reply says so, and the page's retry stays a plain refusal",
          .runLimit(.minutes(1)))
    func timedOut() async throws {
        let rig = try await Rig.make(timeLimit: .seconds(1))
        defer { rig.stop() }
        try await rig.load(rig.publicPage())
        try await rig.pageNavigates(to: rig.localAddress("unanswered"))
        #expect(await rig.questions(count: 0).isEmpty, "the time limit did not end the question")
        try await Task.sleep(for: .milliseconds(200))
        let notices = try await rig.notices()
        #expect(notices.refusals == [LocalNavigationRefusal(tab: rig.tab, kinds: [.script], waitsOnPerson: true)], "no question was asked")
        #expect(notices.answers == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .timedOut)])
        try await rig.pageNavigates(to: rig.localAddress("unanswered-2"))
        #expect(rig.approvals.pending().isEmpty)
        #expect(rig.arrivals("unanswered") == 0 && rig.arrivals("unanswered-2") == 0)
    }

    @Test("while every session is paused nothing is asked and an allowed host does not pass; a pause ends a waiting question",
          .runLimit(.minutes(1)))
    func paused() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.publicPage())
        try await rig.pageNavigates(to: rig.localAddress("before-pause"))
        let question = try #require(await rig.questions(count: 1).first)
        _ = try await rig.notices()
        rig.paused.isOn = true
        rig.approvals.pauseBegan()
        #expect(await rig.questions(count: 0).isEmpty)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await rig.notices().answers == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .paused)])
        #expect(!rig.approvals.answer(question.id, with: .allowOnce))

        try await rig.pageNavigates(to: rig.localAddress("while-paused"))
        #expect(rig.approvals.pending().isEmpty, "a question was asked while paused")
        #expect(try await rig.notices().refusals == [LocalNavigationRefusal(tab: rig.tab, kinds: [.script])])

        // A host allowed for the session earlier does not pass while paused.
        rig.approvals.allowForSession("local-navigation:localhost", in: Self.claudeSession)
        try await rig.pageNavigates(to: rig.localAddress("allowed-while-paused"))
        #expect(rig.arrivals("allowed-while-paused") == 0)
        rig.paused.isOn = false
        try await rig.pageNavigates(to: rig.localAddress("allowed-after-pause"))
        #expect(rig.arrivals("allowed-after-pause") == 1, "the host allowed for the session did not pass after the pause")
    }

    @Test("in the person's session window the refusal's notice says the question is in the window, also for a tab the open window does not show",
          .runLimit(.minutes(1)))
    func sessionWindow() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.publicPage())
        _ = try await rig.notices()
        let session = try rig.engine.session(rig.session)
        session.isShownToPerson = { _ in true }
        session.isWindowShownToPerson = { _ in true }
        try await rig.pageNavigates(to: rig.localAddress("shown"))
        let question = try #require(await rig.questions(count: 1).first)
        let shown = try await rig.notices()
        #expect(shown.refusals == [LocalNavigationRefusal(tab: rig.tab, kinds: [.script], whileRevealed: true, waitsOnPerson: true,
                                                          askedInSessionWindow: true)])
        rig.approvals.answer(question.id, with: .deny)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await rig.notices().answers
            == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .denied, inSessionWindow: true)])

        // The window is open but does not show this tab: the question is in the window's sidebar all the same, which carries
        // every question of the session, and no notification is posted meanwhile.
        session.isShownToPerson = { _ in false }
        try await rig.pageNavigates(to: rig.localAddress("window-elsewhere", host: "[::1]"))
        let elsewhere = try #require(await rig.questions(count: 1).first)
        #expect(try await rig.notices().refusals
            == [LocalNavigationRefusal(tab: rig.tab, kinds: [.script], waitsOnPerson: true, askedInSessionWindow: true)])
        rig.approvals.answer(elsewhere.id, with: .deny)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await rig.notices().answers
            == [LocalNavigationAnswer(tab: rig.tab, host: "[::1]", outcome: .denied, inSessionWindow: true)])

        // The window closed: the menu asks.
        session.isWindowShownToPerson = { _ in false }
        try await rig.pageNavigates(to: rig.localAddress("window-closed", host: "127.0.0.2"))
        let closed = try #require(await rig.questions(count: 1).first)
        #expect(try await rig.notices().refusals == [LocalNavigationRefusal(tab: rig.tab, kinds: [.script], waitsOnPerson: true)])
        rig.approvals.answer(closed.id, with: .deny)
    }

    @Test("a page asks at most 3 questions, however they end: once the person denies them, further hosts from that page stay plain refusals until the tab loads another page",
          .runLimit(.minutes(1)))
    func pageLimit() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        try await rig.load(rig.publicPage("probe"))
        _ = try await rig.notices()
        // Four hosts from one page: three questions wait, the fourth refusal is a plain one.
        for host in ["localhost", "[::1]", "127.0.0.2", "127.0.0.3"] {
            _ = try await rig.view().callAsyncJavaScript("location.href = address", arguments: ["address": rig.localAddress("probe-host", host: host)],
                                                         in: nil, contentWorld: .page)
            try await Task.sleep(for: .milliseconds(400))
        }
        let waiting = await rig.questions(count: WebKitSession.maximumLocalQuestionsPerPage)
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.approvals.pending().count == WebKitSession.maximumLocalQuestionsPerPage)
        #expect(Set(waiting.compactMap(\.request.destinationHost)) == ["localhost", "[::1]", "127.0.0.2"])
        #expect(try await rig.notices().refusals.map(\.count) == [4])

        // The person denies all three: that frees no room, so three more hosts from the same page ask nobody.
        for pending in waiting { rig.approvals.answer(pending.id, with: .deny) }
        #expect(await rig.questions(count: 0).isEmpty)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await rig.notices().answers.map(\.outcome) == [.denied, .denied, .denied])
        for host in ["127.0.0.3", "127.0.0.4", "127.0.0.5"] {
            _ = try await rig.view().callAsyncJavaScript("location.href = address", arguments: ["address": rig.localAddress("probe-more", host: host)],
                                                         in: nil, contentWorld: .page)
            try await Task.sleep(for: .milliseconds(400))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.approvals.pending().isEmpty, "the page asked past its limit once its questions were answered")
        #expect(try await rig.notices().refusals == [LocalNavigationRefusal(tab: rig.tab, kinds: [.script], count: 3)])

        // A reload of the same page keeps its count; another page asks again.
        _ = try await rig.engine.navigate(rig.tab, to: .reload, timeout: .seconds(15))
        try await rig.pageNavigates(to: rig.localAddress("after-reload", host: "127.0.0.4"))
        #expect(rig.approvals.pending().isEmpty, "a reload gave the page more questions")
        try await rig.load(rig.publicPage("another-page"))
        try await rig.pageNavigates(to: rig.localAddress("another-page", host: "127.0.0.4"))
        let again = try #require(await rig.questions(count: 1).first)
        #expect(again.request.destinationHost == "127.0.0.4")
        rig.approvals.answer(again.id, with: .deny)
        #expect(rig.arrivals("probe-host") == 0 && rig.arrivals("probe-more") == 0 && rig.rootArrivals() == 0)
    }

    @Test("an allowed address waits while a secret fill types into the page that asked and opens once it ends; a fill that outlasts the wait withdraws the question, and an Allow for This Session still holds",
          .runLimit(.minutes(1)))
    func secretFillFirst() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        let session = try rig.engine.session(rig.session)
        try await rig.load(rig.publicPage())
        try await rig.pageNavigates(to: rig.localAddress("fill"))
        let question = try #require(await rig.questions(count: 1).first)
        _ = try await rig.notices()
        let fill = try await rig.holdSecretFill()
        rig.approvals.answer(question.id, with: .allowOnce)
        try await Task.sleep(for: .milliseconds(1000))
        #expect(rig.rootArrivals() == 0, "the allowed address opened while a secret fill typed into the page that asked")
        #expect(try rig.view().url == rig.publicPage())
        #expect(try await rig.notices().answers.isEmpty)
        try await rig.release(fill)
        #expect(try await rig.waitForHost("localhost"), "the allowed address did not open once the fill ended")
        #expect(rig.rootArrivals() == 1)
        #expect(try await rig.notices().answers == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .opened(forSession: false))])

        // A fill that outlasts the wait: the question is withdrawn and nothing opens, even after the fill ends.
        session.localQuestionOpenWait = .milliseconds(500)
        try await rig.load(rig.publicPage("fill-kept"))
        try await rig.pageNavigates(to: rig.localAddress("fill-kept"))
        let kept = try #require(await rig.questions(count: 1).first)
        _ = try await rig.notices()
        let long = try await rig.holdSecretFill()
        rig.approvals.answer(kept.id, with: .allowForSession)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(try await rig.notices().answers
            == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .withdrawn(.secretFill, forSession: true))])
        try await rig.release(long)
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.rootArrivals() == 1, "a withdrawn address opened")
        #expect(try rig.view().url == rig.publicPage("fill-kept"))
        // Allow for This Session holds all the same, as the reply said.
        try await rig.pageNavigates(to: rig.localAddress("after-withdrawal"))
        #expect(rig.arrivals("after-withdrawal") == 1)
    }

    @Test("an allowed address waits, as the navigate tool does, for a hosting switch moving the tab and for a dialog holding the page; a dialog that outlasts the wait withdraws the question",
          .runLimit(.minutes(1)))
    func waitsLikeNavigate() async throws {
        let rig = try await Rig.make()
        defer { rig.stop() }
        let session = try rig.engine.session(rig.session)
        try await rig.load(rig.publicPage())
        try await rig.pageNavigates(to: rig.localAddress("moving"))
        let moving = try #require(await rig.questions(count: 1).first)
        _ = try await rig.notices()
        session.hostingSwitches.startMoving([rig.tab])
        rig.approvals.answer(moving.id, with: .allowOnce)
        try await Task.sleep(for: .milliseconds(800))
        #expect(rig.rootArrivals() == 0, "the allowed address opened while a hosting switch moved the tab")
        session.hostingSwitches.finishMoving([rig.tab])
        #expect(try await rig.waitForHost("localhost"))
        #expect(rig.rootArrivals() == 1)
        #expect(try await rig.notices().answers == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .opened(forSession: false))])

        // A confirm the page holds: the address waits until it is answered.
        try await rig.load(rig.publicPage("dialog"))
        try await rig.pageNavigates(to: rig.localAddress("dialog"))
        let held = try #require(await rig.questions(count: 1).first)
        _ = try await rig.notices()
        try await rig.holdConfirm()
        rig.approvals.answer(held.id, with: .allowOnce)
        try await Task.sleep(for: .milliseconds(800))
        #expect(rig.rootArrivals() == 1, "the allowed address opened under a held confirm")
        #expect(try await rig.notices().answers.isEmpty)
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        #expect(try await rig.waitForHost("localhost"))
        #expect(rig.rootArrivals() == 2)
        #expect(try await rig.notices().answers == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .opened(forSession: false))])

        // A confirm that outlasts the wait: the question is withdrawn, and nothing opens once it is answered.
        session.localQuestionOpenWait = .milliseconds(500)
        try await rig.load(rig.publicPage("dialog-kept"))
        try await rig.pageNavigates(to: rig.localAddress("dialog-kept"))
        let kept = try #require(await rig.questions(count: 1).first)
        _ = try await rig.notices()
        try await rig.holdConfirm()
        rig.approvals.answer(kept.id, with: .allowOnce)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(try await rig.notices().answers == [LocalNavigationAnswer(tab: rig.tab, host: "localhost", outcome: .withdrawn(.dialog))])
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        try await Task.sleep(for: .milliseconds(300))
        #expect(rig.rootArrivals() == 2, "a withdrawn address opened")
        #expect(try rig.view().url == rig.publicPage("dialog-kept"))
    }
}

/// An action carrying a secret that a test holds in flight (`Rig.holdSecretFill`).
@MainActor
final class HeldFill {
    var entered = false
    var released = false
    var task: Task<Void, Never>?
}

/// Whether every session is paused, as the tests' askers read it.
final class PauseFlag: Sendable {
    private let state = Mutex(false)
    var isOn: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}
