import Credentials
import Foundation
import OffstageEngine
import Synchronization
import Testing
@testable import MCPTools

/// The person's question about a public page's refused navigation to a local address (ofs-e3o) through the app's
/// `PersonApprovals`: one question per tab and host, naming the page's site and the local host; Allow for This Session
/// remembered for the host across the session's tabs; nothing asked or allowed while paused; the session's end and the
/// asking task's cancellation end it. No menu, notification or window: the test answers as the menu would.
@Suite("local navigation approval")
struct LocalNavigationApprovalTests {
    static func approval(_ approvals: PersonApprovals, session: String? = "claude-a",
                         paused: Paused? = nil) -> LocalNavigationPersonApproval {
        LocalNavigationPersonApproval(approver: approvals, session: { session }, isPaused: { paused?.isOn ?? false })
    }

    /// Whether every session is paused, as the asker reads it.
    final class Paused: Sendable {
        private let state = Mutex(false)
        var isOn: Bool {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
    }

    static func question(tab: String = "tab-1", page: String? = "console.example.co.uk", host: String = "192.168.1.1") -> LocalNavigationQuestion {
        LocalNavigationQuestion(tab: TabID(tab), pageHost: page, host: host)
    }

    /// Waits until `count` questions are pending (or 5 s pass).
    static func pending(_ approvals: PersonApprovals, count: Int = 1) async -> [PendingApproval] {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline, approvals.pending().count != count { try? await Task.sleep(for: .milliseconds(5)) }
        return approvals.pending()
    }

    @Test("the question names the page's registrable domain and the local host, offers all three answers, and carries both for its notification")
    func wording() async throws {
        let approvals = PersonApprovals()
        let approval = Self.approval(approvals)
        async let decision = approval.ask(Self.question())
        let question = try #require(await Self.pending(approvals).first)
        #expect(question.request.session == "claude-a")
        #expect(question.request.subject == "local-navigation:tab-1/192.168.1.1")
        #expect(question.request.kind == "local-navigation", "a log line names the kind only")
        #expect(question.request.prompt == "Let example.co.uk open 192.168.1.1 on your local network?")
        #expect(question.request.detail == "Offstage stopped a page from opening a device on your local network, such as a router or "
            + "printer. Allow it only if you expect this site to.")
        #expect(question.request.choices == [.allowOnce, .allowForSession, .deny])
        #expect(question.request.site == "example.co.uk" && question.request.destinationHost == "192.168.1.1")
        #expect(question.request.itemTitle == nil && question.request.topSite == nil && question.request.frameLine == nil)
        approvals.answer(question.id, with: .allowOnce)
        #expect(await decision == .allowOnce)

        // A page on an address, or on a name the list does not know, is named whole; a page with no host is "a page"; what the
        // question shows is one clean line.
        #expect(approval.request(for: Self.question(page: "203.0.113.9"), session: "s").site == "203.0.113.9")
        #expect(approval.request(for: Self.question(page: "intranet"), session: "s").site == "intranet")
        let unnamed = approval.request(for: Self.question(page: nil, host: "router"), session: "s")
        #expect(unnamed.site == nil && unnamed.prompt == "Let a page open router on your local network?")
        let messy = approval.request(for: Self.question(page: "example.com", host: "nas\u{202E}\n.local"), session: "s")
        #expect(messy.destinationHost == "nas .local" && !messy.prompt.contains("\u{202E}"))
    }

    @Test("one question per tab and host: the same tab and host join, another tab asks on its own")
    func perTabAndHost() async throws {
        let approvals = PersonApprovals()
        let approval = Self.approval(approvals)
        async let first = approval.ask(Self.question())
        async let joined = approval.ask(Self.question())
        async let otherTab = approval.ask(Self.question(tab: "tab-2", page: "other.example"))
        let questions = await Self.pending(approvals, count: 2)
        #expect(questions.count == 2)
        #expect(Set(questions.compactMap(\.request.site)) == ["example.co.uk", "other.example"])
        for question in questions { approvals.answer(question.id, with: .deny) }
        #expect(await [first, joined, otherTab] == [.deny, .deny, .deny])
    }

    @Test("Allow for This Session remembers the host for every tab of the session, not another host or session; Allow Once and Deny are not remembered")
    func remembering() async throws {
        let approvals = PersonApprovals()
        let approval = Self.approval(approvals)
        #expect(!approval.allowsForSession("192.168.1.1"))
        async let once = approval.ask(Self.question())
        approvals.answer(try #require(await Self.pending(approvals).first).id, with: .allowOnce)
        #expect(await once == .allowOnce)
        #expect(!approval.allowsForSession("192.168.1.1"))
        async let denied = approval.ask(Self.question())
        approvals.answer(try #require(await Self.pending(approvals).first).id, with: .deny)
        #expect(await denied == .deny)
        #expect(!approval.allowsForSession("192.168.1.1"))

        async let session = approval.ask(Self.question())
        approvals.answer(try #require(await Self.pending(approvals).first).id, with: .allowForSession)
        #expect(await session == .allowForSession)
        #expect(approval.allowsForSession("192.168.1.1"))
        #expect(!approval.allowsForSession("192.168.1.2"))
        #expect(!Self.approval(approvals, session: "claude-b").allowsForSession("192.168.1.1"))

        approvals.endSession("claude-a")
        #expect(!approval.allowsForSession("192.168.1.1"), "the session's end forgets its allows")
    }

    @Test("while paused nothing is asked and no remembered host passes; a pause, the time limit, the session's end and a cancellation each end a question")
    func endings() async throws {
        let paused = Paused()
        let approvals = PersonApprovals()
        let approval = Self.approval(approvals, paused: paused)
        #expect(approval.canAsk())
        #expect(!Self.approval(approvals, session: nil).canAsk(), "a browser with no Claude session asks nobody")
        #expect(await Self.approval(approvals, session: nil).ask(Self.question()) == .ended)

        let timed = PersonApprovals(timeLimit: .milliseconds(300))
        #expect(await Self.approval(timed).ask(Self.question()) == .timedOut)
        #expect(timed.pending().isEmpty)

        async let pausedDecision = approval.ask(Self.question())
        _ = await Self.pending(approvals)
        paused.isOn = true
        approvals.pauseBegan()
        #expect(await pausedDecision == .paused)
        #expect(!approval.canAsk())
        #expect(await approval.ask(Self.question()) == .paused)
        approvals.allowForSession("local-navigation:192.168.1.1", in: "claude-a")
        #expect(!approval.allowsForSession("192.168.1.1"), "a remembered host passed while paused")
        paused.isOn = false
        #expect(approval.allowsForSession("192.168.1.1"))

        let slow = PersonApprovals()
        let waiting = Self.approval(slow)
        async let ended = waiting.ask(Self.question())
        _ = await Self.pending(slow)
        slow.endSession("claude-a")
        #expect(await ended == .ended)

        let task = Task { await waiting.ask(Self.question(host: "nas.local")) }
        #expect(await Self.pending(slow).count == 1)
        task.cancel()
        #expect(await task.value == .ended)
        #expect(slow.pending().isEmpty, "a withdrawn question stayed in the menu")
    }
}
