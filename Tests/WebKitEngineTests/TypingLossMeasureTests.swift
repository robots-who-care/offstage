import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The measurement behind ofs-03s (docs/architecture.md, "Text entry", "Typing in each hosting mode"): a 31-character
/// value with mixed case, digits, symbols and an @, typed into the fields of `typing-handlers.html` (handlers that
/// reformat, debounce, move the caret, re-render, take the focus away for a moment or for one key, swap the field for
/// another, or write a stale value back) in each hosting mode, by three paths: the probe's `type` (an SPI click at the
/// field, then one key press per character with no focus check), the product's per-key fill, and the product's automatic
/// fill. A line's `short-reported` counts fills whose report says the value is short (`TextEntryReport.isShort`), and
/// `silent-short` the fills that left fewer characters than the value with a report that does not say so. Opt-in:
/// `OFFSTAGE_MEASURE_TYPING=1 scripts/swiftpm.zsh test --filter TypingLossMeasureTests` (`OFFSTAGE_TYPING_RUNS`, default
/// 20 runs per cell; `OFFSTAGE_TYPING_FIELDS`, field ids, and `OFFSTAGE_TYPING_PATHS`, for some only). One test case per
/// mode and path, each in a fresh tab. It prints one line per cell, prefixed `TYPING-MEASURE`. Every window stays off
/// every display (`HostingModeRig`); nothing is submitted and no clipboard is touched.
@MainActor
@Suite("Typing loss measurements", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_TYPING"] == "1"), .registryIsolated,
       .timeLimit(.hangBackstop))
