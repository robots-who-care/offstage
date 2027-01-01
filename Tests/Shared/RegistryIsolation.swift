import Foundation
import SPIGuard
import Synchronization
import Testing

// One source file, linked into WebKitEngineTests, ClipboardTests and SPIGuardTests (symlinks to Tests/Shared). SwiftPM test
// targets cannot share a module without a product target, and a Testing trait must be compiled into the test target that
// uses it, so the file is the unit of sharing. `Tests/Shared` is not a target, so nothing builds it by itself.

/// The rule that keeps one test's SPI registry stub away from every other test in the process (ofs-faf.34).
///
/// `SPIRegistry` is process-wide and Swift Testing runs suites in parallel inside one process per test target. A test that
/// stubs a feature (`reevaluate(disableList:)`) therefore changes what every test running beside it sees. The fix is a
/// readers-writer lock, taken by a suite trait so no test can forget it:
///
/// - Every test takes `RegistrySwap` shared for its whole run, through `.registryIsolated` on its `@Suite`. Tests that only
///   read the environment's registry run side by side as before.
/// - A test that stubs the registry carries `.stubsRegistry`, which makes the same trait take the lock exclusively: it waits
///   until no test is running, runs alone, and restores the environment's registry before any other test starts. Readers do
///   not queue behind a waiting writer, so in a full run the stubbing tests mostly end up together at the end.
/// - A reader that asks while the chain of exclusive tests runs waits for all of it, then the queued readers go together.
///   When an exclusive test wins the start, that is nearly every reader for the whole chain (about 94 s), then one burst.
///   Kept on purpose (ofs-faf.42, measured): see `Gate`.
/// - Swaps go only through `RegistrySwap.stub(...)` and `restore()`, which record an issue when the calling test is not
///   exclusive (a swap outside the lock would race exactly as before).
/// - `RegistryIsolationRuleTests` scans the target's sources: every `@Suite` carries `.registryIsolated`, no `@Test` sits
///   outside a suite or in a type that is not one, `reevaluate(` appears only in this file, and so does `SPIFeatures(`.
///
/// Most tests that need a feature missing stub only their own engine (ofs-6e7): a view of the registry that belongs to one
/// test case (`RegistrySwap.ownFeatures()`, an `SPIFeatures`), given to the engine the test builds or attached to a web view
/// it made, and stubbed with `RegistrySwap.stub(_:in:)`. The guards on that engine's web views, configurations and stores
/// read the view, and nothing else does, so such a test holds the lock shared and runs beside the others. `stub(_:in:)`
/// records an issue for the process-wide view and for a view another case made. `.stubsRegistry` stays for a test whose stub
/// must reach a process-wide guard that has no engine to ask.
///
/// The stubbing tests wait for the readers to drain and then run one after another (see `Gate`). The lock is not reentrant
/// and a test cannot be upgraded, so a test never takes it itself; the trait does.
///
/// Time limits count only the test's own run (ofs-faf.38). Swift Testing starts a `.timeLimit` before any trait's scope,
/// so it counted the wait for this lock, and that wait belongs to other tests: a reader that arrives while an exclusive
/// test holds the lock queues behind every exclusive test then waiting (78-87 s in full runs at e15da99), and the first
/// exclusive test waits for the readers to drain. In the targets that link this file a test's budget is therefore
/// `.runLimit(...)`, which `RegistryIsolationTrait` enforces inside the lock:
///
/// - The run clock starts when `RegistrySwap.enter` returns and stops while the test waits for `unstubbed`'s turn.
/// - Past the limit the trait records an issue that names the run limit, the run so far and the waits, cancels the test's
///   body and waits for it to return. That is what Swift Testing's own time limit does on expiry (measured on this
///   toolchain, Swift 6.4.4: the issue at the limit, `Task.isCancelled` in the body, the test ending only when the body
///   returns, the CancellationError it then threw adding no issue), so a test that ignores cancellation fares as before.
/// - Swift Testing's `.timeLimit` stays only as the hang backstop: `.timeLimit(.hangBackstop)` on every `@Suite`, for a
///   test whose lock wait plus run goes far past any budget. `RegistryIsolationRuleTests` refuses any other `.timeLimit`.
/// - Each test case's waits are recorded. At exit the process prints the totals and the ten longest waits (`registry-lock`
///   lines), and with `OFFSTAGE_REGISTRY_WAITS=1` one line per test case as it ends.
@MainActor
enum RegistrySwap {
    enum Mode: Sendable { case shared, exclusive }

    /// The mode the current test holds the lock in, nil outside a trait scope (a helper run from a bare task).
    @TaskLocal nonisolated(unsafe) static var held: Mode?

    /// The current test case's run clock, nil outside a trait scope.
    @TaskLocal nonisolated(unsafe) static var runClock: RunClock?

    /// Takes the lock without a hop to the main actor: every test starts and ends through here, and a hop made each of them
    /// wait its turn on a main actor the other tests keep busy, which moved the whole run's timing.
    nonisolated static func enter(_ mode: Mode) async { await gate.enter(mode) }

    nonisolated static func leave(_ mode: Mode) { gate.leave(mode) }

    private nonisolated static let gate = Gate()

