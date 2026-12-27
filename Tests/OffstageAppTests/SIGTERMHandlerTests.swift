import Dispatch
import Foundation
import Synchronization
import Testing

@testable import Offstage

/// ofs-285.10: what a SIGTERM does, driven through `SIGTERMHandler.receive()` with injected steps. No signal is sent and no
/// AppKit, WebKit or helper is involved: a serial queue stands in for the main thread, and the backstop's timer is held by
/// the test, or is the app's own on a short delay.
@MainActor
@Suite("SIGTERM handler")
struct SIGTERMHandlerTests {
    /// A stand-in for the app: its quit state, its goodbye, and a record of every step the handler took, in order.
    private final class FakeApp: Sendable {
        struct Record {
            var steps: [String] = []
            var logs: [String] = []
            var budgets: [Duration] = []
            var exits: [Int32] = []
            var goodbyes = 0
            var decisions: [QuitDecision] = []
            var timers: [(delay: Duration, body: @Sendable () -> Void)] = []
            var quit = QuitState()
        }

        let record = Mutex(Record())
        /// The main thread's stand-in.
        let main = DispatchQueue(label: "SIGTERMHandlerTests.main")
        /// Runs inside the store write, on `main`: a re-entrant request, or a wait that holds the write.
        let duringWrite: @Sendable () -> Void

        init(duringWrite: @escaping @Sendable () -> Void = {}) {
            self.duringWrite = duringWrite
        }

        func read<T: Sendable>(_ body: (Record) -> T) -> T { record.withLock { body($0) } }

        /// What `AppController.applicationShouldTerminate` does with a request: decide, and send the goodbye where the
        /// decision sends one (the menubar preparation, or a logout's wait that says goodbye itself).
        @discardableResult
        func terminateRequest(from origin: QuitOrigin) -> QuitDecision {
            record.withLock { record in
                let decision = record.quit.request(from: origin)
                record.decisions.append(decision)
                switch decision {
                case .prepareThenAskAgain, .answerNow(sayGoodbye: true): record.goodbyes += 1
                case .answerNow(sayGoodbye: false), .cancel, .terminate: break
                }
                return decision
            }
        }

        /// The steps as `AppController.handleSIGTERM()` builds them, with the test's timer (`after`) unless one is given.
        func steps(
            onMain: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
            after: (@Sendable (Duration, @escaping @Sendable () -> Void) -> Void)? = nil
        ) -> SIGTERMHandler.Steps {
            let main = main
            return SIGTERMHandler.Steps(
                onMain: onMain ?? { body in main.async(execute: body) },
                begin: {
                    self.record.withLock { record in
                        record.steps.append("begin")
                        return record.quit.signalReceived()
                    }
                },
                writeStores: { budget in
                    self.record.withLock { record in
                        record.steps.append("write")
                        record.budgets.append(budget)
                    }
                    self.duringWrite()
                },
                terminate: {
                    self.record.withLock { record in
                        record.steps.append("terminate")
                        record.quit.signalStoresWritten()
                    }
                    self.terminateRequest(from: .user)
                },
                exitNow: { status in self.record.withLock { $0.exits.append(status) } },
                after: after ?? { delay, body in self.record.withLock { $0.timers.append((delay, body)) } },
                log: { line, _ in self.record.withLock { $0.logs.append(line) } })
        }

        /// Waits until everything queued on the main stand-in so far has run.
        func drainMain() async {
            await withCheckedContinuation { continuation in main.async { continuation.resume() } }
        }
    }

    /// The handler with the app's budget and backstop.
    private static func handler(_ steps: SIGTERMHandler.Steps) -> SIGTERMHandler {
        SIGTERMHandler(budget: AppController.storeFlushBudget, backstop: AppController.sigtermBackstop, steps: steps)
    }

