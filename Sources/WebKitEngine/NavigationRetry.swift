import Foundation
import OffstageEngine
import WebKit

// Calls lost to a navigation (ofs-5uz.4; docs/architecture.md, "Calls lost to a navigation").
//
// A read is a pure read, so one the page interrupts by loading another document is read again, once, in the document
// that replaced it. The agent's script (`evaluate`) is run again only when the call says it is safe to run twice
// (`repeatable`): it may have done things before its document went away, and no answer WebKit gives proves it never began
// (measured on macOS 27.3, `NavigationRetryMeasureTests` (e): of 1,420 calls sent every 4 ms across same-origin and
// cross-site navigations, the new document's response at once or 400 ms late, in both worlds, every one began, in the old
// document or in the new one, as its first request to the server showed; none was refused or failed, and the only ones
// left unanswered were those still awaiting in the old document when it went). Actions never repeat input either: the
// only part of one that can be read again is the read that resolves a role or text target (`locate`), before anything is
// sent.

/// One run of the agent's script (`WebKitTab.startAgentScript`), apart from the wait for it, so a run whose wait stopped
/// when the main frame committed another document still gets WebKit's answer if it comes later (ofs-5uz.4).
@MainActor
final class AgentScriptRun {
    /// The call as sent: its end, and what became of it.
    let call: AgentScriptCall
    /// WebKit's answer, as the script's value or the failure it means; nil until WebKit answers.
    private(set) var outcome: Result<ScriptValue, EngineError>?
    /// WebKit failed the call without the script's own answer while the main frame was replacing its document
    /// (`AgentScript.lostItsDocument`).
    private(set) var lostDocument = false
    /// Called once at the answer, for the wait that is running then (`WebKitTab.wait(for:timeout:stoppingAtCommit:)`).
    var onAnswer: (@MainActor () -> Void)?

    init(call: AgentScriptCall) {
        self.call = call
    }

    /// WebKit answered: the first answer stands.
    func answered(_ outcome: Result<ScriptValue, EngineError>, lostDocument: Bool) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        self.lostDocument = lostDocument
        onAnswer?()
        onAnswer = nil
    }

    /// The script's own answer: a value it returned or the failure it ended with, nil while there is none or when the call
    /// ended only because its document went away.
    var ownAnswer: Result<ScriptValue, EngineError>? { lostDocument ? nil : outcome }
}

extension WebKitTab {
    /// Runs `attempt`, a pure read, with `timeout`, and once more, with what is left of it, when the page loaded another
    /// document under it (ofs-5uz.4): when it fails with a sign of a lost document (`isLostDocument`), or when the main frame
    /// committed a document while it ran, whether it returned or failed, since what it read may then be the old document, a
    /// new one barely begun, or part of each (measured: the extraction right after a commit held only the empty new
    /// document's 74 characters; a markdown read that began before the commit returned the old document). Before the second
    /// attempt the new document is awaited (`awaitNewDocument`). Returns the value and whether it came from the second
    /// attempt. A second attempt that loses its document too fails as `pageKeptNavigating(operation:)`; any other failure,
    /// of either attempt, is thrown as it is, and so is a timeout, which leaves no time for a second attempt.
    func readingAcrossNavigation<Value>(_ operation: String, timeout: Duration,
                                        _ attempt: (Duration) async throws(EngineError) -> Value)
        async throws(EngineError) -> (value: Value, readAgain: Bool) {
        let deadline = ContinuousClock.now + timeout
        let firstError: EngineError?
        switch await attemptOnce(1, timeout: timeout, attempt) {
        case .read(let value): return (value, false)
        case .failed(let error): throw error
        case .lostDocument(let error): firstError = error
        }
        // A canceled call (a dialog opened, and `whileUnblocked` has answered with it) reads nothing more. What is thrown
        // here is discarded by that caller, so the first attempt's own error stands, or a timeout when it had none; the page
        // is not said to have kept navigating, since it was not read again.
        if Task.isCancelled { throw firstError ?? .timedOut(operation: operation) }
        await awaitNewDocument(until: deadline)
        let left = ContinuousClock.now.duration(to: deadline)
        if Task.isCancelled { throw firstError ?? .timedOut(operation: operation) }
        guard left > .zero else { throw .timedOut(operation: operation) }
        switch await attemptOnce(2, timeout: left, attempt) {
        case .read(let value): return (value, true)
        case .failed(let error): throw error
        case .lostDocument: throw .pageKeptNavigating(operation: operation)
        }
    }

