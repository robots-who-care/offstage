import Credentials
import Foundation
@testable import MCPTools
import Synchronization
import Testing

/// The record of one sign_in or fill_totp call's waits on the password manager's approval (ofs-ml8.7), driven through the
/// task-local observer as a provider reports its spans: the grace, the needs-you mark and its order, the progress
/// notification, the reply's line for each way a wait ends, overlapping spans, and a wait still open when the call returns.
@Suite("approval wait record")
struct ApprovalWaitTests {
    /// What the record calls, in order.
    final class Calls: Sendable {
        private let values = Mutex<[String]>([])
        func record(_ value: String) { values.withLock { $0.append(value) } }
        var all: [String] { values.withLock { $0 } }
    }

    /// A span's end, kept for later.
    final class Ender: Sendable {
        private let value = Mutex<(@Sendable (ApprovalWaitReport.End) -> Void)?>(nil)
        func keep(_ end: (@Sendable (ApprovalWaitReport.End) -> Void)?) { value.withLock { $0 = end } }
        func end(_ how: ApprovalWaitReport.End) { value.withLock { $0 }?(how) }
    }

    private static func record(_ calls: Calls, grace: Duration = .milliseconds(100)) -> ApprovalWait {
        ApprovalWait(onChange: { calls.record($0 ? "mark" : "unmark") },
                     progress: { _, total, message in calls.record("progress \(total == nil ? "" : "total ")\(message ?? "")") },
                     grace: grace)
    }

    /// One span of `length` (real time) that ends `end`, as a provider reports it for the calling task.
    private static func span(_ length: Duration, _ end: ApprovalWaitReport.End) async {
        await ApprovalWaitReport.span({ try? await Task.sleep(for: length) }, end: { end })
    }

    @Test("a wait past the grace marks the call needs you, sends one progress notification, unmarks it when it ends, and the line says approved")
    func markedThenApproved() async {
        let calls = Calls()
        let wait = Self.record(calls)
        await wait.run { await Self.span(.milliseconds(800), .answered) }
        #expect(calls.all == ["mark", "progress \(ApprovalWait.progressMessage)", "unmark"], "\(calls.all)")
        #expect(wait.line?.hasSuffix("s for the person to approve Offstage in the password manager; approved") == true, "\(wait.line ?? "nil")")
        #expect(wait.timedOut == false)
    }

    @Test("the call's marks go up password manager first and come down password manager last, so a reader of the wait sees its kind (ofs-ml8.30)")
    func passwordManagerMarkOrder() async {
        let calls = Calls()
        await HumanWait.$mark.withValue({ calls.record($0 ? "human" : "human off") }) {
            await HumanWait.$markPasswordManager.withValue({ calls.record($0 ? "pm" : "pm off") }) {
                let wait = ApprovalWait(progress: nil, grace: .milliseconds(100))
                await wait.run { await Self.span(.milliseconds(800), .answered) }
            }
        }
        #expect(calls.all == ["pm", "human", "human off", "pm off"], "\(calls.all)")
        #expect(ApprovalWait.boundMarks() == nil, "a call that binds neither has no marks")
    }

    @Test("a span shorter than the grace is no wait: no mark, no line")
    func briefSpan() async {
        let calls = Calls()
        let wait = Self.record(calls, grace: .milliseconds(400))
        await wait.run { await Self.span(.milliseconds(10), .answered) }
        try? await Task.sleep(for: .milliseconds(600))
        #expect(calls.all.isEmpty, "the grace timer of an ended span never marks: \(calls.all)")
        #expect(wait.line == nil)
    }

    @Test("a wait that timed out counts however short, says so, and the error may say approval timed out")
    func timedOut() async {
        let wait = Self.record(Calls())
        await wait.run { await Self.span(.milliseconds(10), .timedOut) }
        #expect(wait.timedOut)
        #expect(wait.line?.hasPrefix("approval: waiting for the person to approve Offstage in the password manager; ") == true
                && wait.line?.hasSuffix("s passed without it") == true, "\(wait.line ?? "nil")")
    }

    @Test("a refused approval is not a timeout: the line says not approved")
    func refused() async {
        let wait = Self.record(Calls())
        await wait.run { await Self.span(.milliseconds(400), .refused) }
        #expect(!wait.timedOut)
        #expect(wait.line?.hasSuffix("in the password manager; not approved") == true, "\(wait.line ?? "nil")")
    }

    @Test("a lapsed read then a new approval is approved; two accounts, one approved and one not, say so")
    func severalSpans() async {
        // The refused span has no length of its own and the grace is wide, so a loaded Mac, which only lengthens spans,
        // cannot push the lapsed read past the grace; the answered span counts however late its sleep ends (ofs-lsz).
        let lapsed = Self.record(Calls(), grace: .milliseconds(250))
        await lapsed.run {
            await Self.span(.zero, .refused)
            await Self.span(.milliseconds(400), .answered)
        }
        #expect(lapsed.line?.hasSuffix("; approved") == true, "the quick refusal of the lapsed read does not count: \(lapsed.line ?? "nil")")

        let calls = Calls()
        let accounts = Self.record(calls)
        await accounts.run {
            async let first: Void = Self.span(.milliseconds(400), .answered)
            async let second: Void = Self.span(.milliseconds(700), .timedOut)
            _ = await (first, second)
        }
        #expect(accounts.line?.hasSuffix("; approved for one account, not for another") == true, "\(accounts.line ?? "nil")")
        #expect(accounts.timedOut)
        #expect(calls.all.filter { $0 == "mark" }.count == 1 && calls.all.last == "unmark", "one stretch, one mark: \(calls.all)")
    }

    @Test("a wait still open when the call returns is unmarked then, and its timer never marks afterward")
    func openAtReturn() async {
        let calls = Calls()
        let wait = Self.record(calls)
        let ender = Ender()
        await wait.run {
            // A provider that began a span and had not ended it when the call returned.
            ender.keep(ApprovalWaitReport.observer?.began())
            try? await Task.sleep(for: .milliseconds(600))
        }
        #expect(calls.all == ["mark", "progress \(ApprovalWait.progressMessage)", "unmark"], "\(calls.all)")
        ender.end(.answered)
        try? await Task.sleep(for: .milliseconds(300))
        #expect(calls.all.count == 3, "nothing after the call returned: \(calls.all)")

        let late = Calls()
        let early = Self.record(late, grace: .milliseconds(200))
        await early.run {
            ender.keep(ApprovalWaitReport.observer?.began())
        }
        try? await Task.sleep(for: .milliseconds(500))
        #expect(late.all.isEmpty, "a call that returned before the grace is never marked: \(late.all)")
    }

    @Test("outside a call's record nothing listens, and a provider's span just runs")
    func unbound() async {
        #expect(ApprovalWaitReport.observer == nil)
        let value = await ApprovalWaitReport.span({ 7 }, end: { _ in .answered })
        #expect(value == 7)
    }
}
