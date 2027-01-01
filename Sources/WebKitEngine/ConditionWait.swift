import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// One condition wait on one tab (ofs-vhe.20; `BrowserEngine.waitForCondition`, docs/architecture.md, "The wait tool"):
/// text that appears, text that is gone, the main frame's address matching a pattern, all at once; or, with no part, a
/// fixed time.
///
/// **Text: event-driven, in slices.** The page's text is watched by a MutationObserver in Offstage's private world (the
/// agent world, never the page's), armed by one `callAsyncJavaScript` call that lasts at most `sliceLength`: the call
/// reads the main frame's visible text (`document.body.innerText`, white space collapsed, lower case) and answers at once
/// when the text parts' state differs from the one Swift last saw; otherwise it observes the document (child lists,
/// character data, attributes, the whole subtree) and answers 50 ms after the first mutation that changes that state, at
/// the slice's end, on `pagehide` (the document is leaving), or when Swift aborts it. Each answer ends its observer, its
/// timers and its listeners; the next slice arms a new one, on whatever document the frame holds by then, so the watch
/// re-arms itself across navigations with nothing left on the old document. A slice that ends with nothing changed is the
/// bounded poll: text that changed without a mutation (a media query, a hover style) is seen within one slice.
///
/// When the main frame has frames and a text part is asked, each slice is followed by one read of every frame the reader
/// reaches (at most `ReaderFrames.maximumSubframes`, `maximumDepth` levels down), one call each: frames are polled once a
/// slice, not observed.
///
/// **Address: KVO.** `WKWebView.url` is observed, which changes for a load and for `pushState`, `replaceState` and a
/// fragment move alike, and wakes the wait at once. A main-frame load that has begun but not committed does not count as
/// a match yet: the address is the one being loaded, not the document's.
///
/// **Keeping the page awake.** A slice is a call into the page, so the page is never idle long enough to be suspended
/// (a hidden page is suspended about 4 s after its last activity), and the wait holds a timer-throttling lease
/// (`TimerThrottlingLeases`) so a hidden page's timers run at full rate. A fixed-time wait runs the same slices with no
/// text to watch.
///
/// **Ending.** `end()` invalidates the KVO observations, stops the close watch, gives the lease back and sends the abort
/// to any slice still armed (one fire-and-forget call that ends this wait's observers in the main frame). It runs when
/// `run()` returns for any reason (met, timeout, tab closed, canceled), and at once, without the abort, when a dialog ends
/// the call: the page is paused then, and a call sent now would run after the answer carrying a user gesture. A slice cut
/// off so ends itself at its own timer once the page resumes, so no observer outlives its slice.
@MainActor
final class ConditionWait {
    /// The longest one slice of the text watch lasts, and so the longest between two reads of the page.
    static let sliceLength: Duration = .seconds(1)
    /// How long the wait sleeps between checks with nothing to wake it: past this, the loop checks again.
    static let idleCheck: Duration = .milliseconds(1_500)
    /// How often the address is checked while a main-frame load is uncommitted (its commit wakes nothing directly).
    static let uncommittedCheck: Duration = .milliseconds(250)
    /// The pause after a failed read before the next one (a navigating frame refuses calls for a moment).
    static let retryDelay: Duration = .milliseconds(200)
    /// The registry of armed slices in the agent world's global object of each document.
    static let registryName = "offstageConditionWaits"
    /// Going live on demand (ofs-57v.15): how long an unmet condition waits before the first rendering check, so a page that
    /// meets it by a timer is not taken live; then how often it checks again. One more check runs at the timeout.
    static let renderingCheckDelay: Duration = .milliseconds(300)
    static let renderingCheckInterval: Duration = .seconds(1)

    /// The main frame's text state for the text parts: whether `text` is there (nil when not asked) and whether
    /// `textGone`'s text is still there (nil when not asked).
    struct TextState: Equatable {
        var found: Bool?
        var present: Bool?
    }

    /// One reading of the page's text: the main frame's state and, when it has frames, the frames the reader reached.
    struct Reading: Equatable {
        var main: TextState
        var frames: Int
        var subframes: Subframes?
    }

    /// The frames below the main frame: any of them holds `text`, any of them still holds `textGone`'s text.
    struct Subframes: Equatable {
        var found: Bool
        var present: Bool
        var read: Int
        var omitted: Int
    }

    private enum SliceResult {
        case reading(Reading)
        case documentChanged
        case failed(String)
    }

