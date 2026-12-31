import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// How long after a call into it a hidden page can still write the clipboard (ofs-vhe.35), on `clipboard-read-window.html`
/// in a real hidden tab, behind the suite's nets: the page probes activation and both write routes on its own, every
/// 50 ms on a timer and at most every 20 ms on a message loop, its carry chains keep any gesture page code is given, and
/// the test makes one call at a time and then stays out of the page for the whole window, since every call gives the page
/// a gesture. The page log is read once, after the last
/// window. Writes the page makes land on Offstage's private pasteboards; `Untouched` checks the real ones.
extension ClipboardTests {
    /// One call into the page and the window after it, with wall-clock times (the page's `Date.now()` is the same clock).
    struct WindowTrial {
        let kind: String
        let start: Double
        let end: Double
        /// When the test made its next call into the page (the next trial's start, or the log read).
        var windowEnd: Double = .infinity
        /// How long after the call's end the page's process was first seen suspended; nil if it was not, within the window.
        var suspendedAfterEnd: Double?
        /// The capture's count of writes read back, 600 ms after the end and at the window's end: writes after the call.
        var capturedAfterEnd = 0
        var capturedAtWindowEnd = 0
    }

    /// One probe as the page recorded it.
    struct WindowTick {
        let time: Double
        let source: String
        let isActive: Int
        let hasBeenActive: Int
        let execReturned: Int
        let copyHandlerRan: Int
        let writeText: Int

        var wrote: Bool { copyHandlerRan == 1 || writeText == 1 }
        /// The 50 ms timer or the fast message loop: page code that no call handed a gesture.
        var isTicker: Bool { source == "tick" || source == "m" }

        init?(_ value: Any) {
            guard let row = value as? [Any], row.count == 7, let time = row[0] as? Double, let source = row[1] as? String else { return nil }
            let int = { (index: Int) in (row[index] as? NSNumber)?.intValue ?? -2 }
            self.time = time
            self.source = source
            isActive = int(2)
            hasBeenActive = int(3)
            execReturned = int(4)
            copyHandlerRan = int(5)
            writeText = int(6)
        }
    }

    struct WindowLog {
        let ticks: [WindowTick]
        let hooks: [(time: Double, kind: String, active: Int)]
        let hasUserActivation: Bool
    }

    /// Wall-clock milliseconds since 1970, as `Date.now()` gives them in the page.
    static func wallClock() -> Double { Date().timeIntervalSince1970 * 1000 }