    /// How one attempt of a read went.
    private enum ReadAttempt<Value> {
        case read(Value)
        case failed(EngineError)
        /// The document changed under it; the error, when the attempt failed.
        case lostDocument(EngineError?)
    }

    /// One attempt, judged by the main frame's commit count before and after it (`mainFrameCommits`, page-cache restores
    /// included) and by its error. The test hook runs between the attempt and the judgment.
    private func attemptOnce<Value>(_ number: Int, timeout: Duration, _ attempt: (Duration) async throws(EngineError) -> Value)
        async -> ReadAttempt<Value> {
        let commits = mainFrameCommits
        let outcome: Result<Value, EngineError>
        do {
            outcome = .success(try await attempt(timeout))
        } catch {
            outcome = .failure(error)
        }
        if let hook = readAttemptHook {
            if case .failure(let error) = outcome { await hook(number, error) } else { await hook(number, nil) }
        }
        let committed = mainFrameCommits != commits
        switch outcome {
        case .success(let value):
            return committed ? .lostDocument(nil) : .read(value)
        case .failure(.timedOut(let operation)):
            return .failed(.timedOut(operation: operation))
        case .failure(let error):
            return committed || Self.isLostDocument(error) ? .lostDocument(error) : .failed(error)
        }
    }

    /// Whether `error` says a reader call's document went away under it: the reader's check against the document it was
    /// sent for (`ReaderFrames.isStaleDocument`: another document in the frame, or a `pagehide` while the call's promise
    /// was pending, `ReaderScript.pageHideRace`), or a frame WebKit no longer has (`ReaderFrames.isFrameGone`). WebKit itself
    /// ends no reader call for a navigation: one sent before the commit runs in the old document and one sent after it in
    /// the new one (`NavigationRetryMeasureTests` (r)).
    static func isLostDocument(_ error: EngineError) -> Bool {
        ReaderFrames.isStaleDocument(error) || ReaderFrames.isFrameGone(error)
    }

    /// After a read lost its document: waits for the one that replaced it, as a read after `navigate` finds it, within half
    /// of what is left until `deadline`, so the second attempt keeps the other half. The page settles as after an action
    /// (`SettleRequest.decided`: the main frame done loading, which also waits out a load not yet committed, no counted
    /// request in flight and the DOM quiet, together for 500 ms), with the cap cut to that half and the tab's polling memory
    /// neither used nor fed (a wait shorter than the measured one is no measure of polling). Then the reader script answers in
    /// the new document's main frame (`offstageReader.documentId`, within the same half), and installs itself first if the document-start user
    /// script missed it. Neither step fails the read: a page still on the move shows in the second attempt.
    func awaitNewDocument(until deadline: ContinuousClock.Instant) async {
        let half = ContinuousClock.now.duration(to: deadline) / 2
        guard half > .zero else { return }
        let halfEnd = ContinuousClock.now + half
        _ = await settle.makeWait(SettleRequest(cap: min(SettleRequest.decidedCap, half), remembersPolling: false)).run()
        let leftOfHalf = ContinuousClock.now.duration(to: halfEnd)
        guard leftOfHalf > .zero, !Task.isCancelled else { return }
        _ = try? await ReaderScript.call("offstageReader.documentId", in: webView, world: reader.world, timeout: min(.seconds(2), leftOfHalf))
    }