    /// Polls `condition` every 5 ms for at most `timeout`.
    private static func eventually(within timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let started = ContinuousClock.now
        while !condition() {
            guard ContinuousClock.now - started < timeout else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @Test("a SIGTERM logs one line, writes the stores within the flush budget, then asks AppKit to terminate; the backstop is armed")
    func writesThenTerminates() async {
        let app = FakeApp()
        let handler = Self.handler(app.steps())
        handler.receive()
        await app.drainMain()
        #expect(app.read(\.steps) == ["begin", "write", "terminate"])
        #expect(app.read(\.budgets) == [AppController.storeFlushBudget])
        #expect(app.read(\.timers).map(\.delay) == [AppController.sigtermBackstop])
        #expect(app.read(\.exits).isEmpty, "the backstop has not fired, and nothing else exits")
        let logs = app.read(\.logs)
        #expect(logs.first == "SIGTERM received: writing the stores, then exiting; no goodbye, so attached helpers reconnect and launchd starts the app on demand")
        #expect(logs.count == 2 && logs[1].hasPrefix("SIGTERM handled in ") && logs[1].hasSuffix(" ms: terminating"), "\(logs)")
    }

    @Test("no goodbye: the SIGTERM path's own terminate request is answered at once, and a request while it writes is cancelled")
    func noGoodbye() async {
        // A dev-quit (the user's path) and a logout's quit event, both re-entering during the write.
        let reentrant = Mutex<FakeApp?>(nil)
        let app = FakeApp {
            reentrant.withLock { app in
                app?.terminateRequest(from: .user)
                app?.terminateRequest(from: .system(.logOut))
            }
        }
        reentrant.withLock { $0 = app }
        let handler = Self.handler(app.steps())
        handler.receive()
        await app.drainMain()
        #expect(app.read(\.decisions) == [.cancel, .cancel, .terminate])
        #expect(app.read(\.goodbyes) == 0)
        #expect(app.read(\.quit).phase == .prepared)
        reentrant.withLock { $0 = nil }
    }

    @Test("a SIGTERM during a quit already under way starts no second flush and no second goodbye; that quit still terminates")
    func quitUnderWay() async {
        for origin in [QuitOrigin.user, .system(.logOut)] {
            let app = FakeApp()
            let first = app.terminateRequest(from: origin)  // the menubar preparation, or a logout's wait
            let phase = app.read(\.quit).phase
            let handler = Self.handler(app.steps())
            handler.receive()
            await app.drainMain()
            #expect(app.read(\.steps) == ["begin"], "\(origin)")
            #expect(app.read(\.goodbyes) == 1, "only the quit under way said goodbye: \(origin)")
            #expect(app.read(\.logs).last == "SIGTERM during a quit already under way (phase \(phase.rawValue)): that quit writes the stores and terminates; nothing more starts")
            #expect(app.read(\.timers).count == 1, "the backstop still bounds the quit under way")
            // The quit under way then finishes and terminates on its own request.
            app.record.withLock { record in
                if first == .prepareThenAskAgain { record.quit.preparationFinished() } else { record.quit.answeredNow() }
            }
            #expect(app.terminateRequest(from: origin) == .terminate)
            #expect(app.read(\.exits).isEmpty)
        }
    }

    @Test("a second SIGTERM while the first writes exits at once with status 0, and no second flush starts")
    func secondSignal() async {
        let release = DispatchSemaphore(value: 0)
        let app = FakeApp { release.wait() }
        let handler = Self.handler(app.steps())
        handler.receive()
        #expect(await Self.eventually { app.read(\.steps) == ["begin", "write"] })
        handler.receive()
        #expect(app.read(\.exits) == [SIGTERMHandler.secondSignalStatus])
        #expect(SIGTERMHandler.secondSignalStatus == 0)
        handler.receive()
        #expect(app.read(\.exits) == [0], "the process ends once")
        #expect(app.read(\.logs).filter { $0.hasPrefix("SIGTERM again while the first is handled: exiting now") }.count == 2)
        release.signal()
        await app.drainMain()
        #expect(app.read(\.steps) == ["begin", "write"], "one flush, and no terminate after the exit")
        #expect(app.read(\.goodbyes) == 0)
    }

    @Test("a flush that never returns: the app's own timer ends the process at the backstop, once, with status 1")
    func backstopOnHungFlush() async {
        let release = DispatchSemaphore(value: 0)
        let app = FakeApp { release.wait() }
        let backstop = Duration.milliseconds(100)
        let handler = SIGTERMHandler(
            budget: AppController.storeFlushBudget, backstop: backstop, steps: app.steps(after: SIGTERMHandler.afterOnGlobalQueue))
        let started = ContinuousClock.now
        handler.receive()
        #expect(await Self.eventually { !app.read(\.exits).isEmpty })
        let elapsed = ContinuousClock.now - started
        #expect(app.read(\.exits) == [SIGTERMHandler.backstopStatus])
        #expect(SIGTERMHandler.backstopStatus == 1)
        #expect(elapsed >= backstop && elapsed < .seconds(3), "\(elapsed)")
        #expect(app.read(\.logs).last == "SIGTERM: the app has not exited 100 ms after the signal: exiting now (status 1)")
        // The flush returning late changes nothing: in the app the process is gone by then.
        release.signal()
        await app.drainMain()
        #expect(app.read(\.steps) == ["begin", "write"])
        #expect(app.read(\.exits) == [1])
    }

    @Test("a main thread that never gets to the work: the backstop still exits, once")
    func backstopWithoutMainThread() async {
        let app = FakeApp()
        let handler = Self.handler(app.steps(onMain: { _ in }))
        handler.receive()
        let timers = app.read(\.timers)
        #expect(timers.map(\.delay) == [AppController.sigtermBackstop])
        #expect(app.read(\.exits).isEmpty)
        timers.first?.body()
        timers.first?.body()
        #expect(app.read(\.exits) == [SIGTERMHandler.backstopStatus])
        #expect(app.read(\.steps).isEmpty)
    }

    @Test("the backstop leaves room for the flush budget and stays well inside the 10 s the stop script waits for the pid")
    func budgets() {
        #expect(AppController.sigtermBackstop > AppController.storeFlushBudget)
        #expect(AppController.sigtermBackstop <= .seconds(5))
    }
}