    private let tab: WebKitTab
    private let webView: WKWebView
    private let preferences: WKPreferences
    private let condition: PageCondition
    private let text: String?
    private let textGone: String?
    private let began = ContinuousClock.now
    private let deadline: ContinuousClock.Instant
    private let wake = ChangeSignal()
    /// Names this wait's slices in the page's registry, for the abort: 128 random bits as hex.
    private let owner: String
    private var slices = 0
    private var slice: Task<Void, Never>?
    private var reading: Reading?
    private var readFailure: String?
    private var retryAt: ContinuousClock.Instant?
    private var observations: [NSKeyValueObservation] = []
    private var closeWatch: Task<Void, Never>?
    private var holdsLease = false
    private(set) var hasEnded = false
    /// Reads what the hidden page waits on that a hidden tab never does (going live on demand, ofs-57v.15); nil checks
    /// nothing. Set before `run`.
    var renderingCheck: (@MainActor () async -> RenderingWait?)?
    /// What the page waited on when the wait stopped early for it (`renderingCheck`); nil otherwise.
    private(set) var stoppedForRendering: RenderingWait?
    private var lastRenderingCheck: ContinuousClock.Instant?

    init(tab: WebKitTab, condition: PageCondition, timeout: Duration) {
        self.tab = tab
        webView = tab.webView
        preferences = tab.webView.configuration.preferences
        self.condition = condition
        text = condition.text.map(PageCondition.normalized)
        textGone = condition.textGone.map(PageCondition.normalized)
        deadline = began + max(timeout, .zero)
        var generator = SystemRandomNumberGenerator()
        owner = (0..<2).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
    }

    // MARK: Running

    /// Waits until the condition holds, the timeout passes, the tab closes or the task is canceled. A dialog that pauses
    /// the page is the engine's to catch (`WebKitSession.whileUnblocked` cancels this task and answers with
    /// `outcome(endingWith:)`).
    func run() async -> ConditionOutcome {
        start()
        defer { end() }
        while true {
            if tab.settle.isClosed || tab.isClosed { return outcome(endingWith: .tabClosed) }
            if Task.isCancelled { return outcome(endingWith: .canceled) }
            if isMet() { return outcome(endingWith: .met) }
            let now = ContinuousClock.now
            // A zero timeout still gets one read of the page before it ends.
            let firstRead = condition.readsText && reading == nil && readFailure == nil && slices <= 1
            let limit = firstRead ? max(deadline, began + Self.sliceLength) : deadline
            if let check = renderingCheck, renderingCheckDue(at: now, limit: limit) {
                lastRenderingCheck = now
                if let waiting = await check() {
                    stoppedForRendering = waiting
                    return outcome(endingWith: .timedOut)
                }
                continue
            }
            if now >= limit { return outcome(endingWith: .timedOut) }
            if slice == nil, retryAt.map({ now >= $0 }) ?? true { startSlice() }
            var wakeAt = min(limit, now + (tab.hasUncommittedLoad ? Self.uncommittedCheck : Self.idleCheck))
            if slice == nil, let retryAt { wakeAt = min(wakeAt, retryAt) }
            if renderingCheck != nil { wakeAt = min(wakeAt, nextRenderingCheck) }
            await wake.wait(until: wakeAt)
        }
    }

    /// When the next rendering check is due: `renderingCheckDelay` after the start, then `renderingCheckInterval` after the
    /// last.
    private var nextRenderingCheck: ContinuousClock.Instant {
        lastRenderingCheck.map { $0 + Self.renderingCheckInterval } ?? began + Self.renderingCheckDelay
    }

    /// Whether a rendering check is due: its time has come, or the wait is at its end and the last check is not a moment old.
    private func renderingCheckDue(at now: ContinuousClock.Instant, limit: ContinuousClock.Instant) -> Bool {
        if now >= nextRenderingCheck { return true }
        guard now >= limit else { return false }
        return lastRenderingCheck.map { now - $0 >= .milliseconds(100) } ?? true
    }