    /// Makes `call` into the page, then stays out of it for `window`, polling only the page's process state (no page
    /// call) and the capture's count.
    func windowTrial(_ kind: String, rig: Rig, window: Duration, call: () async throws -> Void) async throws -> WindowTrial {
        let start = Self.wallClock()
        try await call()
        var trial = WindowTrial(kind: kind, start: start, end: Self.wallClock())
        let ended = ContinuousClock.now
        let pid = try? SPIWebView(rig.view).webContentProcessIdentifier()
        var tookAfterEnd = false
        while ended.duration(to: .now) < window {
            if !tookAfterEnd, ended.duration(to: .now) >= .milliseconds(600) {
                trial.capturedAfterEnd = ClipboardCapture.shared.capturedCount
                tookAfterEnd = true
            }
            if trial.suspendedAfterEnd == nil, let pid,
               (try? SPIProcesses.webContentProcesses())?.first(where: { $0.pid == pid })?.state == .suspended {
                trial.suspendedAfterEnd = Self.wallClock() - trial.end
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        trial.capturedAtWindowEnd = ClipboardCapture.shared.capturedCount
        return trial
    }

    /// The page's log, read once all windows are over (this call gives the page a gesture too).
    func windowLog(_ rig: Rig) async throws -> WindowLog {
        let value = try await rig.page("return JSON.stringify({ ticks: window.__win.ticks, hooks: window.__win.hooks, ua: window.__win.hasUserActivation })")
        guard case .string(let text) = value, let data = text.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Issue.record("the page's log was not JSON: \(value)")
            return WindowLog(ticks: [], hooks: [], hasUserActivation: false)
        }
        let ticks = (object["ticks"] as? [Any] ?? []).compactMap(WindowTick.init)
        let hooks = (object["hooks"] as? [[Any]] ?? []).compactMap { row -> (Double, String, Int)? in
            guard row.count == 3, let time = row[0] as? Double, let kind = row[1] as? String else { return nil }
            return (time, kind, (row[2] as? NSNumber)?.intValue ?? -2)
        }
        return WindowLog(ticks: ticks, hooks: hooks, hasUserActivation: object["ua"] as? Bool ?? false)
    }

    /// What the page saw during and after one call, as a JSON object, and the two numbers the decision rests on: the latest
    /// tick after the end with activation, and with a write that went through (ms after the end; nil: none).
    static func analyze(_ trial: WindowTrial, _ log: WindowLog) -> (record: [String: Any], latestActive: Double?, latestWrite: Double?) {
        let during = log.ticks.filter { $0.time >= trial.start && $0.time <= trial.end }
        let after = log.ticks.filter { $0.time > trial.end && $0.time < trial.windowEnd }
        let ticker = after.filter(\.isTicker)
        let offset = { (tick: WindowTick) in tick.time - trial.end }
        let latestActive = after.filter { $0.isActive == 1 }.map(offset).max()
        let latestWrite = after.filter(\.wrote).map(offset).max()
        let rounded = { (value: Double?) -> Any in value.map { ($0 * 10).rounded() / 10 } ?? NSNull() }
        /// The largest gap from the end to the first probe of `source`, and between its probes, within the first `span` ms.
        func largestGap(_ source: String, within span: Double) -> Any {
            var previous = trial.end
            var largest: Double?
            for tick in after where tick.source == source && offset(tick) <= span {
                largest = max(largest ?? 0, tick.time - previous)
                previous = tick.time
            }
            return rounded(largest)
        }
        func summary(_ ticks: [WindowTick]) -> [String: Any] {
            [
                "probes": ticks.count,
                "active": ticks.filter { $0.isActive == 1 }.count,
                "execTrue": ticks.filter { $0.execReturned == 1 }.count,
                "copyHandlerRan": ticks.filter { $0.copyHandlerRan == 1 }.count,
                "writeTextResolved": ticks.filter { $0.writeText == 1 }.count,
                "writeTextPending": ticks.filter { $0.writeText == -1 }.count,
            ]
        }
        let hooks = log.hooks.filter { $0.time >= trial.start && $0.time < trial.windowEnd }
            .map { "\($0.kind)@\(Int(($0.time - trial.end).rounded()))ms\($0.active == 1 ? "+active" : "")" }
        let record: [String: Any] = [
            "kind": trial.kind,
            "durationMs": rounded(trial.end - trial.start),
            "windowMs": rounded(trial.windowEnd.isFinite ? trial.windowEnd - trial.end : nil),
            "during": summary(during),
            "duringTickerActive": during.filter { $0.isTicker && $0.isActive == 1 }.count,
            "after": summary(after),
            "afterChains": summary(after.filter { !$0.isTicker }),
            "latestActiveAfterEndMs": rounded(latestActive),
            "latestWriteAfterEndMs": rounded(latestWrite),
            "firstTickAfterEndMs": rounded(ticker.first.map(offset)),
            "lastTickAfterEndMs": rounded(ticker.last.map(offset)),
            "fastProbesAfterEnd": after.filter { $0.source == "m" }.count,
            "maxFastGapFirst1sMs": largestGap("m", within: 1_000),
            "maxTimerGapFirst1sMs": largestGap("tick", within: 1_000),
            "suspendedAfterEndMs": rounded(trial.suspendedAfterEnd),
            "capturedWritesAfterEnd": trial.capturedAtWindowEnd - trial.capturedAfterEnd,
            "hooks": hooks,
        ]
        return (record, latestActive, latestWrite)
    }

    static func jsonLine(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "\(object)" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The measurement (opt-in, about 4.5 minutes): `OFFSTAGE_MEASURE_CLIPBOARD_READ=1 scripts/swiftpm.zsh test --filter
    /// 'ClipboardTests/readWindowMeasurement'`. After 20 s with no call, seven pure reads (snapshot, text and markdown) and
    /// five controls (an evaluate that only returns, two evaluates that hand the page's carry chains their gesture, two
    /// trusted clicks on a plain button the page's own listeners see), each followed by 20 s with no call. One
    /// `CLIPBOARD-READ-WINDOW` JSON line per trial and a `CLIPBOARD-READ-WINDOW-SUMMARY` line per call kind. The page's
    /// timers are unthrottled for the run, and its message loop, which timer throttling does not slow, probes at most every
    /// 20 ms. The page's process is still suspended about 1 s after each call (`suspendedAfterEndMs`; measured 0.8 to
    /// 1.2 s), and its probes then stop until the next call resumes it, so a window shows what the page could do while it
    /// ran. The controls must show a write after their end, or the test fails: the measurement could not see one.
    @Test("measure: how long after a pure read, an evaluate and a click the page can still write the clipboard",
          .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_CLIPBOARD_READ"] == "1"), .runLimit(.minutes(6)))
    func readWindowMeasurement() async throws {
        let rig = try await Rig.make(page: "clipboard-read-window.html")
        let preferences = rig.view.configuration.preferences
        let unthrottled = TimerThrottlingLeases.acquire(preferences)
        defer { if unthrottled { TimerThrottlingLeases.release(preferences) } }
        let window: Duration = .milliseconds(20_300)
        try await Task.sleep(for: .seconds(20))

        var trials: [WindowTrial] = []
        let reads: [(String, ReadMode)] = [("read-snapshot", .snapshot), ("read-text", .text), ("read-snapshot", .snapshot),
                                           ("read-text", .text), ("read-snapshot", .snapshot), ("read-text", .text),
                                           ("read-markdown", .markdown)]
        for (kind, mode) in reads {
            trials.append(try await windowTrial(kind, rig: rig, window: window) {
                _ = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(20))
            })
        }
        let plain = try rig.ref("Plain button")
        let controls: [(String, () async throws -> Void)] = [
            ("evaluate-plain", { _ = try await rig.page("return 1") }),
            ("evaluate-carry", { _ = try await rig.page("window.__win.carry('evaluate'); return 1") }),
            ("click", { _ = try await rig.perform(.click(.ref(plain))) }),
            ("evaluate-carry", { _ = try await rig.page("window.__win.carry('evaluate'); return 1") }),
            ("click", { _ = try await rig.perform(.click(.ref(plain))) }),
        ]
        for (kind, call) in controls {
            trials.append(try await windowTrial(kind, rig: rig, window: window, call: call))
        }
        for index in trials.indices { trials[index].windowEnd = index + 1 < trials.count ? trials[index + 1].start : Self.wallClock() }
        let log = try await windowLog(rig)

        var byKind: [String: (trials: Int, active: [Double], write: [Double], firstTick: [Double], lastTick: [Double], suspended: Int)] = [:]
        for (index, trial) in trials.enumerated() {
            let (record, latestActive, latestWrite) = Self.analyze(trial, log)
            var line = record
            line["trial"] = index + 1
            print("CLIPBOARD-READ-WINDOW \(Self.jsonLine(line))")
            var entry = byKind[trial.kind] ?? (0, [], [], [], [], 0)
            entry.trials += 1
            if let latestActive { entry.active.append(latestActive) }
            if let latestWrite { entry.write.append(latestWrite) }
            let probes = log.ticks.filter { $0.isTicker && $0.time > trial.end && $0.time < trial.windowEnd }
            if let first = probes.first { entry.firstTick.append(first.time - trial.end) }
            if let last = probes.last { entry.lastTick.append(last.time - trial.end) }
            if trial.suspendedAfterEnd != nil { entry.suspended += 1 }
            byKind[trial.kind] = entry
        }
        for kind in byKind.keys.sorted() {
            guard let entry = byKind[kind] else { continue }
            let maximum = { (values: [Double]) -> Any in values.max().map { $0.rounded() } ?? NSNull() }
            let summary: [String: Any] = [
                "kind": kind, "trials": entry.trials,
                "trialsWithActivationAfterEnd": entry.active.count, "maxLatestActiveAfterEndMs": maximum(entry.active),
                "trialsWithWriteAfterEnd": entry.write.count, "maxLatestWriteAfterEndMs": maximum(entry.write),
                "maxFirstTickAfterEndMs": maximum(entry.firstTick),
                "minLastTickAfterEndMs": entry.lastTick.min().map { $0.rounded() } ?? NSNull(),
                "trialsSuspendedInWindow": entry.suspended,
                "timersUnthrottled": unthrottled, "userActivationAPI": log.hasUserActivation,
            ]
            print("CLIPBOARD-READ-WINDOW-SUMMARY \(Self.jsonLine(summary))")
        }
        // The controls must show a write after their end, or the measurement could not see one.
        #expect(byKind["evaluate-carry"]?.write.count == 2, "an evaluate that hands the page its gesture showed no write after its end")
        #expect(byKind["click"]?.write.count == 2, "a trusted click showed no write after its end")
        await rig.finish()
    }
}

// MARK: The candidate rule (ofs-vhe.35)

extension ClipboardTests {
    /// The always-on check of the measurement's conclusion, short: after a pure read the page sees no activation and
    /// cannot write, while its probes run on until its process is suspended; an evaluate that hands the page its gesture
    /// shows a write after its end, so the probes can see one. If WebKit ever lets a read's gesture outlive the read, this
    /// fails, and `ClipboardCapture.readGrace` must be measured again.
    @Test("after a pure read ends the page has no activation and cannot write; after an evaluate that hands it the gesture it can",
          .runLimit(.minutes(1)))
    func readWindowCheck() async throws {
        let rig = try await Rig.make(page: "clipboard-read-window.html")
        let preferences = rig.view.configuration.preferences
        let unthrottled = TimerThrottlingLeases.acquire(preferences)
        defer { if unthrottled { TimerThrottlingLeases.release(preferences) } }
        try await Task.sleep(for: .seconds(2))
        let window: Duration = .seconds(2)
        var trials = [
            try await windowTrial("read-snapshot", rig: rig, window: window) { _ = try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(20)) },
            try await windowTrial("read-text", rig: rig, window: window) { _ = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20)) },
            try await windowTrial("evaluate-carry", rig: rig, window: window) { _ = try await rig.page("window.__win.carry('evaluate'); return 1") },
        ]
        for index in trials.indices { trials[index].windowEnd = index + 1 < trials.count ? trials[index + 1].start : Self.wallClock() }
        let log = try await windowLog(rig)
        for trial in trials {
            let (record, latestActive, latestWrite) = Self.analyze(trial, log)
            print("CLIPBOARD-READ-WINDOW-CHECK \(Self.jsonLine(record))")
            let after = log.ticks.filter { $0.isTicker && $0.time > trial.end && $0.time < trial.windowEnd }
            if trial.kind.hasPrefix("read") {
                #expect(after.count >= 5, "\(trial.kind): the page ran no probes after the read's end, so nothing was measured")
                #expect(latestActive == nil, "\(trial.kind): activation \(latestActive ?? 0) ms after the read's end")
                #expect(latestWrite == nil, "\(trial.kind): a write \(latestWrite ?? 0) ms after the read's end")
                #expect(trial.capturedAtWindowEnd == trial.capturedAfterEnd, "\(trial.kind): the capture read writes back after the read's end")
                #expect(!log.hooks.contains { $0.time >= trial.start && $0.time < trial.windowEnd }, "\(trial.kind): a page listener ran during the read")
            } else {
                #expect(latestWrite != nil, "the evaluate that hands the page its gesture showed no write after its end")
            }
        }
        await rig.finish()
    }

    /// The rule itself, on a sink with no page call made: how long each kind of call counts after its end.
    @Test("a read counts while open and for readGrace after; a failed read, one that left a script call behind, and a call that may act count for activityWindow",
          .runLimit(.minutes(1)))
    func callKinds() async throws {
        let untouched = Untouched()
        let sink = ClipboardCapture.shared.register(label: "call-kinds")
        sink.setHasPages(true)
        defer { sink.setHasPages(false) }
        let grace = ClipboardCapture.readGrace
        let window = ClipboardCapture.activityWindow
        let step: Duration = .milliseconds(100)

        let read = sink.beginCall(.read)
        #expect(sink.couldWrite(at: .now + window + .seconds(60)), "an open read counts however long it runs")
        sink.endCall(read)
        var ended = ContinuousClock.now
        #expect(sink.couldWrite(at: ended + grace - step))
        #expect(!sink.couldWrite(at: ended + grace + step), "a read counted past readGrace")

        let failed = sink.beginCall(.read)
        sink.endCall(failed, failed: true)
        ended = .now
        #expect(sink.couldWrite(at: ended + window - step), "a failed read counts as a call that may act")
        #expect(!sink.couldWrite(at: ended + window + step))

        // A callback the read stopped waiting for, through awaitCallback's observer, as whileUnblocked wires it.
        let leaving = sink.beginCall(.read)
        var heard: [String] = []
        let observer: @MainActor @Sendable (String) -> Void = { [weak sink] _ in sink?.leftCallPending(leaving) }
        try await CallbackTimeouts.$observer.withValue(observer) {
            let swallowed: Int? = try? await awaitCallback("never answered", timeout: .milliseconds(20)) { (_: @escaping @Sendable (Int) -> Void) in }
            heard.append(swallowed == nil ? "timed out" : "answered")
            _ = try await awaitCallback("answered", timeout: .seconds(5)) { done in done(1) }
        }
        #expect(heard == ["timed out"])
        sink.endCall(leaving)
        ended = .now
        #expect(sink.couldWrite(at: ended + window - step), "a read that left a script call behind counts as a call that may act")

        // A script call left behind after its call ended counts from when Offstage stopped waiting.
        let late = sink.beginCall(.read)
        sink.endCall(late)
        sink.leftCallPending(late)
        #expect(sink.couldWrite(at: .now + window - step))

        let act = sink.beginCall()
        sink.endCall(act)
        ended = .now
        #expect(sink.couldWrite(at: ended + window - step))
        #expect(!sink.couldWrite(at: ended + window + step))
        untouched.check()
    }

    /// Two sessions working in turn (the case the narrowed rule is for): one only reads and is done; the other's action
    /// then writes the clipboard within `activityWindow` of that read. The write is the actor's alone, and the reader is
    /// told of nothing.
    @Test("two sessions in turn: a write after another session's read ended goes to the writer, and the reader hears of nothing",
          .runLimit(.minutes(1)))
    func twoSessionsInTurn() async throws {
        let engine = WebKitEngine()
        let server = try await ClipboardServer.start()
        let untouched = Untouched()
        let reader = try await Rig.make(engine: engine, server: server, untouched: untouched, page: "clipboard-read-window.html?ticker=off")
        let readerNavigated = ContinuousClock.now
        let writer = try await Rig.make(engine: engine, server: server, untouched: untouched, page: "clipboard-read-window.html?ticker=off")
        try await writer.read()
        let copy = try writer.ref("Copy now")
        // The reader's navigation may act, so it counts for the activity window: wait it out, so that the reader's read
        // alone decides.
        try await Task.sleep(until: readerNavigated + ClipboardCapture.activityWindow + .milliseconds(500), clock: .continuous)

        try await reader.read()
        let readEnded = ContinuousClock.now
        try await Task.sleep(for: ClipboardCapture.readGrace + .milliseconds(500))
        let acted = ContinuousClock.now
        let outcome = try await writer.perform(.click(.ref(copy)))
        #expect(readEnded.duration(to: acted) < ClipboardCapture.activityWindow, "the write came too late to test the narrowing")
        let readerNotices = try await reader.engine.takePageNotices(in: reader.session)
        let writerNotices = try await writer.engine.takePageNotices(in: writer.session)
        print("CLIPBOARD-RECORD in turn: the write \(Self.milliseconds(readEnded.duration(to: acted))) ms after the read's end; "
            + "writer's outcome \(outcome.clipboardWrites), writer's notices \(writerNotices.clipboardWrites) withheld \(writerNotices.withheldClipboardWrites); "
            + "reader's notices \(readerNotices.clipboardWrites) withheld \(readerNotices.withheldClipboardWrites)")
        #expect(outcome.clipboardWrites.map(\.text) == ["fx-clip-window-button"])
        #expect(writerNotices.clipboardWrites.isEmpty && writerNotices.withheldClipboardWrites == 0)
        #expect(readerNotices.clipboardWrites.isEmpty && readerNotices.withheldClipboardWrites == 0, "the reader was told of the writer's copy")

        // The reverse: an evaluate may act, so it counts for the whole activity window, not readGrace.
        _ = try await reader.page("return 1")
        let evaluated = ContinuousClock.now
        try await Task.sleep(for: ClipboardCapture.readGrace + .milliseconds(500))
        let afterEvaluate = try await writer.perform(.click(.ref(copy)))
        #expect(evaluated.duration(to: .now) < ClipboardCapture.activityWindow, "the write came too late to test the evaluate")
        let readerLater = try await reader.engine.takePageNotices(in: reader.session)
        let writerLater = try await writer.engine.takePageNotices(in: writer.session)
        #expect(afterEvaluate.clipboardWrites.isEmpty, "the write was given to the writer soon after the reader's evaluate")
        #expect(writerLater.withheldClipboardWrites == 1 && readerLater.withheldClipboardWrites == 1,
                "a write after another session's evaluate was not withheld from both")
        await writer.finish()
        await reader.finish()
        server.stop()
    }

    /// A read still counts while it is open, and a read that failed counts as a call that may act: a write another
    /// session's page makes meanwhile stays withheld from both. The reader's page keeps its main thread busy for 10 s from
    /// 16.5 s after it loaded (past its navigation's activity window), so a read sent then stays open while the other
    /// session acts, and a read with a 6 s timeout fails at its timeout, whatever the load: the page cannot answer while
    /// it is busy. The failed read leaves its script queued in WebKit.
    @Test("a write while another session's read is open, or soon after its read failed, is withheld from both",
          .runLimit(.minutes(1)))
    func writeDuringOpenRead() async throws {
        let engine = WebKitEngine()
        let server = try await ClipboardServer.start()
        let untouched = Untouched()
        let reader = try await Rig.make(engine: engine, server: server, untouched: untouched,
                                        page: "clipboard-read-window.html?ticker=off&busyAt=16500&busyFor=10000")
        let readerNavigated = ContinuousClock.now
        let writer = try await Rig.make(engine: engine, server: server, untouched: untouched, page: "clipboard-read-window.html?ticker=off")
        try await writer.read()
        let copy = try writer.ref("Copy now")
        try await Task.sleep(until: readerNavigated + ClipboardCapture.activityWindow + .seconds(2), clock: .continuous)

        // Open: the read waits for the busy page while the writer acts, and fails at its timeout.
        let readStarted = ContinuousClock.now
        async let pendingRead = Self.failure(of: reader.engine, tab: reader.tab, timeout: .seconds(6))
        try await Task.sleep(for: .milliseconds(500))
        let actStarted = ContinuousClock.now
        let whileOpen = try await writer.perform(.click(.ref(copy)))
        let actEnded = ContinuousClock.now
        let readFailure = await pendingRead
        let readEnded = ContinuousClock.now
        let readerFirst = try await reader.engine.takePageNotices(in: reader.session)
        let writerFirst = try await writer.engine.takePageNotices(in: writer.session)
        print("CLIPBOARD-RECORD during an open read: read \(Self.milliseconds(readStarted.duration(to: readEnded))) ms, the action from "
            + "\(Self.milliseconds(readStarted.duration(to: actStarted))) to \(Self.milliseconds(readStarted.duration(to: actEnded))) ms into it; "
            + "writer's outcome \(whileOpen.clipboardWrites), withheld: writer \(writerFirst.withheldClipboardWrites), reader \(readerFirst.withheldClipboardWrites)")
        if case .timedOut = readFailure {} else { Issue.record("the read of a busy page did not time out: \(String(describing: readFailure))") }
        #expect(actEnded < readEnded, "the read ended before the action did, so the write may have come after it")
        #expect(whileOpen.clipboardWrites.isEmpty, "the write was given to the writer while the reader's read was open")
        #expect(writerFirst.clipboardWrites.isEmpty && writerFirst.withheldClipboardWrites == 1)
        #expect(readerFirst.clipboardWrites.isEmpty && readerFirst.withheldClipboardWrites == 1)

        // Failed: the read that just timed out counts as a call that may act, for the whole activity window.
        let failedAt = readEnded
        try await Task.sleep(for: ClipboardCapture.readGrace + .milliseconds(500))
        let afterFailed = try await writer.perform(.click(.ref(copy)))
        let readerSecond = try await reader.engine.takePageNotices(in: reader.session)
        let writerSecond = try await writer.engine.takePageNotices(in: writer.session)
        print("CLIPBOARD-RECORD after a failed read: the write \(Self.milliseconds(failedAt.duration(to: .now))) ms after it; writer's outcome "
            + "\(afterFailed.clipboardWrites), withheld: writer \(writerSecond.withheldClipboardWrites), reader \(readerSecond.withheldClipboardWrites)")
        #expect(afterFailed.clipboardWrites.isEmpty, "the write was given to the writer soon after the reader's read failed")
        #expect(writerSecond.withheldClipboardWrites == 1 && readerSecond.withheldClipboardWrites == 1)
        await writer.finish()
        await reader.finish()
        server.stop()
    }

    /// What a text read of `tab` fails with, nil when it returned.
    static func failure(of engine: WebKitEngine, tab: TabID, timeout: Duration) async -> EngineError? {
        do {
            _ = try await engine.read(tab, as: .text, timeout: timeout)
            return nil
        } catch {
            return error
        }
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int((Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15).rounded())
    }
}