    /// The readers-writer lock. The tests that stub wait for the readers to drain, which is when the running tests are few:
    /// the readers are not held back for them, so the run keeps its parallelism and the stubbing tests mostly run together
    /// at the end, one after another, with one drain between the readers and them rather than one each (a drain per stub
    /// test stopped every suite 14 times). While a writer holds the lock, or a waiting one is first in line at a drain,
    /// readers that arrive queue behind it.
    ///
    /// Readers queued behind the chain wait for all of it (ofs-faf.42). Letting them in before the next writer was measured
    /// on 2026-12-27 (5 full runs each, against 3 with this order on the same code): released at every writer's exit, reader
    /// waits fell from about 1,230 s a run to 53-132 s but WebKitEngineTests took 294-300 s against 273.6-274.2 s; released
    /// once the oldest had waited 20 s, readers waited 212-310 s and the run took 275.6-287.4 s. Each early release puts a
    /// drain into the chain, which is the end of the run. The waits count against no run limit, and neither variant makes
    /// the burst after a writer-first start smaller, only earlier; a writer-first start in one of the three baseline runs
    /// (8,474 s of reader waits) took 274.0 s and failed nothing. So the order stays. Internal so `RegistryIsolationRuleTests`
    /// can check it on an instance of its own.
    final class Gate: Sendable {
        private struct State {
            var readers = 0
            var writing = false
            var waitingWriters: [CheckedContinuation<Void, Never>] = []
            var waitingReaders: [CheckedContinuation<Void, Never>] = []
        }

        private let state = Mutex(State())

        private func tryTake(_ mode: Mode, _ state: inout State) -> Bool {
            switch mode {
            case .shared:
                guard !state.writing else { return false }
                state.readers += 1
            case .exclusive:
                guard !state.writing, state.readers == 0 else { return false }
                state.writing = true
            }
            return true
        }

        func enter(_ mode: Mode) async {
            if state.withLock({ tryTake(mode, &$0) }) { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let taken = state.withLock { state -> Bool in
                    if tryTake(mode, &state) { return true }
                    if mode == .shared { state.waitingReaders.append(continuation) } else { state.waitingWriters.append(continuation) }
                    return false
                }
                if taken { continuation.resume() }
            }
        }

        /// How many tests wait for the lock in each mode.
        var waiting: (readers: Int, writers: Int) {
            state.withLock { ($0.waitingReaders.count, $0.waitingWriters.count) }
        }

        func leave(_ mode: Mode) {
            let resume: [CheckedContinuation<Void, Never>] = state.withLock { state in
                switch mode {
                case .shared: state.readers -= 1
                case .exclusive: state.writing = false
                }
                guard !state.writing else { return [] }
                if !state.waitingWriters.isEmpty {
                    guard state.readers == 0 else { return [] }
                    state.writing = true
                    return [state.waitingWriters.removeFirst()]
                }
                let released = state.waitingReaders
                state.waitingReaders = []
                state.readers += released.count
                return released
            }
            resume.forEach { $0.resume() }
        }
    }

    // MARK: What a stubbing test calls

    /// Stubs the symbols `feature` needs, as an `OFFSTAGE_SPI_DISABLE` entry would. Only inside a `.stubsRegistry` test.
    static func stub(disabling feature: SPIFeature, sourceLocation: SourceLocation = #_sourceLocation) {
        guard requireExclusive(sourceLocation) else { return }
        SPIRegistry.reevaluate(disabling: feature)
    }

    /// Stubs exactly the symbols in `entries`. Only inside a `.stubsRegistry` test.
    static func stub(entries: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        guard requireExclusive(sourceLocation) else { return }
        SPIRegistry.reevaluate(disableList: SPIDisableList(entries: entries))
    }

    /// Puts the environment's registry back.
    static func restore(sourceLocation: SourceLocation = #_sourceLocation) {
        guard requireExclusive(sourceLocation) else { return }
        SPIRegistry.reevaluate(disableList: .fromEnvironment())
    }

    // MARK: What a test that stubs its own engine calls

    /// A view of the SPI registry for one test case alone (`SPIFeatures`): give it to the engine the test builds
    /// (`WebKitEngine(spiFeatures:)`) or attach it to a web view the test made, then stub it with `stub(_:in:)`. It reads the
    /// registry until stubbed, and a stub of it changes nothing any other test sees, so the test needs no `.stubsRegistry`.
    /// Tests make their views only here (`RegistryIsolationRuleTests`), so each belongs to the case that made it.
    static func ownFeatures() -> SPIFeatures {
        let features = SPIFeatures()
        if let runClock { owners.setObject(runClock, forKey: features) }
        return features
    }

    /// Stubs the symbols `feature` needs in `view` alone, as an `OFFSTAGE_SPI_DISABLE` entry would for the process. `view`
    /// must be one this test case made with `ownFeatures()`.
    static func stub(disabling feature: SPIFeature, in view: SPIFeatures, sourceLocation: SourceLocation = #_sourceLocation) {
        guard requireOwn(view, sourceLocation) else { return }
        view.reevaluate(disabling: feature)
    }

    /// Stubs exactly the symbols in `entries` in `view` alone. `view` must be one this test case made with `ownFeatures()`.
    static func stub(entries: [String], in view: SPIFeatures, sourceLocation: SourceLocation = #_sourceLocation) {
        guard requireOwn(view, sourceLocation) else { return }
        view.reevaluate(disableList: SPIDisableList(entries: entries))
    }

    /// Puts `view` back to reading the registry.
    static func restore(_ view: SPIFeatures, sourceLocation: SourceLocation = #_sourceLocation) {
        guard requireOwn(view, sourceLocation) else { return }
        view.restore()
    }