    /// Runs the agent's script as `evaluateAgentScript(_:arguments:world:timeout:)` does, and for a script the call says is
    /// safe to run twice (`repeatable`), once more, in the new document, when the first run lost its document (ofs-5uz.4).
    ///
    /// - **Lost.** WebKit failed the call without the script's answer while the main frame was replacing its document
    ///   (`AgentScript.lostItsDocument`: `documentReplacedMessage`, or another failure WebKit gave meanwhile), or the main
    ///   frame committed another document while the call was unanswered: a call left awaiting in the old document gets no
    ///   answer until the page's collector discards what it awaited, or never, while a page cache keeps the old document
    ///   (measured: none within 10 s, `NavigationRetryMeasureTests` (e)).
    /// - **Never again.** A script that returned (in the old document before the commit, or in the new one when the call
    ///   reached the page just after it) or threw keeps its answer, which may still come while the new document is awaited;
    ///   so does one that did not parse, or whose result cannot be passed back. A timeout is thrown as it is, with the call
    ///   abandoned as always, and so is a refusal (`mayRunAgain`, which the engine uses for the fill lock) or a canceled
    ///   call (a dialog opened).
    /// - **Again.** The new document is awaited as for a read (`awaitNewDocument`, within half of what is left of
    ///   `timeout`), then the script runs once more with the rest, its wait stopping at a commit too. A second run that loses
    ///   its document fails as `scriptKeptNavigating`.
    /// - **Bookkeeping.** A call still open when this returns or throws (a run lost to a commit whose old document still
    ///   holds it) is abandoned then, as a call that timed out is (`abandon(_:)`: its end, and the session's fallback if it
    ///   keeps the page's process awake).
    func evaluateAgentScript(_ body: String, arguments: [String: ScriptValue], world: ScriptWorld, repeatable: Bool,
                             timeout: Duration, mayRunAgain: () throws(EngineError) -> Void) async throws(EngineError) -> ScriptResult {
        guard repeatable else {
            return ScriptResult(value: try await evaluateAgentScript(body, arguments: arguments, world: world, timeout: timeout))
        }
        let deadline = ContinuousClock.now + timeout
        var runs: [AgentScriptRun] = []
        defer { for run in runs where run.call.isOpen { abandon(run.call, because: .navigation) } }
        let first = try startAgentScript(body, arguments: arguments, world: world)
        runs.append(first)
        _ = try await wait(for: first, timeout: timeout, stoppingAtCommit: true)
        if let answer = first.ownAnswer { return ScriptResult(value: try answer.get()) }
        // A canceled call (a dialog opened, and `whileUnblocked` has answered with it) runs nothing more; what is thrown
        // here is discarded by that caller.
        let lost = EngineError.scriptFailed(AgentScript.documentReplacedMessage)
        if Task.isCancelled { throw lost }
        await awaitNewDocument(until: deadline)
        if let answer = first.ownAnswer { return ScriptResult(value: try answer.get()) }
        if Task.isCancelled { throw lost }
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { throw .timedOut(operation: "script") }
        try mayRunAgain()
        let second = try startAgentScript(body, arguments: arguments, world: world)
        runs.append(second)
        _ = try await wait(for: second, timeout: left, stoppingAtCommit: true)
        guard let answer = second.ownAnswer else { throw .scriptKeptNavigating }
        return ScriptResult(value: try answer.get(), ranAgainAfterNavigation: true)
    }

    /// Resolves a role or text target against a new read (`ReaderBridge.locate`, ofs-vhe.12), read again once in the new
    /// document when the page loaded another during the read (`readingAcrossNavigation`; the answer says so in
    /// `ResolvedTarget.readAgainAfterNavigation`). A pure read: nothing is sent here.
    func locate(_ locator: ElementLocator, timeout: Duration) async throws(EngineError) -> ResolvedTarget {
        try locator.validate()
        var (found, readAgain) = try await readingAcrossNavigation("read for the target", timeout: timeout) {
            (left: Duration) async throws(EngineError) -> ResolvedTarget in
            try await reader.locate(locator, timeout: left)
        }
        found.readAgainAfterNavigation = readAgain
        return found
    }
}