struct TypingLossMeasureTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// 31 characters: mixed case, digits, `.`, `-`, `_`, `+`, `!` and an @.
    static let value = "Kq7.Maple-fox_2+Wr!@Ex4mple.org"
    static let fields: [(id: String, label: String)] = [
        ("plain", "Plain field"), ("reformat", "Reformat field"), ("debounce", "Debounce field"), ("caret", "Caret field"),
        ("rerender", "Rerender field"), ("rerender-async", "Async rerender field"), ("focus-blip", "Focus blip field"),
        ("stale", "Stale write-back field"), ("bounce", "Bounce field"), ("swap", "Swap field"),
    ]
    enum Path: String, CaseIterable { case probeType = "probe-type", perKey = "fill-per-key", automatic = "fill-automatic" }

    static var runs: Int { Int(ProcessInfo.processInfo.environment["OFFSTAGE_TYPING_RUNS"] ?? "") ?? 20 }

    /// The field's value once the page's handlers are done: polled until it equals the value, else after 1.5 s (a hidden
    /// page's timers run late).
    private static func settledValue(_ rig: HostingModeRig, _ id: String) async throws -> String {
        let started = ContinuousClock.now
        var value = ""
        repeat {
            value = try await rig.page("return window.__th.value(\(Self.quoted(id)))") as? String ?? "?"
            if value == Self.value { return value }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now - started < .milliseconds(1500)
        return value
    }

    private static func quoted(_ text: String) -> String { "'" + text + "'" }

    /// The characters of `value` missing from `shown`, as `index:char`, when `shown` is `value` with characters left out.
    private static func missing(from shown: String) -> String {
        let expected = Array(Self.value)
        var lost: [String] = []
        var index = 0
        for character in shown {
            while index < expected.count, expected[index] != character {
                lost.append("\(index):\(expected[index])")
                index += 1
            }
            guard index < expected.count else { return "not-a-subsequence" }
            index += 1
        }
        while index < expected.count {
            lost.append("\(index):\(expected[index])")
            index += 1
        }
        return lost.joined(separator: ",")
    }

    /// The fields to measure: all, or those `OFFSTAGE_TYPING_FIELDS` names (ids, comma-separated).
    static var measuredFields: [(id: String, label: String)] {
        guard let names = ProcessInfo.processInfo.environment["OFFSTAGE_TYPING_FIELDS"]?.split(separator: ",").map(String.init),
              !names.isEmpty else { return fields }
        return fields.filter { names.contains($0.id) }
    }

    /// Whether to measure `path`: every path, or those `OFFSTAGE_TYPING_PATHS` names (comma-separated).
    static func measures(_ path: Path) -> Bool {
        guard let names = ProcessInfo.processInfo.environment["OFFSTAGE_TYPING_PATHS"], !names.isEmpty else { return true }
        return names.split(separator: ",").contains { $0 == path.rawValue }
    }

    /// One mode and path: the rig is stopped (its parking window closed) even when the run limit cancels the test.
    private func measure(_ mode: HostingModeRig.Mode, _ path: Path) async throws {
        guard Self.measures(path) else { return }
        let rig = try await HostingModeRig.open(mode, label: "typing-\(mode.rawValue)", firstPage: "typing-handlers.html") { engine in
            engine.inputRouter = .spiOnly
        }
        do {
            try await measure(rig, mode, path)
        } catch {
            await rig.stop()
            throw error
        }
        rig.checkUnseen(mode.rawValue)
        await rig.stop()
    }

    private func measure(_ rig: HostingModeRig, _ mode: HostingModeRig.Mode, _ path: Path) async throws {
        for field in Self.measuredFields {
            var whole = 0, verified = 0, reportedMismatch = 0, changedAfter = 0, failed = 0, reportedShort = 0, silentShort = 0
            var samples: [String] = []
            for run in 0..<Self.runs {
                _ = try await rig.page("return window.__th.reset()")
                var outcomeNote = ""
                var textEntry: TextEntryReport?
                do {
                    switch path {
                    case .probeType:
                        let point = try await rig.page("return window.__th.point(\(Self.quoted(field.id)))") as? [String: Any] ?? [:]
                        let x = (point["x"] as? NSNumber)?.doubleValue ?? 0, y = (point["y"] as? NSNumber)?.doubleValue ?? 0
                        _ = try await rig.engine.perform(.click(.point(x: x, y: y)), in: rig.tab, timeout: .seconds(10))
                        _ = try await rig.engine.perform(.press(keys: Self.value, target: nil), in: rig.tab, timeout: .seconds(30))
                    case .perKey, .automatic:
                        let outcome = try await rig.engine.perform(
                            .fill(.role("textbox", name: field.label, exact: true), text: Self.value, replacing: true,
                                  entry: path == .perKey ? .perKey : .automatic),
                            in: rig.tab, timeout: .seconds(30))
                        textEntry = outcome.textEntry
                    }
                } catch {
                    failed += 1
                    outcomeNote = "error: \(error)"
                }
                let shown = try await Self.settledValue(rig, field.id)
                if shown == Self.value { whole += 1 }
                if let textEntry {
                    if textEntry.verified { verified += 1 }
                    if textEntry.mismatch != nil { reportedMismatch += 1 }
                    if textEntry.verified, shown != Self.value { changedAfter += 1 }
                    if textEntry.isShort { reportedShort += 1 }
                    if shown.count < Self.value.count, !textEntry.isShort { silentShort += 1 }
                    outcomeNote += " entry=\(textEntry.entry.rawValue) verified=\(textEntry.verified)"
                        + (textEntry.mismatch.map { " cause=\($0.cause)" } ?? "")
                        + (textEntry.unreadable.map { " unreadable=\($0)" } ?? "")
                        + (textEntry.stopped.map { " stopped=\($0.typed)/\($0.characters)" } ?? "")
                }
                if shown != Self.value, samples.count < 4 {
                    samples.append("run\(run + 1){len=\(shown.count) missing=\(Self.missing(from: shown)) shown=\(shown)\(outcomeNote)}")
                }
            }
            print("TYPING-MEASURE mode=\(mode.rawValue) path=\(path.rawValue) field=\(field.id) runs=\(Self.runs) whole=\(whole) "
                + "verified=\(verified) mismatch-reported=\(reportedMismatch) short-reported=\(reportedShort) silent-short=\(silentShort) "
                + "verified-then-changed=\(changedAfter) errors=\(failed) samples=\(samples)")
        }
    }

    @Test("measure: typing into handler fields in a hidden tab", .runLimit(.minutes(14)), arguments: Path.allCases)
    func hidden(_ path: Path) async throws { try await measure(.hidden, path) }

    @Test("measure: typing into handler fields in a tab parked offscreen with occlusion detection on (the probe's config b)",
          .runLimit(.minutes(14)), .runsAlone, arguments: Path.allCases)
    func parked(_ path: Path) async throws { try await measure(.parked, path) }

    @Test("measure: typing into handler fields in a live tab", .runLimit(.minutes(14)), .runsAlone, arguments: Path.allCases)
    func live(_ path: Path) async throws { try await measure(.live, path) }
}