    /// The test case each view was made for, by its run clock.
    private static let owners = NSMapTable<SPIFeatures, RunClock>(keyOptions: .weakMemory, valueOptions: .weakMemory)

    /// Records an issue unless `view` is a view the current test case made: never the process-wide registry, and never a
    /// view another test made or one kept past its test (a shared view would carry one test's stub into another).
    private static func requireOwn(_ view: SPIFeatures, _ sourceLocation: SourceLocation) -> Bool {
        if view.isProcessWide {
            Issue.record("the process-wide SPI registry was stubbed as a view; give the engine RegistrySwap.ownFeatures()",
                         sourceLocation: sourceLocation)
            return false
        }
        guard let runClock, owners.object(forKey: view) === runClock else {
            Issue.record("an SPI view not made by this test case with RegistrySwap.ownFeatures() was stubbed", sourceLocation: sourceLocation)
            return false
        }
        return true
    }

    /// Records an issue when the registry is not the environment's, which a test that reads it (for the join, the selector
    /// path, a gate) counts on. Held shared or exclusive, nothing else stubs while the test runs, so this only fails when the
    /// test's own earlier code left a stub in place.
    static func expectUnstubbed(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(SPIRegistry.availability.disableList.entries == SPIDisableList.fromEnvironment().entries,
                "the registry is stubbed: \(SPIRegistry.availability.disableList.entries)", sourceLocation: sourceLocation)
    }

    /// Runs `body` after `expectUnstubbed`, at most `turnWidth` such bodies at a time in the process. The registry guarantee
    /// is the suite trait's; the turn bounds the load these tests had before the trait, when the lock they held without
    /// stubbing ran them one at a time: the page tests of PointRouteTests, ScriptInputTests, InputRouterTests, TargetingTests
    /// and StableCheckTests each open several hidden product tabs, and run side by side with each other and the rest of the
    /// target they starve the main actor for seconds, which other tests' timeouts then trip over (EvaluateTests' script
    /// timeout was seen at 5.6 s instead of 0.5 s).
    ///
    /// The wait for the turn is another test's time, so it does not count against the run limit (ofs-faf.38).
    static func unstubbed<T>(sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> T) async rethrows -> T {
        expectUnstubbed(sourceLocation: sourceLocation)
        let clock = runClock
        clock?.turnWaitBegan()
        await turn.enter()
        clock?.turnWaitEnded()
        defer { turn.leave() }
        return try await body()
    }

    /// How many `unstubbed` bodies run at once. The bodies hold the target's longest chain: one at a time they summed about
    /// 241 s of a 425 s run of WebKitEngineTests (ofs-6e7), and nothing that runs alone can start until they are done, so the
    /// run was that chain plus the chain of tests that run alone. Two at a time ended the chain at about 130 s instead of
    /// 225 s; most of a body's time is waiting on WebKit, a settle or a timer, not the main actor. `OFFSTAGE_UNSTUBBED_TURNS`
    /// (1 to 4) sets it for a measurement.
    nonisolated static let turnWidth: Int = {
        guard let value = ProcessInfo.processInfo.environment["OFFSTAGE_UNSTUBBED_TURNS"].flatMap(Int.init), (1...4).contains(value)
        else { return 2 }
        return value
    }()

    /// `turnWidth` at a time, first come first served.
    private nonisolated static let turn = Turns(width: turnWidth)

    /// A counting lock: up to `width` holders, and the rest wait in the order they asked. A leaving holder hands its place
    /// straight to the longest waiter, so one that asks later never goes first. Internal so `RegistryIsolationRuleTests` can
    /// check it on an instance of its own.
    final class Turns: Sendable {
        let width: Int

        private struct State {
            var holders = 0
            var waiting: [CheckedContinuation<Void, Never>] = []
        }

        private let state = Mutex(State())

        init(width: Int) {
            self.width = max(1, width)
        }

        private func tryTake(_ state: inout State) -> Bool {
            guard state.holders < width else { return false }
            state.holders += 1
            return true
        }

        func enter() async {
            if state.withLock({ tryTake(&$0) }) { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let taken = state.withLock { state -> Bool in
                    if tryTake(&state) { return true }
                    state.waiting.append(continuation)
                    return false
                }
                if taken { continuation.resume() }
            }
        }

        /// How many hold a turn, and how many wait for one.
        var counts: (holders: Int, waiting: Int) {
            state.withLock { ($0.holders, $0.waiting.count) }
        }

        func leave() {
            let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
                // The place passes to the next waiter as it is, so the holder count stays.
                guard state.waiting.isEmpty else { return state.waiting.removeFirst() }
                state.holders -= 1
                return nil
            }
            next?.resume()
        }
    }

    private static func requireExclusive(_ sourceLocation: SourceLocation) -> Bool {
        if held == .exclusive { return true }
        Issue.record("the SPI registry was stubbed by a test that is not marked .stubsRegistry (held: \(String(describing: held)))",
                     sourceLocation: sourceLocation)
        return false
    }
}