    /// Takes the lease and the observations, unless the wait has already ended: a dialog can end the call (`end()`, from
    /// `WebKitSession.whileUnblocked`'s watcher) before the task running the wait has begun, and a lease taken after that
    /// was never given back (`end()` runs once), leaving the page's timers unthrottled from then on. Seen under load
    /// (ofs-w0s): `PressWaitPageTests.dialogEndsTheWait` found the lease still held after the wait and at the test's end.
    private func start() {
        guard !hasEnded else { return }
        holdsLease = TimerThrottlingLeases.acquire(preferences)
        // WebKit posts these on the main thread.
        observations = [
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.wake.notify() } },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.wake.notify() } },
        ]
        let settle = tab.settle
        closeWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled, !settle.isClosed { await settle.changes.wait(until: .now + .seconds(5)) }
            if settle.isClosed { self?.wake.notify() }
        }
    }

    /// Releases everything the wait holds, once: the observations, the close watch, the lease, and (with `abortingSlices`)
    /// any slice still armed in the page. The engine passes false when a dialog ended the call: the abort could not run
    /// until the page resumes, after the call has ended, and the slice ends itself at its timeout then anyway.
    func end(abortingSlices: Bool = true) {
        guard !hasEnded else { return }
        hasEnded = true
        observations.forEach { $0.invalidate() }
        observations = []
        closeWatch?.cancel()
        closeWatch = nil
        if holdsLease {
            holdsLease = false
            TimerThrottlingLeases.release(preferences)
        }
        if abortingSlices, slice != nil, !tab.isClosed { abortSlices() }
    }

    // MARK: Judging

    private var urlMatches: Bool? {
        guard let pattern = condition.url else { return nil }
        return !tab.hasUncommittedLoad && pattern.matches(webView.url?.absoluteString)
    }

    private var textFound: Bool? {
        guard text != nil else { return nil }
        guard let reading else { return nil }
        return reading.main.found == true || reading.subframes?.found == true
    }

    private var textGoneAbsent: Bool? {
        guard textGone != nil else { return nil }
        guard let reading else { return nil }
        return reading.main.present == false && reading.subframes?.present != true
    }

    private func isMet() -> Bool {
        guard !condition.isEmpty else { return false }
        if urlMatches == false { return false }
        guard condition.readsText else { return true }
        guard let reading else { return false }
        // A main frame with frames is judged only with them read.
        if reading.frames > 0, reading.subframes == nil { return false }
        // Text gone is not claimed while a frame went unread.
        if textGone != nil, (reading.subframes?.omitted ?? 0) > 0 { return false }
        return textFound != false && textGoneAbsent != false
    }

    func outcome(endingWith end: ConditionOutcome.End) -> ConditionOutcome {
        let closed = end == .tabClosed || tab.isClosed
        return ConditionOutcome(
            end: end, elapsed: ContinuousClock.now - began, textFound: textFound, textGoneAbsent: textGoneAbsent,
            urlMatched: urlMatches, url: closed ? nil : webView.url?.absoluteString, title: closed ? nil : webView.title,
            framesRead: reading.map { 1 + ($0.subframes?.read ?? 0) } ?? 0, framesOmitted: reading?.subframes?.omitted ?? 0,
            textReadFailure: condition.readsText && reading == nil ? (readFailure ?? "the page did not answer a read of its text") : nil)
    }

    // MARK: Slices

    private func startSlice() {
        slices += 1
        let known = reading?.main
        let id = "\(owner).\(slices)"
        slice = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.readOnce(known: known, id: id)
            self.slice = nil
            guard !self.hasEnded else { return }
            switch result {
            case .reading(let fresh):
                self.reading = fresh
                self.readFailure = nil
                self.retryAt = nil
            case .documentChanged:
                // The next slice arms on the new document; until it answers, the text is unknown.
                self.reading = nil
                self.retryAt = nil
            case .failed(let why):
                self.reading = nil
                self.readFailure = why
                self.retryAt = .now + Self.retryDelay
            }
            self.wake.notify()
        }
    }

    private func readOnce(known: TextState?, id: String) async -> SliceResult {
        var arguments: [String: Any] = [
            "offstageWaitText": text ?? NSNull(), "offstageWaitGone": textGone ?? NSNull(),
            "offstageWaitSliceMs": Self.milliseconds(Self.sliceLength), "offstageWaitId": id, "offstageWaitOwner": owner,
        ]
        if let known {
            arguments["offstageWaitKnown"] = ["found": known.found ?? NSNull(), "present": known.present ?? NSNull()] as [String: Any]
        } else {
            arguments["offstageWaitKnown"] = NSNull()
        }
        let value: Any?
        do {
            value = try await ReaderScript.call(Self.sliceExpression, arguments: arguments, in: webView,
                                                timeout: Self.sliceLength + .seconds(2))
        } catch {
            if ReaderFrames.isStaleDocument(error) || ReaderFrames.isFrameGone(error) { return .documentChanged }
            return .failed(Self.failureText(error))
        }
        guard let reply = value as? [String: Any] else { return .failed("the page's text reading was not an object") }
        if reply["why"] as? String == "pagehide" { return .documentChanged }
        let main = TextState(found: reply["found"] as? Bool, present: reply["present"] as? Bool)
        let frames = (reply["frames"] as? NSNumber)?.intValue ?? 0
        var reading = Reading(main: main, frames: frames)
        if condition.readsText, frames > 0, !hasEnded { reading.subframes = await readSubframes() }  // nil: the frames were not read
        return .reading(reading)
    }

    /// Offstage's words for a failed read: the error kind, never the page's message.
    private static func failureText(_ error: EngineError) -> String {
        if case .timedOut = error { return "the page did not answer a read of its text in time (busy in a long script, or suspended)" }
        return "the page's text could not be read (it may have been navigating)"
    }

    /// Ends this wait's armed slices in the main frame: fire and forget, since the page may be paused by a dialog (the
    /// slice then ends at its own timeout once the page resumes).
    private func abortSlices() {
        let script = "const waits = globalThis.\(Self.registryName); if (waits) for (const wait of Array.from(waits.values())) "
            + "{ if (wait.owner === owner) wait.finish('abort'); } return true;"
        webView.callAsyncJavaScript(ScriptSourceTap.sent(script), arguments: ["owner": owner], in: nil, in: WebViewFactory.agentWorld) { _ in }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1_000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: Frames

    /// The text parts' state in every frame below the main frame the reader reaches, breadth first, one call each.
    private func readSubframes() async -> Subframes? {
        let deadline = ContinuousClock.now + .seconds(2)
        var result = Subframes(found: false, present: false, read: 0, omitted: 0)
        let arguments: [String: Any] = ["offstageWaitText": text ?? NSNull(), "offstageWaitGone": textGone ?? NSNull()]
        guard let main = try? await ReaderScript.call(Self.frameExpression, arguments: arguments, in: webView,
                                                      timeout: .seconds(1)) as? [String: Any] else {
            return nil  // the frame pass failed: no reading, never "absent"
        }
        var queue: [(depth: Int, children: [WKJSHandle?])] = [(0, Self.children(of: main))]
        while !queue.isEmpty {
            let (depth, children) = queue.removeFirst()
            for handle in children {
                if hasEnded || Task.isCancelled { return result }
                guard let handle else { continue }
                guard depth < ReaderFrames.maximumDepth, result.read < ReaderFrames.maximumSubframes, ContinuousClock.now < deadline,
                      let info = await ReaderFrames.frameInfo(for: handle),
                      let reply = try? await ReaderScript.call(Self.frameExpression, arguments: arguments, in: webView, frame: info,
                                                               timeout: min(.seconds(1), ContinuousClock.now.duration(to: deadline))) as? [String: Any]
                else {
                    result.omitted += 1
                    continue
                }
                result.read += 1
                if reply["found"] as? Bool == true { result.found = true }
                if reply["present"] as? Bool == true { result.present = true }
                queue.append((depth + 1, Self.children(of: reply)))
            }
        }
        return result
    }

    private static func children(of reply: [String: Any]) -> [WKJSHandle?] {
        (reply["frames"] as? [Any] ?? []).map { $0 as? WKJSHandle }
    }

    // MARK: Scripts

    /// The text of the frame's document as the wait compares it, and the text parts' state. Shared by both expressions.
    private static let textState = """
        const offstageWaitNorm = s => String(s == null ? '' : s).replace(/\\s+/g, ' ').trim().toLowerCase();
          const offstageWaitRead = () => {
            const root = document.body || document.documentElement;
            const text = root ? offstageWaitNorm(root.innerText) : '';
            return { found: offstageWaitText === null ? null : text.includes(offstageWaitText),
                     present: offstageWaitGone === null ? null : text.includes(offstageWaitGone),
                     frames: window.frames.length, why: '' };
          };
        """

    /// One slice (see the type's notes), for `ReaderScript.body(returning:)`: answers at once when the state differs from
    /// `offstageWaitKnown` (or there is none), else after the first mutation that changes it, at the slice's end, on
    /// `pagehide` or on the abort. Every answer disconnects the observer and clears its timers and listener.
    static let sliceExpression = """
        (() => {
          \(textState)
          const known = offstageWaitKnown;
          const differs = state => !known || state.found !== known.found || state.present !== known.present;
          const now = offstageWaitRead();
          if (differs(now)) { now.why = 'changed'; return now; }
          const waits = globalThis.\(registryName) || (globalThis.\(registryName) = new Map());
          return new Promise(resolve => {
            let timer = 0;
            let pending = 0;
            let observer = null;
            const finish = why => {
              if (!waits.has(offstageWaitId)) return;
              waits.delete(offstageWaitId);
              if (observer) observer.disconnect();
              clearTimeout(timer);
              clearTimeout(pending);
              removeEventListener('pagehide', hidden, true);
              const state = offstageWaitRead();
              state.why = why;
              resolve(state);
            };
            const hidden = event => { if (event.isTrusted) finish('pagehide'); };
            waits.set(offstageWaitId, { owner: offstageWaitOwner, finish });
            observer = new MutationObserver(() => {
              if (pending) return;
              pending = setTimeout(() => { pending = 0; if (differs(offstageWaitRead())) finish('changed'); }, 50);
            });
            observer.observe(document, { subtree: true, childList: true, characterData: true, attributes: true });
            addEventListener('pagehide', hidden, true);
            timer = setTimeout(() => finish('slice'), offstageWaitSliceMs);
          });
        })()
        """

    /// One frame's state and its child frames' windows (`offstageReader.frames()`), for the frames pass.
    static let frameExpression = """
        (() => {
          \(textState)
          return Object.assign(offstageWaitRead(), { frames: offstageReader.frames() });
        })()
        """
}
