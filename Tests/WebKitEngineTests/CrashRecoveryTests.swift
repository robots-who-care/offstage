import AppKit
import Darwin
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// WebContent crash recovery on WebKit (ofs-3jg.13), on the loopback echo server that records each request's `Cookie` header.
/// The test kills (`SIGKILL`) the WebContent process of one tab of its own engine, and only that pid, as the system's memory
/// pressure or a crash would end it: the tab is marked, the next recovery reloads it on the same store with the same tab id,
/// with its history and its persistent cookie, and another session's process is the same pid afterward. Offstage's own endings
/// (tier 2, a hard unload) do not count as crashes.
///
/// Every tab is hidden: nothing is put in a window. A sentinel samples this process's on-screen windows every 10 ms for each
/// whole test and exits the process at the first sighting. The persistent store is the test's own, on a fresh identifier,
/// removed at the end; the cookie is made up.
@MainActor
@Suite("WebContent crash recovery on WebKit", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct CrashRecoveryTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let server: CookieEchoServer
        let crashing: SessionID
        let bystander: SessionID
        let store: UUID
        let sentinel: NativeSurfaceTests.ScreenSentinel

        func pid(_ tab: TabID) throws -> pid_t {
            let pid = try SPIWebView(try engine.webView(of: tab)).webContentProcessIdentifier()
            try #require(pid > 0 && pid != getpid(), "no WebContent process for the tab")
            return pid
        }

        func navigate(_ tab: TabID, _ path: String) async throws {
            _ = try await engine.navigate(tab, to: .url(server.url(path)), timeout: .seconds(15))
        }

        func title(_ tab: TabID) async throws -> String? {
            if case .string(let title) = try await engine.evaluate("return document.title", arguments: [:], in: tab, timeout: .seconds(10)) { return title }
            return nil
        }

        func body(_ tab: TabID) async throws -> String {
            try await engine.read(tab, as: .text, timeout: .seconds(15)).body
        }

        /// Waits until the server has seen a request for `path`.
        func waitForRequest(_ path: String) async throws {
            let start = ContinuousClock.now
            while !server.requests.contains(where: { $0.path == path }), ContinuousClock.now - start < .seconds(10) {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(server.requests.contains { $0.path == path }, "the server never saw \(path): \(server.requests)")
        }

        /// Ends the tab's own WebContent process, the one this test's engine started, and waits for the tab to know.
        func kill9(_ tab: TabID) async throws -> pid_t {
            let pid = try pid(tab)
            #expect(Darwin.kill(pid, SIGKILL) == 0)
            let tab = try engine.tab(tab)
            let start = ContinuousClock.now
            while tab.crash == nil, ContinuousClock.now - start < .seconds(10) { try? await Task.sleep(for: .milliseconds(10)) }
            return pid
        }

        func stop() async {
            #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, "a window on screen")
            #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
            await engine.endSession(crashing)
            await engine.endSession(bystander)
            await CookieStoreFiles.remove(store)
            server.stop()
            #expect(sentinel.samples > 0, "the sentinel never sampled")
            sentinel.stop()
        }
    }

    private func rig(_ label: String) async throws -> Rig {
        try Task.checkCancellation()
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: label)
        let server = try await CookieEchoServer.start()
        let engine = WebKitEngine(spiFeatures: .processWide)
        engine.actionabilityCap = .zero
        let store = UUID()
        do {
            let crashing = try await engine.createSession(SessionOptions(storage: .persistent(profile: store)))
            let bystander = try await engine.createSession(SessionOptions(storage: .ephemeral))
            return Rig(engine: engine, server: server, crashing: crashing, bystander: bystander, store: store, sentinel: sentinel)
        } catch {
            server.stop()
            sentinel.stop()
            throw error
        }
    }

    private static func token() -> String { "crash" + UUID().uuidString.filter(\.isLetter).prefix(6).lowercased() }

    @Test("kill -9 of one tab's WebContent process: the tab is marked and counted, the next recovery reloads it with the same tab id, its history and its persistent cookie, and another session's process and page are untouched",
          .runLimit(.minutes(2)), .runsAlone)
    func killAndRecover() async throws {
        let rig = try await rig("crash-recovery")
        let engine = rig.engine
        let tab = try await engine.openTab(in: rig.crashing)
        let other = try await engine.openTab(in: rig.bystander)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        let token = Self.token()
        try await rig.navigate(tab, "/set-persistent-cookie/\(token)")
        try await rig.navigate(tab, "/page/1")
        try await rig.navigate(tab, "/page/2")
        try await rig.navigate(other, "/page/3")
        let (victimPID, bystanderPID) = (try rig.pid(tab), try rig.pid(other))
        #expect(victimPID != bystanderPID)
        let crashesBefore = WebContentCrashTally.total

        let killed = try await rig.kill9(tab)
        #expect(killed == victimPID)
        let marked = try engine.tab(tab)
        let crash = try #require(marked.crash, "the navigation delegate never reported the process's end")
        #expect(marked.crashCount == 1 && WebContentCrashTally.total == crashesBefore + 1)
        #expect(crash.url == rig.server.url("/page/2"))
        #expect(crash.history?.isEmpty == false, "WebKit kept no history state for the crashed page")
        #expect(try engine.tab(other).crash == nil, "the other session's tab was marked")
        #expect(try await engine.recoverCrashedTabs(in: rig.bystander).tabs.isEmpty, "nothing to recover in the other session")

        rig.server.clearRequests()
        let recovery = try await engine.recoverCrashedTabs(in: rig.crashing)
        #expect(recovery.tabs.map(\.tab) == [tab], "\(recovery)")
        #expect(recovery.tabs.first?.outcome == .history && recovery.tabs.first?.problem == nil, "\(recovery)")
        print("CRASH-RECOVERY one tab: \(String(format: "%.0f", recovery.elapsedMilliseconds)) ms")
        #expect(try await engine.tabs(in: rig.crashing).map(\.tab) == [tab], "the same tab id")
        #expect(try engine.tab(tab).crash == nil)
        #expect(try rig.pid(tab) != victimPID, "the page runs in a new process")
        #expect(rig.server.requests.contains { $0.path == "/page/2" && $0.cookie?.contains("\(token)=1") == true },
                "the reload did not send the persistent cookie: \(rig.server.requests)")
        #expect(try await rig.body(tab).contains("\(token)=1"))

        // The history came back.
        let back = try await engine.navigate(tab, to: .back, timeout: .seconds(15))
        #expect(back.url == rig.server.url("/page/1"), "\(back)")

        // The other session's process is the same pid, and its page answers; a second recovery finds nothing.
        #expect(try rig.pid(other) == bystanderPID)
        #expect(try await rig.title(other) == "Page 3")
        #expect(try await engine.recoverCrashedTabs(in: rig.crashing).tabs.isEmpty)
        #expect(WebContentCrashTally.total == crashesBefore + 1, "a recovery counted as a crash")
        await rig.stop()
    }

    @Test("a call in flight when the process dies gets an error naming the crash, not a timeout",
          .runLimit(.minutes(2)), .runsAlone)
    func inFlightError() async throws {
        let rig = try await rig("crash-in-flight")
        let engine = rig.engine
        let tab = try await engine.openTab(in: rig.crashing)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        try await rig.navigate(tab, "/page/1")

        // A script that never finishes, ended by the kill.
        let pid = try rig.pid(tab)
        let running = Task { @MainActor in
            do {
                _ = try await engine.evaluate("await new Promise(() => {}); return 1", arguments: [:], in: tab, timeout: .seconds(30))
                return "finished"
            } catch {
                return "\(error)"
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        let started = ContinuousClock.now
        #expect(Darwin.kill(pid, SIGKILL) == 0)
        let outcome = await running.value
        #expect(ContinuousClock.now - started < .seconds(10), "the call waited for its timeout")
        print("CRASH-INFLIGHT \(outcome)")
        #expect(outcome.contains("the page's process ended") && outcome.contains("crash"), "\(outcome)")

        // The next recovery reloads it, from its history state or its address.
        let tabState = try engine.tab(tab)
        let wait = ContinuousClock.now
        while tabState.crash == nil, ContinuousClock.now - wait < .seconds(10) { try? await Task.sleep(for: .milliseconds(10)) }
        let recovery = try await engine.recoverCrashedTabs(in: rig.crashing)
        #expect(recovery.tabs.map(\.tab) == [tab] && recovery.tabs.first?.outcome != .failed, "\(recovery)")
        #expect(try await rig.title(tab) == "Page 1")
        await rig.stop()
    }

    @Test("Offstage's own endings are not crashes: a release at tier 2 and a hard unload mark no tab and count nothing",
          .runLimit(.minutes(2)), .runsAlone)
    func ownEndingsAreNotCrashes() async throws {
        let rig = try await rig("crash-own-endings")
        let engine = rig.engine
        let tab = try await engine.openTab(in: rig.crashing)
        let other = try await engine.openTab(in: rig.bystander)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        try await rig.navigate(tab, "/page/1")
        try await rig.navigate(other, "/page/2")
        let before = WebContentCrashTally.total

        let release = try #require(try await engine.releaseViewsWhenIdle(rig.crashing, stillIdle: { true }))
        #expect(release.released.map(\.tab) == [tab], "\(release)")
        let restore = try await engine.restoreReleasedTabs(release.released, in: rig.crashing)
        #expect(restore.tabs.map(\.outcome) == [.history])
        let restored = try engine.tab(tab)
        let otherPID = try rig.pid(other)
        try await engine.unload(rig.bystander, depth: .terminateProcesses)
        // Give WebKit time to deliver a termination callback, if one were going to come.
        try await Task.sleep(for: .seconds(1))
        #expect(WebContentCrashTally.total == before, "an ending Offstage made was counted as a crash")
        #expect(restored.crash == nil && restored.crashCount == 0)
        #expect(!Self.isRunning(otherPID), "the hard unload ended the process")
        #expect(try await engine.recoverCrashedTabs(in: rig.crashing).tabs.isEmpty)
        await rig.stop()
    }

    private static func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    @Test("a navigate the process ends under fails within seconds with the crash as a navigation failure, before its load committed or after, and not after its timeout; the recovery reloads the committed page, not the address that never answered",
          .runLimit(.minutes(2)), .runsAlone)
    func navigateInFlight() async throws {
        let rig = try await rig("crash-navigate")
        let engine = rig.engine
        let tab = try await engine.openTab(in: rig.crashing)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        try await rig.navigate(tab, "/page/0")
        try await rig.navigate(tab, "/page/1")

        // `/hold` never answers: the load is provisional when the process ends. `/loading-page/2` commits and keeps loading
        // its image from `/hold`.
        for (label, path) in [("provisional", "/hold"), ("committed", "/loading-page/2")] {
            rig.server.clearRequests()
            let state = try engine.tab(tab)
            let commitsBefore = state.mainFrameCommits
            let running = Task { @MainActor () -> String in
                do {
                    return "finished: \(try await engine.navigate(tab, to: .url(rig.server.url(path)), timeout: .seconds(30)))"
                } catch {
                    return "\(error)"
                }
            }
            try await rig.waitForRequest("/hold")
            // WebKit's start (or commit) callback reaches the tab just after the server sees the request.
            let settled = ContinuousClock.now
            while label == "provisional" ? !state.hasUncommittedLoad : state.mainFrameCommits == commitsBefore,
                  ContinuousClock.now - settled < .seconds(5) {
                try await Task.sleep(for: .milliseconds(10))
            }
            let started = ContinuousClock.now
            _ = try await rig.kill9(tab)
            let outcome = await running.value
            print("CRASH-NAVIGATE \(label): \(outcome)")
            #expect(ContinuousClock.now - started < .seconds(10), "\(label): the navigate waited for its timeout")
            #expect(outcome == EngineError.navigationFailed(PageCrashLog.inFlightMessage).description, "\(label): \(outcome)")
            guard label == "provisional" else { continue }
            #expect(try engine.tab(tab).crash?.url == rig.server.url("/page/1"), "the crash kept the address that never answered")
            // WebKit's history state carries the load that had not committed, and restoring it would load that address
            // again; the recovery loads the current history entry instead, keeping back and forward.
            rig.server.clearRequests()
            let recovery = try await engine.recoverCrashedTabs(in: rig.crashing)
            #expect(recovery.tabs.map(\.url) == [rig.server.url("/page/1")] && recovery.tabs.first?.outcome == .history, "\(recovery)")
            #expect(!rig.server.requests.contains { $0.path == "/hold" }, "the recovery loaded the address that never answered")
            #expect(try engine.tab(tab).webView.backForwardList.backList.map(\.url) == [rig.server.url("/page/0")], "the history did not come back")
        }
        await rig.stop()
    }

    @Test("a call that arrives while a recovery reloads the tab waits for it: a navigate then neither cuts the reload short nor runs before it",
          .runLimit(.minutes(2)), .runsAlone)
    func callWaitsForRecovery() async throws {
        let rig = try await rig("crash-race")
        let engine = rig.engine
        let tab = try await engine.openTab(in: rig.crashing)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        try await rig.navigate(tab, "/page/1")
        try await rig.navigate(tab, "/page/2")
        _ = try await rig.kill9(tab)
        rig.server.clearRequests()

        let switches = try engine.session(rig.crashing).hostingSwitches
        let recovering = Task { @MainActor in try await engine.recoverCrashedTabs(in: rig.crashing) }
        let wait = ContinuousClock.now
        while !switches.isMoving(tab), ContinuousClock.now - wait < .seconds(5) { try await Task.sleep(for: .milliseconds(1)) }
        try #require(switches.isMoving(tab), "the recovery never held the tab's page calls")
        // Another caller's navigate, as a subagent sharing the session would send while the first call's recovery runs.
        let navigating = Task { @MainActor in try await engine.navigate(tab, to: .url(rig.server.url("/page/3")), timeout: .seconds(15)) }
        let recovery = try await recovering.value
        #expect(recovery.tabs.map(\.outcome) == [.history] && recovery.tabs.first?.problem == nil, "the navigate cut the reload short: \(recovery)")
        let landed = try await navigating.value
        #expect(landed.url == rig.server.url("/page/3"), "\(landed)")
        let paths = rig.server.requests.map(\.path)
        let reload = try #require(paths.firstIndex(of: "/page/2"), "the recovery did not reload the page: \(paths)")
        let navigation = try #require(paths.firstIndex(of: "/page/3"), "\(paths)")
        #expect(reload < navigation, "the navigate ran before the reload: \(paths)")
        #expect(try await rig.title(tab) == "Page 3")
        await rig.stop()
    }

    @Test("a call that reaches a tab still marked as crashed is refused at once with the crash in its own kind, nothing sent; a navigate is let through and its commit clears the mark",
          .runLimit(.minutes(2)), .runsAlone)
    func markedTabRefusesCalls() async throws {
        let rig = try await rig("crash-marked")
        let engine = rig.engine
        let tab = try await engine.openTab(in: rig.crashing)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        try await rig.navigate(tab, "/page/1")
        _ = try await rig.kill9(tab)

        // No recovery ran (as in a revealed session, or when the process ended after the call's recovery).
        let started = ContinuousClock.now
        let refusal = PageCrashLog.message(inFlight: false, revealed: false)
        do {
            _ = try await engine.evaluate("return document.title", arguments: [:], world: .page, in: tab, timeout: .seconds(10))
            Issue.record("the script ran on a page whose process had ended")
        } catch {
            #expect(error == .scriptFailed(refusal), "\(error)")
        }
        do {
            _ = try await engine.read(tab, as: .text, timeout: .seconds(10))
            Issue.record("the read ran on a page whose process had ended")
        } catch {
            #expect(error == .scriptFailed(refusal), "\(error)")
        }
        do {
            _ = try await engine.perform(.press(keys: "Tab", target: nil), in: tab, timeout: .seconds(10))
            Issue.record("the press ran on a page whose process had ended")
        } catch {
            #expect(error == .actionFailed(refusal), "\(error)")
        }
        #expect(ContinuousClock.now - started < .seconds(5), "a refusal waited")
        #expect(refusal.contains("before this call reached the page, so nothing ran") && !refusal.contains("return JSON"))

        let landed = try await engine.navigate(tab, to: .url(rig.server.url("/page/2")), timeout: .seconds(15))
        #expect(landed.url == rig.server.url("/page/2"), "\(landed)")
        #expect(try engine.tab(tab).crash == nil, "the commit did not clear the mark")
        #expect(try await rig.title(tab) == "Page 2")
        #expect(try await engine.recoverCrashedTabs(in: rig.crashing).tabs.isEmpty)
        await rig.stop()
    }

    @Test("WebKit's terminated-process error reads as the crash in a navigation, a script and a read, in the call's own kind; a revealed session's words name the person's window; other errors are unchanged")
    func errorMapping() throws {
        let crash = NSError(domain: WKErrorDomain, code: WKError.Code.webContentProcessTerminated.rawValue)
        let inFlight = PageCrashLog.inFlightMessage
        #expect(NavigationErrors.describe(crash, url: nil) == inFlight)
        #expect(AgentScript.failure(crash, body: "return 1", argumentNames: [], world: .page, documentChanged: false, webKitMessage: nil)
            == .scriptFailed(inFlight))
        #expect(PageCrashLog.crashError(replacing: .timedOut(operation: "read"), as: .script, revealed: false) == .scriptFailed(inFlight))
        #expect(PageCrashLog.crashError(replacing: .timedOut(operation: "navigation"), as: .navigation, revealed: false) == .navigationFailed(inFlight),
                "a navigate's timeout is a navigation failure")
        #expect(PageCrashLog.crashError(replacing: .scriptFailed("x"), as: .action, revealed: false) == .actionFailed(inFlight))
        #expect(PageCrashLog.crashError(replacing: .navigationFailed("x"), as: .navigation, revealed: false) == .navigationFailed(inFlight))
        #expect(PageCrashLog.crashError(replacing: .humanActive, as: .script, revealed: false) == .humanActive, "a refusal stays")
        let refused = PageCrashLog.refusal(as: .script, revealed: false)
        #expect(PageCrashLog.crashError(replacing: refused, as: .script, revealed: false) == refused, "a call refused before it ran keeps its words")
        #expect(inFlight.contains("crash") && !inFlight.contains("timed out") && inFlight.contains("Offstage reloads the page on the next call"))
        let revealed = PageCrashLog.message(inFlight: true, revealed: true)
        #expect(revealed.contains("the person's window") && revealed.contains("Reload") && !revealed.contains("on the next call"), "\(revealed)")
        #expect(PageCrashLog.refusal(as: .action, revealed: true) == .actionFailed(PageCrashLog.message(inFlight: false, revealed: true)))
        #expect(WebKitSession.kind(of: .navigationFailed(inFlight)).contains("its process ended as it loaded"))
        #expect(WebKitSession.kind(of: .navigationFailed("x")) == "a network or load error")
        let other = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        #expect(!NavigationErrors.describe(other, url: nil).contains("the page's process ended"))
        #expect(!PageCrashLog.isTermination(other))
    }
}