/// Takes `RegistrySwap` around every test function of the suite it is on (and its nested suites): shared, or exclusive for a
/// test marked `.stubsRegistry` or `.runsAlone`, and enforces the test's `.runLimit` inside it. Applied as
/// `@Suite(..., .registryIsolated)`.
struct RegistryIsolationTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        // Suites and test functions are scoped too; the lock goes around each case, once.
        guard !test.isSuite, let testCase else {
            try await function()
            return
        }
        let mode: RegistrySwap.Mode = test.traits.contains { $0 is StubsRegistryTrait || $0 is RunsAloneTrait } ? .exclusive : .shared
        let caseNumber = testCase.isParameterized ? LockWaits.caseNumber(of: test) : nil
        let asked = ContinuousClock.now
        await RegistrySwap.enter(mode)
        let clock = RunClock(mode: mode, lockWait: asked.duration(to: .now))
        // The opt-in main-thread stall recorder (MainThreadStalls.swift) names the cases running during a stall.
        let stallToken = MainStalls.caseBegan(LockWaits.name(of: test, caseNumber: caseNumber))
        defer {
            MainStalls.caseEnded(stallToken)
            RegistrySwap.leave(mode)
            LockWaits.record(LockWaits.Entry(test: test, caseNumber: caseNumber, clock: clock))
        }
        try await RegistrySwap.$held.withValue(mode) {
            try await RegistrySwap.$runClock.withValue(clock) {
                if let limit = RunLimitTrait.limit(of: test) {
                    try await RunLimitTrait.enforce(limit, on: clock, function) { message in
                        Issue.record(Comment(rawValue: message), sourceLocation: test.sourceLocation)
                    }
                } else {
                    try await function()
                }
            }
        }
    }
}

// MARK: Run limits (ofs-faf.38)

/// A test's budget for its own run: counted from when it holds the registry lock, less its waits for
/// `RegistrySwap.unstubbed`'s turn (see `RegistrySwap`). Applied as `@Test(..., .runLimit(.minutes(1)))`; on a suite it
/// applies to each test in it, and the shortest limit wins, as with Swift Testing's `.timeLimit`.
struct RunLimitTrait: TestTrait, SuiteTrait {
    /// A run limit's length: minutes, as `.timeLimit` takes, or seconds for a finer budget.
    struct Limit: Sendable {
        let duration: Duration
        static func minutes(_ minutes: Int) -> Self { Self(duration: .seconds(minutes * 60)) }
        static func seconds(_ seconds: Int) -> Self { Self(duration: .seconds(seconds)) }
    }

    let limit: Duration
    var isRecursive: Bool { true }

    static func limit(of test: Test) -> Duration? {
        test.traits.compactMap { ($0 as? RunLimitTrait)?.limit }.min()
    }

    /// Runs `body` against `limit` on `clock`, the way Swift Testing runs a test against its `.timeLimit`: the body and a
    /// timer race in one task group; when the timer wins it calls `expired` (the trait records the issue there), the body
    /// is canceled, and the group still waits for the body to return. Whatever the body throws after the timer won is
    /// dropped, as Swift Testing drops it.
    static func enforce(_ limit: Duration, on clock: RunClock, _ body: @Sendable () async throws -> Void,
                        expired: @escaping @Sendable (String) -> Void) async throws {
        // `body` is not escaping, so it reaches the child task through `withoutActuallyEscaping`, which is sound only because
        // `body` never outlives this call: the group waits for both children before it returns, when the closure below
        // throws too (it then cancels the rest and still waits), and the runtime releases a finished child's closure before
        // the group sees it finish. A broken assumption would trap ("closure argument was escaped in
        // withoutActuallyEscaping block"), never pass quietly.
        try await withoutActuallyEscaping(body) { body in
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    // Returns once the run reaches the limit; throws CancellationError when the body ended first.
                    try await clock.sleep(untilRun: limit)
                    expired(clock.exceeded(limit))
                }
                group.addTask { try await body() }
                defer { group.cancelAll() }
                try await group.next()!
            }
        }
    }
}

/// One test case's clock: how long it waited for the registry lock, and its own run since, which leaves out its waits for
/// `RegistrySwap.unstubbed`'s turn.
final class RunClock: Sendable {
    let mode: RegistrySwap.Mode
    let lockWait: Duration
    private let taken = ContinuousClock.now

    private struct Turn {
        var waited: Duration = .zero
        var since: ContinuousClock.Instant?
    }

    private let turn = Mutex(Turn())

    init(mode: RegistrySwap.Mode, lockWait: Duration) {
        self.mode = mode
        self.lockWait = lockWait
    }

    func turnWaitBegan() { turn.withLock { $0.since = .now } }

    func turnWaitEnded() {
        turn.withLock { turn in
            guard let since = turn.since else { return }
            turn.waited += since.duration(to: .now)
            turn.since = nil
        }
    }

    /// The waits for `unstubbed`'s turn so far, one still going included.
    var turnWait: Duration { turn.withLock { turn in turn.waited + (turn.since.map { $0.duration(to: .now) } ?? .zero) } }

    /// The test's own run so far.
    var run: Duration { taken.duration(to: .now) - turnWait }

    /// Returns when the run reaches `limit`. The run does not advance during a turn wait, so it sleeps again after one. The
    /// tolerance is explicit: with none, a 60 s sleep was seen to end 2.1 s late.
    func sleep(untilRun limit: Duration) async throws {
        while true {
            let left = limit - run
            if left <= .zero { return }
            try await Task.sleep(for: max(left, .milliseconds(50)), tolerance: .milliseconds(100))
        }
    }

    func exceeded(_ limit: Duration) -> String {
        "Run limit of \(Self.seconds(limit)) exceeded (.runLimit, ofs-faf.38): the test ran \(Self.seconds(run)) after waiting "
            + "\(Self.seconds(lockWait)) for the registry lock (\(mode)) and \(Self.seconds(turnWait)) for unstubbed's turn; "
            + "the test is canceled"
    }

