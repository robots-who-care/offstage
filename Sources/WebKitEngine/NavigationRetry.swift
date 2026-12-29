import Foundation
import OffstageEngine
import WebKit

// Reads lost to a navigation (ofs-5uz.4; docs/architecture.md, "Calls lost to a navigation").
//
// A read is a pure read, so one the page interrupts by loading another document is read again, once, in the document
// that replaced it. The agent's script (`evaluate`) is never run again: it may have done things before its document went
// away, and no answer WebKit gives proves it never began (measured on macOS 27.3, `NavigationRetryMeasureTests` (e): of
// 1,420 calls sent every 4 ms across same-origin and cross-site navigations, the new document's response at once or 400 ms
// late, in both worlds, every one began, in the old document or in the new one, as its first request to the server showed;
// none was refused or failed, and the only ones left unanswered were those still awaiting in the old document when it went).
// Actions never repeat input either: the only part of one that can be read again is the read that resolves a role or text
// target (`locate`), before anything is sent.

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
        // A cancelled call (a dialog opened, and `whileUnblocked` has answered with it) reads nothing more. What is thrown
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
    /// neither used nor fed (a wait shorter than the decided one is no measure of polling). Then the reader script answers in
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
