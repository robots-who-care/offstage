import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Text entry into fields whose input handlers do what sign-in pages do on each key (ofs-03s; docs/architecture.md, "Text
/// entry", "Typing in each hosting mode"), in a hidden tab, on `typing-handlers.html`: every character arrives, or the fill
/// reports the value as short. The 20-run measurement in each hosting mode is `TypingLossMeasureTests` (opt-in). Hidden
/// views only; nothing is submitted.
@MainActor
@Suite("Typing into handler fields", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct TypingHandlerTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// The measurement's value: 31 characters, mixed case, digits, `.`, `-`, `_`, `+`, `!` and an @.
    static let value = TypingLossMeasureTests.value

    private func rig() async throws -> HostingModeRig {
        try await HostingModeRig.open(.hidden, label: "typing-handlers", firstPage: "typing-handlers.html") { engine in
            engine.inputRouter = .spiOnly
        }
    }

    private func fill(_ rig: HostingModeRig, _ label: String, _ text: String, entry: TextEntryMode,
                      sensitivity: ActionSensitivity = .ordinary) async throws -> ActionOutcome {
        try await rig.engine.perform(.fill(.role("textbox", name: label, exact: true), text: text, replacing: true, entry: entry),
                                     sensitivity: sensitivity, in: rig.tab, timeout: .seconds(30))
    }

    /// The field's value once the page's handlers are done with it: polled until it equals `expected`, else after 1.5 s.
    private func settled(_ rig: HostingModeRig, _ id: String, expected: String) async throws -> String {
        let started = ContinuousClock.now
        var value = ""
        repeat {
            value = try await rig.page("return window.__th.value('\(id)')") as? String ?? "?"
            if value == expected { return value }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now - started < .milliseconds(1500)
        return value
    }

    /// For an entry that ended because the focus left the field: the longest the focus-blip field's page kept the focus
    /// away (the fixture's own record, `__th.blips()`, in ms) when that was past the entry's `focusReturnWait`, else nil.
    /// The page means to take the focus back 10 ms after each blur, but its timer is the web process's, and under load
    /// it fired late enough that the entry, rightly, reported the focus as having left (ofs-w0s: 16 of 31 keys, in a full
    /// run, passing alone). Such a run shows nothing about the value arriving whole, so the caller types it again; an
    /// entry that gave up on a blur the page ended in time still fails.
    private func focusAwayPastTheWait(_ rig: HostingModeRig, _ outcome: ActionOutcome) async throws -> Int? {
        guard case .focusLeft? = outcome.textEntry?.mismatch?.cause else { return nil }
        let blips = (try await rig.page("return window.__th.blips()") as? [NSNumber] ?? []).map(\.doubleValue)
        guard let longest = blips.max(), longest >= Double(MainActorLag.milliseconds(ReaderBridge.focusReturnWait)) else { return nil }
        return Int(longest.rounded())
    }

    @Test("per key and automatic: the value arrives whole and verified into fields that reformat, debounce, move the caret, re-render (in the handler or on a timer) or lose the focus for a moment",
          .runLimit(.minutes(3)))
    func arrivesWhole() async throws {
        let rig = try await rig()
        let fields = [("plain", "Plain field"), ("reformat", "Reformat field"), ("debounce", "Debounce field"), ("caret", "Caret field"),
                      ("rerender", "Rerender field"), ("rerender-async", "Async rerender field"), ("focus-blip", "Focus blip field")]
        for (id, label) in fields {
            for entry in [TextEntryMode.perKey, .automatic] {
                for run in 1...2 {
                    var attempt = 1
                    while true {
                        _ = try await rig.page("return window.__th.reset()")
                        let outcome = try await fill(rig, label, Self.value, entry: entry)
                        let shown = try await settled(rig, id, expected: Self.value)
                        if id == "focus-blip", attempt < 3, let away = try await focusAwayPastTheWait(rig, outcome) {
                            print("TYPING-RECORD focus-blip \(entry.rawValue) run \(run) attempt \(attempt): the page kept the focus away "
                                + "\(away) ms, past the \(ReaderBridge.focusReturnWait) the entry waits; typed again")
                            attempt += 1
                            continue
                        }
                        #expect(outcome.textEntry?.verified == true && shown == Self.value,
                                "\(id) \(entry.rawValue) run \(run): shown \(shown.count) characters, \(String(describing: outcome.textEntry)), \(outcome.summary ?? "nil")")
                        break
                    }
                }
            }
        }
        rig.checkUnseen("arrives whole")
        await rig.stop()
    }

    @Test("per key: a field the page replaces with its copy on each key is followed to the copy; the original is left behind",
          .runLimit(.minutes(1)))
    func followsCopy() async throws {
        let rig = try await rig()
        _ = try await rig.page("return window.__th.reset()")
        let outcome = try await fill(rig, "Rerender field", "fx-Copy-42", entry: .perKey)
        #expect(outcome.textEntry == TextEntryReport(entry: .perKey, verified: true, fieldKind: .input), "\(String(describing: outcome.textEntry))")
        #expect(outcome.summary?.hasPrefix("Typed 10 keys into the field") == true, "\(outcome.summary ?? "nil")")
        #expect(try await rig.page("return window.__th.events('rerender')") as? Int == 10)
        await rig.stop()
    }

    @Test("per key: a key the page sends to another element is canceled there and typed again once the focus is back",
          .runLimit(.minutes(1)))
    func retypesCanceledKey() async throws {
        let rig = try await rig()
        _ = try await rig.page("return window.__th.reset()")
        let outcome = try await fill(rig, "Bounce field", "abcdef", entry: .perKey)
        #expect(outcome.textEntry?.verified == true, "\(String(describing: outcome.textEntry))")
        #expect(outcome.summary?.contains("canceled 1 key that reached another element, and typed it again once the focus was back") == true,
                "\(outcome.summary ?? "nil")")
        #expect(try await rig.page("return window.__th.value('bounce')") as? String == "abcdef")
        #expect(try await rig.page("return document.getElementById('bounce-target').value") as? String == "", "the bounce target got nothing")
        await rig.stop()
    }

    @Test("per key: a field the page swaps for a different one stops the typing; the report says how many keys went in, the value is short, and a secret fails",
          .runLimit(.minutes(1)))
    func swappedFieldIsShort() async throws {
        let rig = try await rig()
        _ = try await rig.page("return window.__th.reset()")
        let outcome = try await fill(rig, "Swap field", "fx-Swap-77", entry: .perKey)
        let report = try #require(outcome.textEntry)
        #expect(report.verified == false && report.unreadable == .replaced && report.mismatch == nil, "\(report)")
        #expect(report.stopped == TextEntryReport.Stopped(typed: 1, characters: 10), "\(report)")
        #expect(report.isShort)
        #expect(try await rig.page("return window.__th.value('swap')") as? String == "f", "no key went to the new field")

        _ = try await rig.page("return window.__th.reset()")
        do {
            _ = try await fill(rig, "Swap field", "fx-Swap-Secret-5", entry: .perKey, sensitivity: .carriesSecret)
            Issue.record("a secret typed short into a swapped field was not refused")
        } catch {
            #expect(error as? EngineError == .actionFailed(SecretActionFailure.notAccepted.message), "\(error)")
            #expect(!String(describing: error).contains("fx-Swap"))
        }
        // Paste-style puts the whole value in before the page swaps the field: unverified, not short.
        _ = try await rig.page("return window.__th.reset()")
        let pasted = try await fill(rig, "Swap field", "fx-Swap-77", entry: .automatic)
        #expect(pasted.textEntry == TextEntryReport(entry: .pasteStyle, verified: false, unreadable: .replaced, fieldKind: .input),
                "\(String(describing: pasted.textEntry))")
        #expect(pasted.textEntry?.isShort == false)
        rig.checkUnseen("swapped field")
        await rig.stop()
    }

    @Test("per key: a page that writes a stale value back 40 ms after each input loses no character silently: a first entry that lost some is typed again more slowly, verified, or the mismatch is reported",
          .runLimit(.minutes(2)))
    func staleWriteBack() async throws {
        let rig = try await rig()
        var verified = 0, again = 0
        for run in 1...5 {
            _ = try await rig.page("return window.__th.reset()")
            let outcome = try await fill(rig, "Stale write-back field", Self.value, entry: .perKey)
            let shown = try await settled(rig, "stale", expected: Self.value)
            let report = try #require(outcome.textEntry)
            if report.verified { verified += 1 }
            if report.attempts == 2 {
                again += 1
                #expect(outcome.summary?.contains("typed it again per key, more slowly") == true, "\(outcome.summary ?? "nil")")
            }
            #expect(report.verified ? shown == Self.value : report.mismatch != nil || report.isShort,
                    "run \(run): shown \(shown.count) characters, \(report)")
        }
        print("TYPING-HANDLERS stale per key: \(verified) of 5 verified, \(again) typed again")
        await rig.stop()
    }
}