    static func seconds(_ duration: Duration) -> String { String(format: "%.1f s", value(duration)) }

    static func value(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

extension TimeLimitTrait.Duration {
    /// The one Swift Testing time limit in the targets that link this file, on every `@Suite` as
    /// `.timeLimit(.hangBackstop)`. It only ends a test that hangs, so it sits well above the longest lock wait measured
    /// (117 s, ofs-faf.38) plus the longest run limit (6 minutes: the markdown corpus test and the opt-in stable and evaluate
    /// measurements, since ofs-bo0 cut the opt-in targeting corpus's 8). Budgets are `.runLimit`.
    static var hangBackstop: Self { .minutes(15) }
}

// MARK: Lock-wait record (ofs-faf.38)

/// Every test case's waits in this process, summed and ranked at exit.
enum LockWaits {
    struct Entry: Sendable {
        let name: String
        let mode: RegistrySwap.Mode
        let lockWait: Duration
        let turnWait: Duration
        let run: Duration

        init(test: Test, caseNumber: Int?, clock: RunClock) {
            name = LockWaits.name(of: test, caseNumber: caseNumber)
            mode = clock.mode
            lockWait = clock.lockWait
            turnWait = clock.turnWait
            run = clock.run
        }
    }

    /// A test case's name in records: "Module.Suite/test()/File.swift:1:2" without the module and the place, and a
    /// parameterized case's number.
    static func name(of test: Test, caseNumber: Int?) -> String {
        var parts = test.id.description.components(separatedBy: "/").filter { !$0.contains(".swift:") }
        if let first = parts.first, let dot = first.firstIndex(of: ".") { parts[0] = String(first[first.index(after: dot)...]) }
        return parts.joined(separator: "/") + (caseNumber.map { " [\($0)]" } ?? "")
    }

    private static let entries = Mutex<[Entry]>([])
    private static let cases = Mutex<[String: Int]>([:])
    private static let perTestCase = ProcessInfo.processInfo.environment["OFFSTAGE_REGISTRY_WAITS"] == "1"
    private static let module = String(#fileID.prefix { $0 != "/" })
    private static let summaryAtExit: Void = { atexit { LockWaits.printSummary() } }()

    /// Numbers a parameterized test's cases from 1 in the order they ask for the lock. In a `.serialized` suite (every
    /// parameterized test in these targets is in one today) that is the order of the arguments; in a parallel suite it is
    /// only close to it. The arguments themselves cannot be named: `Test.Case` makes only `isParameterized` public.
    fileprivate static func caseNumber(of test: Test) -> Int {
        cases.withLock { cases in
            cases[test.id.description, default: 0] += 1
            return cases[test.id.description]!
        }
    }

    static func record(_ entry: Entry) {
        _ = summaryAtExit
        entries.withLock { $0.append(entry) }
        if perTestCase { emit(["registry-lock: \(line(entry))"]) }
    }

    private static func line(_ entry: Entry) -> String {
        "\(RunClock.seconds(entry.lockWait)) \(entry.mode) lock wait, \(RunClock.seconds(entry.turnWait)) turn wait, "
            + "\(RunClock.seconds(entry.run)) run: \(entry.name)"
    }

    private static func emit(_ lines: [String]) {
        print(lines.joined(separator: "\n"))
        fflush(stdout)
    }

    private static func printSummary() {
        let all = entries.withLock { $0 }
        guard !all.isEmpty else { return }
        func total(_ mode: RegistrySwap.Mode) -> String {
            RunClock.seconds(all.filter { $0.mode == mode }.reduce(Duration.zero) { $0 + $1.lockWait })
        }
        let turns = RunClock.seconds(all.reduce(Duration.zero) { $0 + $1.turnWait })
        let queued = all.filter { $0.mode == .shared && $0.lockWait >= .seconds(1) }.count
        var lines = ["registry-lock summary \(module): \(all.count) test cases; readers queued \(total(.shared)) in all "
            + "(\(queued) for 1 s or more), exclusive tests \(total(.exclusive)), unstubbed turns \(turns)"]
        for (rank, entry) in all.sorted(by: { $0.lockWait > $1.lockWait }).prefix(10).enumerated() {
            lines.append("registry-lock longest \(rank + 1): \(line(entry))")
        }
        emit(lines)
    }
}

/// Marks a test that stubs the SPI registry: it runs alone (see `RegistrySwap`).
struct StubsRegistryTrait: TestTrait {}

/// Marks a test that runs alone for another reason than a stub: it holds process-wide state other tests check, such as a
/// live session's host window, which is ordered in (transparent and far off every display) and so fails every other test's
/// "no window visible" check while it exists (NativeSurfaceTests, ofs-5uz.15). Taken exactly as `.stubsRegistry` is.
struct RunsAloneTrait: TestTrait {}

extension Trait where Self == RegistryIsolationTrait {
    static var registryIsolated: Self { Self() }
}

extension Trait where Self == StubsRegistryTrait {
    static var stubsRegistry: Self { Self() }
}

extension Trait where Self == RunsAloneTrait {
    static var runsAlone: Self { Self() }
}

extension Trait where Self == RunLimitTrait {
    static func runLimit(_ limit: RunLimitTrait.Limit) -> Self { Self(limit: limit.duration) }
}

/// The rule's guard, one copy per target that links this file.
@MainActor
@Suite("SPI registry isolation rule", .registryIsolated, .timeLimit(.hangBackstop))
struct RegistryIsolationRuleTests {
    /// This target's source directory: the directory of the symlink to this file, not of the file it points at.
    private nonisolated static var targetDirectory: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent() }

    private struct Source: Sendable {
        let name: String
        let lines: [String]
    }

    /// Read on a GCD thread: this suite is on the main actor, which every test in the process shares, and the four checks
    /// below each read every source file of the target. The checks themselves are `@concurrent`, so their searches of the
    /// files run off the main actor too: at the start of a full run they held it for up to 0.7 s together with the other
    /// first tests (the opt-in stall recorder, `MainThreadStalls.swift`).
    private nonisolated static func sources() async throws -> [Source] {
        let directory = targetDirectory
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try readSources(in: directory) })
            }
        }
    }

    private nonisolated static func readSources(in directory: URL) throws -> [Source] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".swift") }.sorted()
        return try names.map { Source(name: $0, lines: try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8)
            .components(separatedBy: "\n")) }
    }

    /// The text of an attribute that starts at `lines[index]`, through its closing parenthesis (a `@Suite` may span lines).
    private nonisolated static func attribute(at index: Int, in lines: [String]) -> String {
        attributeLines(at: index, in: lines).map { lines[$0].components(separatedBy: "//")[0] + "\n" }.joined()
    }

    /// The indices of the lines an attribute that starts at `lines[index]` spans.
    private nonisolated static func attributeLines(at index: Int, in lines: [String]) -> ClosedRange<Int> {
        var depth = 0
        var seenParen = false
        var i = index
        while i < lines.count {
            for character in lines[i].components(separatedBy: "//")[0] {
                if character == "(" { depth += 1; seenParen = true }
                if character == ")" { depth -= 1 }
            }
            if !seenParen || depth <= 0 { break }
            i += 1
        }
        return index...min(i, lines.count - 1)
    }

    private nonisolated static func isTopLevel(_ line: String) -> Bool { line.first.map { !$0.isWhitespace && $0 != "}" && $0 != "/" } ?? false }

    @Test("every @Suite in this target carries .registryIsolated, and every @Test sits in one")
    @concurrent nonisolated func everySuiteIsIsolated() async throws {
        let files = try await Self.sources()
        // Types declared with a @Suite, by name, and whether the attribute carries the trait.
        var suites: [String: Bool] = [:]
        var problems: [String] = []
        // An attribute on the declaration's line may hold one level of parentheses: `@Suite(.a, .timeLimit(.b)) struct S`.
        let declaration = try Regex(#"^(?:@\w+(?:\((?:[^()]|\([^()]*\))*\))?\s+)*(?:public |private |fileprivate )?(?:final )?(?:struct|class|enum|actor|extension) (\w+)"#)
        for file in files {
            var attributes = ""
            for (index, line) in file.lines.enumerated() {
                guard Self.isTopLevel(line) else { continue }
                if line.hasPrefix("@Suite") { attributes += Self.attribute(at: index, in: file.lines) }
                if line.hasPrefix("@"), try declaration.firstMatch(in: line) == nil { continue }
                if let match = try declaration.firstMatch(in: line), let name = match.output[1].substring {
                    if line.contains("extension ") {
                        attributes = ""
                    } else if attributes.contains("@Suite") {
                        suites[String(name)] = attributes.contains(".registryIsolated")
                        if suites[String(name)] == false { problems.append("\(file.name): @Suite on \(name) lacks .registryIsolated") }
                    }
                }
                attributes = ""
            }
        }
        // Each @Test must be inside a type the scan saw as an isolated @Suite (or an extension of one).
        for file in files {
            var current: String?
            for (index, line) in file.lines.enumerated() {
                if Self.isTopLevel(line), let match = try declaration.firstMatch(in: line) {
                    current = match.output[1].substring.map(String.init)
                } else if Self.isTopLevel(line), !line.hasPrefix("@") {
                    current = nil
                }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("@Test") else { continue }
                if line.hasPrefix("@Test") || suites[current ?? ""] != true {
                    problems.append("\(file.name):\(index + 1): @Test in \(current ?? "no type") which is not an @Suite with .registryIsolated")
                }
            }
        }
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
        #expect(!suites.isEmpty, "the scan found no suites in \(Self.targetDirectory.path)")
    }

    @Test("reevaluate, of SPIRegistry or of an SPIFeatures view, is called only from RegistrySwap, so every stub is checked against the lock or the view's owner")
    @concurrent nonisolated func swapsGoThroughRegistrySwap() async throws {
        var problems: [String] = []
        for file in try await Self.sources() where file.name != "RegistryIsolation.swift" {
            for (index, line) in file.lines.enumerated() where line.contains("reevaluate(") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                problems.append("\(file.name):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(problems.isEmpty, """
            use RegistrySwap.stub(_:in:) on a view from RegistrySwap.ownFeatures(), or RegistrySwap.stub / restore in a \
            .stubsRegistry test:
            \(problems.joined(separator: "\n"))
            """)
    }

    @Test("tests make SPIFeatures views only through RegistrySwap.ownFeatures(), so every stubbed view belongs to the case that made it")
    @concurrent nonisolated func viewsComeFromOwnFeatures() async throws {
        var problems: [String] = []
        for file in try await Self.sources() where file.name != "RegistryIsolation.swift" {
            for (index, line) in file.lines.enumerated() {
                let code = line.components(separatedBy: "//")[0]
                if code.contains("SPIFeatures(") || code.contains("SPIFeatures.init") {
                    problems.append("\(file.name):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(problems.isEmpty, "make a view with RegistrySwap.ownFeatures():\n\(problems.joined(separator: "\n"))")
    }

    @Test("a stub of a test's own view reaches that view alone; the registry, the process-wide view, a foreign view and a view kept from another case are refused")
    func ownViewStubs() async throws {
        let own = RegistrySwap.ownFeatures()
        let other = RegistrySwap.ownFeatures()
        RegistrySwap.stub(disabling: .cookieFlush, in: own)
        #expect(!own.isUsable(.cookieFlush) && own.isStubbed)
        #expect(SPIRegistry.isUsable(.cookieFlush) == SPIFeatures.processWide.isUsable(.cookieFlush))
        #expect(other.isUsable(.cookieFlush) == SPIRegistry.isUsable(.cookieFlush) && !other.isStubbed)
        RegistrySwap.expectUnstubbed()
        RegistrySwap.restore(own)
        #expect(!own.isStubbed && own.isUsable(.cookieFlush) == SPIRegistry.isUsable(.cookieFlush))

        withKnownIssue("the process-wide view is the registry") {
            RegistrySwap.stub(disabling: .cookieFlush, in: .processWide)
        }
        #expect(!SPIFeatures.processWide.isStubbed)
        // A view made outside any test case (no run clock) belongs to none, so no test may stub it.
        let unowned = RegistrySwap.$runClock.withValue(nil) { RegistrySwap.ownFeatures() }
        withKnownIssue("a view no case made") {
            RegistrySwap.stub(disabling: .cookieFlush, in: unowned)
        }
        #expect(!unowned.isStubbed)
        // A view made in another case: here, a run clock of its own stands in for that case.
        let otherCase = RunClock(mode: .shared, lockWait: .zero)
        let foreign = RegistrySwap.$runClock.withValue(otherCase) { RegistrySwap.ownFeatures() }
        withKnownIssue("a view of another case") {
            RegistrySwap.stub(disabling: .cookieFlush, in: foreign)
        }
        #expect(!foreign.isStubbed)
    }

    @Test("Swift Testing's .timeLimit is only the hang backstop on each @Suite; a test's budget is .runLimit, counted inside the lock")
    @concurrent nonisolated func budgetsAreRunLimits() async throws {
        let backstop = ".timeLimit(.hangBackstop)"
        var problems: [String] = []
        for file in try await Self.sources() {
            // The lines of top-level @Suite attributes; each attribute carries the backstop.
            var suiteLines = Set<Int>()
            for (index, line) in file.lines.enumerated() where Self.isTopLevel(line) && line.hasPrefix("@Suite") {
                suiteLines.formUnion(Self.attributeLines(at: index, in: file.lines))
                if !Self.attribute(at: index, in: file.lines).contains(backstop) {
                    problems.append("\(file.name):\(index + 1): @Suite without \(backstop)")
                }
            }
            // This file spells the rule's own strings; its @Suite was checked above.
            guard file.name != "RegistryIsolation.swift" else { continue }
            for (index, line) in file.lines.enumerated() {
                let code = line.components(separatedBy: "//")[0]
                let uses = code.components(separatedBy: ".timeLimit(").count - 1
                let backstops = suiteLines.contains(index) ? code.components(separatedBy: backstop).count - 1 : 0
                if uses > backstops || code.contains("TimeLimitTrait") {
                    problems.append("\(file.name):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(problems.isEmpty, """
            a test's budget is .runLimit(...), which counts only its own run; Swift Testing's .timeLimit also counts the wait \
            for the registry lock and stays only as \(backstop) on each @Suite (ofs-faf.38):
            \(problems.joined(separator: "\n"))
            """)
    }

    /// What the run limit's children saw.
    private final class Seen: Sendable {
        let canceled = Mutex(false)
        let expired = Mutex<[String]>([])
    }

    @Test("past its run limit a body is canceled, and the issue names the limit, the run and the lock wait; turn waits do not count")
    func runLimitFires() async throws {
        // A clock that waited 2.5 s for the lock: the run counts from its making, so a 0.5 s limit fires about 0.5 s on.
        let clock = RunClock(mode: .shared, lockWait: .milliseconds(2500))
        let started = ContinuousClock.now
        let seen = Seen()
        try await RunLimitTrait.enforce(.milliseconds(500), on: clock) {
            do { try await Task.sleep(for: .seconds(30)) } catch { seen.canceled.withLock { $0 = true } }
        } expired: { message in
            seen.expired.withLock { $0.append(message) }
        }
        let ended = started.duration(to: .now)
        let expired = seen.expired.withLock { $0 }
        #expect(expired.count == 1 && expired.allSatisfy { $0.hasPrefix("Run limit of 0.5 s exceeded")
                    && $0.contains("after waiting 2.5 s for the registry lock (shared) and 0.0 s for unstubbed's turn") }, "\(expired)")
        #expect(seen.canceled.withLock { $0 }, "the body was canceled")
        #expect(ended >= .milliseconds(450) && ended < .seconds(10), "ended after \(ended)")

        // The run clock stands still while the test waits for unstubbed's turn.
        let turned = RunClock(mode: .exclusive, lockWait: .zero)
        turned.turnWaitBegan()
        try await Task.sleep(for: .milliseconds(300))
        turned.turnWaitEnded()
        #expect(turned.turnWait >= .milliseconds(300) && turned.run < .milliseconds(200), "run \(turned.run), turn wait \(turned.turnWait)")

        // Within its limit a body's error comes through, and the limit does not expire.
        struct Thrown: Error {}
        let within = Seen()
        await #expect(throws: Thrown.self) {
            try await RunLimitTrait.enforce(.seconds(30), on: RunClock(mode: .shared, lockWait: .zero)) {
                throw Thrown()
            } expired: { message in
                within.expired.withLock { $0.append(message) }
            }
        }
        #expect(within.expired.withLock { $0.isEmpty })
    }

    @Test("a body that ignores the cancel is waited for, as Swift Testing waits for one past its .timeLimit")
    func runLimitWaitsForTheBody() async throws {
        let started = ContinuousClock.now
        let seen = Seen()
        try await RunLimitTrait.enforce(.milliseconds(300), on: RunClock(mode: .shared, lockWait: .zero)) {
            // A wait no cancel ends, without holding a thread.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) { continuation.resume() }
            }
        } expired: { message in
            seen.expired.withLock { $0.append(message) }
        }
        let ended = started.duration(to: .now)
        #expect(seen.expired.withLock { $0.count == 1 && $0[0].hasPrefix("Run limit of 0.3 s exceeded") }, "\(seen.expired.withLock { $0 })")
        #expect(ended >= .milliseconds(1150), "returned after \(ended), before the body did")
    }

    @Test("the lock's order: a leaving writer hands it to the next writer while readers wait out the chain, and readers are not held back for a waiting writer (ofs-faf.42)")
    func lockOrder() async throws {
        let gate = RegistrySwap.Gate()
        let order = Mutex<[String]>([])
        // Bounded waits, so a gate that orders otherwise fails the test instead of leaving it waiting on a task that never runs.
        func settle(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        }
        await gate.enter(.exclusive)
        Task { await gate.enter(.shared); order.withLock { $0.append("reader") } }
        Task { await gate.enter(.exclusive); order.withLock { $0.append("writer") } }
        try await settle { gate.waiting == (readers: 1, writers: 1) }
        try #require(gate.waiting == (readers: 1, writers: 1), "\(gate.waiting)")

        gate.leave(.exclusive)
        try await settle { !order.withLock { $0 }.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        try #require(order.withLock { $0 } == ["writer"], "the next writer goes first: \(order.withLock { $0 })")
        gate.leave(.exclusive)
        try await settle { order.withLock { $0 }.count == 2 }
        #expect(order.withLock { $0 } == ["writer", "reader"], "the queued reader goes when the chain ends")

        // While a reader holds it, a writer waits, and a reader that arrives then still goes in.
        Task { await gate.enter(.exclusive); order.withLock { $0.append("late writer") } }
        try await settle { gate.waiting.writers == 1 }
        await gate.enter(.shared)
        #expect(order.withLock { $0 } == ["writer", "reader"])
        gate.leave(.shared)
        gate.leave(.shared)
        try await settle { order.withLock { $0 }.count == 3 }
        #expect(order.withLock { $0 } == ["writer", "reader", "late writer"])
        gate.leave(.exclusive)
        #expect(gate.waiting == (readers: 0, writers: 0))
    }

    @Test("unstubbed's turns: up to their width hold one at once, the rest wait and go in the order they asked, each when a holder leaves (ofs-6e7)")
    func turnOrder() async throws {
        #expect((1...4).contains(RegistrySwap.turnWidth), "\(RegistrySwap.turnWidth)")
        let turns = RegistrySwap.Turns(width: 2)
        let order = Mutex<[String]>([])
        func settle(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        }
        await turns.enter()
        await turns.enter()
        #expect(turns.counts == (holders: 2, waiting: 0), "two hold a turn at once: \(turns.counts)")
        Task { await turns.enter(); order.withLock { $0.append("first") } }
        try await settle { turns.counts.waiting == 1 }
        Task { await turns.enter(); order.withLock { $0.append("second") } }
        try await settle { turns.counts.waiting == 2 }
        try #require(turns.counts == (holders: 2, waiting: 2) && order.withLock { $0 }.isEmpty, "\(turns.counts)")

        turns.leave()
        try await settle { !order.withLock { $0 }.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        #expect(order.withLock { $0 } == ["first"], "one leaving lets one in, the one that asked first: \(order.withLock { $0 })")
        #expect(turns.counts == (holders: 2, waiting: 1), "\(turns.counts)")
        turns.leave()
        try await settle { order.withLock { $0 }.count == 2 }
        #expect(order.withLock { $0 } == ["first", "second"])
        turns.leave()
        turns.leave()
        #expect(turns.counts == (holders: 0, waiting: 0), "\(turns.counts)")

        // Width 1 is one at a time.
        let single = RegistrySwap.Turns(width: 1)
        await single.enter()
        Task { await single.enter(); order.withLock { $0.append("third") } }
        try await settle { single.counts.waiting == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(order.withLock { $0 }.count == 2, "a second holder waits while one holds a turn of width 1")
        single.leave()
        try await settle { order.withLock { $0 }.count == 3 }
        single.leave()
        #expect(single.counts == (holders: 0, waiting: 0), "\(single.counts)")
    }

    @Test("a test marked .stubsRegistry runs alone, and stubs are checked", .stubsRegistry)
    func exclusiveTestRunsAlone() {
        #expect(RegistrySwap.held == .exclusive)
        RegistrySwap.expectUnstubbed()
    }

    @Test("a plain test holds the lock shared")
    func plainTestIsShared() {
        #expect(RegistrySwap.held == .shared)
    }
}
