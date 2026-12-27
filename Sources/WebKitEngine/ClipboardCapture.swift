import AppKit
import OffstageEngine
import os
import SPIGuard

/// Hidden sessions' clipboard writes (ofs-vhe.32; docs/architecture.md, "Clipboard"): `PasteboardGate` keeps them on
/// private pasteboards, and this reads them back and gives each to the session whose page made it.
///
/// **Attribution.** WebKit says nothing about which page wrote: the write arrives as a message from a web content process,
/// and `PageClientImplMac` gives no per-page hook (docs/architecture.md, "Clipboard"). But a page can only write within
/// a user gesture: `execCommand('copy')` needs one in progress, carried at most 10 s by timers and fetches, and the
/// async clipboard API needs transient activation, which lasts 5 s. A hidden page gets a gesture only from Offstage's
/// own calls into it (input, the agent's scripts, Offstage's reads, a dialog answer). So the sessions that could have
/// written are those with a page call open, or ended within `activityWindow` (`readGrace` for a pure read, `CallKind`),
/// and a page still open (or closed within `closedPageGrace`). A session hosted live is always one: a person's input
/// there is a gesture Offstage does not see. A write with exactly one such session is that session's; with several, its
/// content goes to none of them, and each is told a write was withheld; with none, it is logged, counted and dropped.
/// Writes from a session's popups count as the session's own.
///
/// **Reads.** WebKit's public script calls force a user gesture, so a read's scripts give the page activation while
/// they run, and WebKit removes it when the call's gesture ends unless page code that ran inside the call keeps it (a
/// timer or fetch it started). A read runs no page code (its scripts live in the agent world and write nothing into the
/// page), and measured (ofs-vhe.35, `ClipboardTests.readWindowMeasurement`, macOS 27.3) a page saw no activation and
/// wrote nothing after any read's end, nor between a read's scripts. So a read counts only while it is open and for
/// `readGrace` after, which lets two sessions take turns within `activityWindow` without withholding each other's
/// writes. A read that failed, or stopped waiting for a script call WebKit may still run (`CallbackTimeouts`, as a frame
/// that timed out and was skipped), ends as a `mayAct` call, since that script would give the page its gesture later.
///
/// **One write** is everything a page put on one pasteboard from one reset (`clearContents`, `declareTypes:owner:`) to
/// the next, or until the engine reads it (`deliver`). It is read back from the private pasteboard just before the next
/// reset, at delivery, or once quiet for `quietPeriod`, and the private pasteboard is then emptied, so no page can read
/// another session's copy back. The read redacts the whole text with the possible sessions' redactors and only then cuts
/// it to `ClipboardWrite.maximumTextLength`, so a registered secret across the cut leaves no prefix behind.
///
/// **Known limitation.** Attribution is by time only. A session whose last call could hand the page its gesture (an
/// action, the agent's script, a navigation, a dialog answer) counts for `activityWindow` after it, so a write another
/// session's page makes in that time is withheld from both: nothing leaks, but neither gets the text. Reads count only
/// while open and for `readGrace`, so a session that only read does not hold up another's copies. Narrowing further needs
/// the writing process's identity, which WebKit exposes to no hook (docs/architecture.md, "Clipboard").
///
/// **Delivery.** `WebKitEngine.perform` takes the writes that began during the action and are the session's alone
/// (`ActionOutcome.clipboardWrites`); `takePageNotices` takes everything else of the session's, and counts the withheld.
@MainActor
final class ClipboardCapture {
    static let shared = ClipboardCapture()

    /// How long after a call that may hand the page its gesture ends (`CallKind.mayAct`) the session's pages can still
    /// write: page code that ran inside the call keeps the gesture through the timers and fetches it started (transient
    /// activation lasts 5 s from the gesture and gesture forwarding to a fetch 10 s, WebCore `LocalDOMWindow`,
    /// `UserGestureIndicator`, both counted from a moment inside the call); 15 s leaves a margin. Measured (ofs-vhe.35):
    /// such page code wrote until the page's process was suspended, 0.8 to 1.1 s after the end; a page kept awake writes
    /// for as long as it holds the gesture.
    static let activityWindow: Duration = .seconds(15)
    /// How long after a pure read (`CallKind.read`) ends its session still counts. A read runs only Offstage's own scripts,
    /// in its agent world, and no page code runs inside them, so nothing keeps the read's gesture once its last script
    /// returns: measured on macOS 27.3 (ofs-vhe.35, `ClipboardTests.readWindowMeasurement`), a page probing about every
    /// 20 ms saw no activation and made no write from 3 to 16 ms after a read's end until it was suspended about 1.1 s
    /// later, in all 21 reads of three runs, while the same probes saw both up to 0.86 s after a click and 1.1 s after an
    /// evaluate that handed the page its gesture. A write made inside the read reaches the capture before the read's reply
    /// (WebKit sends each write as a synchronous message), so no margin is needed for that; 1 s is 28 times the widest gap
    /// between probes (35 ms) and well below the seconds between two agents' turns.
    static let readGrace: Duration = .seconds(1)
    /// How long a session whose last page closed still counts as a possible writer: a closing page's last messages can
    /// arrive just after its tab is gone.
    static let closedPageGrace: Duration = .seconds(2)
    /// How long a write must have been still before it is read back on its own.
    static let quietPeriod: Duration = .milliseconds(250)
    /// The most writes a session holds for its next reply; later ones are counted as dropped.
    static let maximumHeld = 20
    /// How long an undelivered write is kept before it is dropped unread.
    static let pendingLifetime: Duration = .seconds(600)

    // MARK: Sessions

    /// What a call into a page may give it, for how long its session counts after the call ends.
    enum CallKind: Sendable {
        /// Offstage's own pure read (the read tool: `WebKitEngine.read`): its scripts run in the agent world and no page
        /// code runs inside them, so the page has the read's gesture only while one of them runs. The session counts while
        /// the read is open and for `readGrace` after, unless the read failed or left a script call behind
        /// (`Sink.leftCallPending`), which then counts as `mayAct`.
        case read
        /// Everything else: input, the agent's scripts, navigation, dialog answers, settle waits, the stable check. Page
        /// code may run inside the call and keep its gesture: the session counts for `activityWindow` after the end.
        case mayAct
    }

    /// One session's side: its page calls, whether it has pages, its policy. Owned by the session; held weakly here.
    @MainActor
    final class Sink {
        fileprivate let key = UUID()
        let label: String
        fileprivate var openCalls: [Int: CallKind] = [:]
        /// Open reads that left a script call behind: they end as `mayAct` calls.
        fileprivate var readsLeavingCalls: Set<Int> = []
        fileprivate var lastMayActEnded: ContinuousClock.Instant?
        fileprivate var lastReadEnded: ContinuousClock.Instant?
        fileprivate var hasPages = false
        fileprivate var pagesGoneAt: ContinuousClock.Instant?
        /// Hosted live: a person's input there is a gesture Offstage does not see, so the session is always a possible
        /// writer while it has pages.
        var isLive = false
        var policy = ClipboardPolicy.captureForAgent
        /// The engine's redactor, run over a write's whole text before it is cut.
        fileprivate let redact: @Sendable (String) -> String

        fileprivate init(label: String, redact: @escaping @Sendable (String) -> String) {
            self.label = label
            self.redact = redact
        }

        /// A call into the session's pages begins: it may give them a gesture.
        func beginCall(_ kind: CallKind = .mayAct) -> Int {
            ClipboardCapture.shared.nextCall += 1
            let call = ClipboardCapture.shared.nextCall
            openCalls[call] = kind
            return call
        }

        /// The call ended. `failed`: it ended with an error, so a script call it made may still be queued in WebKit, to run
        /// later with its gesture; a read then ends as a `mayAct` call.
        func endCall(_ call: Int, failed: Bool = false) {
            guard let kind = openCalls.removeValue(forKey: call) else { return }
            let leftCall = readsLeavingCalls.remove(call) != nil
            if kind == .read, !failed, !leftCall {
                lastReadEnded = .now
            } else {
                lastMayActEnded = .now
            }
        }

        /// The call stopped waiting for a WebKit callback (`CallbackTimeouts`): the script behind it may still run, with
        /// its gesture, after the call has ended. An open read then ends as a `mayAct` call; after the end, this counts as
        /// one ending now.
        func leftCallPending(_ call: Int) {
            if openCalls[call] != nil {
                readsLeavingCalls.insert(call)
            } else {
                lastMayActEnded = .now
            }
        }

        /// Something resumed a page outside a call (a dialog answered or dismissed): it may finish a gesture's handler.
        func noteActivity() { lastMayActEnded = .now }

        func setHasPages(_ hasPages: Bool) {
            if self.hasPages, !hasPages { pagesGoneAt = .now }
            self.hasPages = hasPages
        }

        /// True when this session's pages could have made a write at `now` (internal for the tests of the rule).
        func couldWrite(at now: ContinuousClock.Instant) -> Bool {
            guard hasPages || pagesGoneAt.map({ now - $0 <= ClipboardCapture.closedPageGrace }) == true else { return false }
            if !openCalls.isEmpty || isLive { return true }
            if let lastMayActEnded, now - lastMayActEnded <= ClipboardCapture.activityWindow { return true }
            if let lastReadEnded, now - lastReadEnded <= ClipboardCapture.readGrace { return true }
            return false
        }
    }

    private struct WeakSink {
        weak var sink: Sink?
    }

    private var sinks: [UUID: WeakSink] = [:]
    fileprivate var nextCall = 0

    /// The sink for a new session; `redact` is its engine's redactor.
    func register(label: String, redactingWith redact: @escaping @Sendable (String) -> String = { $0 }) -> Sink {
        let sink = Sink(label: label, redact: redact)
        sinks = sinks.filter { $0.value.sink != nil }
        sinks[sink.key] = WeakSink(sink: sink)
        return sink
    }

    // MARK: Install

    /// Installs the gate and starts listening to it; idempotent. The engine opens no page unless this is `protecting`.
    @discardableResult
    func ensureInstalled() -> PasteboardGate.Status {
        let status = PasteboardGate.install()
        if status.isProtecting, !isObserving {
            isObserving = true
            PasteboardGate.observer = { [weak self] event in self?.handle(event) }
        }
        return status
    }

    private var isObserving = false

    /// The refusal when the gate is not in place.
    static func refusal(_ status: PasteboardGate.Status) -> EngineError {
        .capabilityUnavailable("the clipboard gate is not in place (\(status.detail)), so a page could change the system clipboard; "
            + "Offstage opens and drives no pages until it is")
    }

    // MARK: Writes

    private struct Write {
        let id: Int
        let board: PasteboardGate.Board
        let started: ContinuousClock.Instant
        var lastChange: ContinuousClock.Instant
        /// Every session that could have made any part of it.
        var candidates: Set<UUID>
        /// Read back once the write is finished; nil while it is still the board's current contents.
        var content: ClipboardWrite?
        /// Sessions already told it was withheld.
        var toldWithheld: Set<UUID> = []
    }

    private var current: [PasteboardGate.Board: Write] = [:]
    private var finished: [Write] = []
    private var nextWrite = 0
    private var quietTimers: [PasteboardGate.Board: Task<Void, Never>] = [:]

    /// Writes no session could have made, dropped since launch.
    private(set) var unattributedCount = 0
    /// Writes read back since launch, for tests.
    private(set) var capturedCount = 0

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "clipboard")

    private func handle(_ event: PasteboardGate.Event) {
        switch event {
        case .willReset(let board):
            finish(board, emptying: false)
        case .didWrite(let board):
            let now = ContinuousClock.now
            let candidates = Set(sinks.compactMap { key, entry in entry.sink?.couldWrite(at: now) == true ? key : nil })
            if var write = current[board] {
                write.candidates.formUnion(candidates)
                write.lastChange = now
                current[board] = write
            } else {
                nextWrite += 1
                current[board] = Write(id: nextWrite, board: board, started: now, lastChange: now, candidates: candidates)
            }
            scheduleQuietRead(of: board)
        }
    }

    private func scheduleQuietRead(of board: PasteboardGate.Board) {
        quietTimers[board]?.cancel()
        quietTimers[board] = Task { [weak self] in
            try? await Task.sleep(for: Self.quietPeriod)
            guard !Task.isCancelled, let self, let write = self.current[board], ContinuousClock.now - write.lastChange >= Self.quietPeriod else { return }
            self.finish(board, emptying: true)
        }
    }

    /// Reads the board's current write back and files it as finished; empties the private pasteboard when asked (not
    /// inside a reset, which replaces the contents anyway).
    private func finish(_ board: PasteboardGate.Board, emptying: Bool) {
        guard var write = current.removeValue(forKey: board) else { return }
        quietTimers.removeValue(forKey: board)?.cancel()
        // Every possible session's redactor: for a write that is delivered, there is exactly one. The candidates are final
        // here, so the redaction runs on the whole text, before the cut.
        let redactors = write.candidates.sorted { $0.uuidString < $1.uuidString }.compactMap { sinks[$0]?.sink?.redact }
        if let pasteboard = PasteboardGate.captureBoard(board) {
            write.content = Self.read(pasteboard, as: board, redactingWith: redactors)
            if emptying { PasteboardGate.clearCaptureBoard(board) }
        }
        capturedCount += 1
        prune()
        guard !write.candidates.isEmpty else {
            unattributedCount += 1
            Self.log.error("a clipboard write to the \(board.rawValue, privacy: .public) pasteboard came from no session with a page call open, or ended in the last \(Int(Self.activityWindow.components.seconds), privacy: .public) s (\(Int(Self.readGrace.components.seconds), privacy: .public) s for a read); dropped")
            return
        }
        // M7 seam: a write whose only candidate has a pass-through policy (`Sink.policy`, `ClipboardPolicy`) would go to
        // the system clipboard here, through a named `PasteboardGate` entry. Until then every policy is `captureForAgent`.
        finished.append(write)
    }

    /// What the pasteboard holds, as a `ClipboardWrite`: every item's plain text, and the other types by name and size.
    /// The text and each type name are redacted whole (every function in `redactors`, in turn) before they are cut, so a
    /// secret across a cut leaves nothing the redactor could not match. At most `ClipboardWrite.maximumListedTypes` other
    /// types are listed (their data is not even read beyond that); the rest are counted.
    static func read(_ pasteboard: NSPasteboard, as board: PasteboardGate.Board,
                     redactingWith redactors: [@Sendable (String) -> String]) -> ClipboardWrite {
        func redact(_ text: String) -> String { redactors.reduce(text) { text, redactor in redactor(text) } }
        let items = pasteboard.pasteboardItems ?? []
        var texts: [String] = []
        var others: [ClipboardWrite.DataType] = []
        var omitted = 0
        for item in items {
            var itemText: String?
            for type in item.types {
                if type == .string || type.rawValue == "NSStringPboardType" {
                    if itemText == nil { itemText = item.string(forType: type) }
                } else if others.count < ClipboardWrite.maximumListedTypes {
                    let name = String(redact(type.rawValue).prefix(ClipboardWrite.maximumTypeNameLength))
                    others.append(ClipboardWrite.DataType(type: name, bytes: item.data(forType: type)?.count ?? 0))
                } else {
                    omitted += 1
                }
            }
            if let itemText { texts.append(itemText) }
        }
        let pasteboardKind = ClipboardWrite.Pasteboard(rawValue: board.rawValue) ?? .general
        guard !texts.isEmpty else {
            return ClipboardWrite(pasteboard: pasteboardKind, text: nil, otherTypes: others, omittedTypeCount: omitted, itemCount: items.count)
        }
        let whole = redact(texts.joined(separator: "\n"))
        let kept = whole.count > ClipboardWrite.maximumTextLength ? String(whole.prefix(ClipboardWrite.maximumTextLength)) : whole
        return ClipboardWrite(pasteboard: pasteboardKind, text: kept, textLength: whole.count, otherTypes: others,
                              omittedTypeCount: omitted, itemCount: items.count)
    }

    // MARK: Delivery

    /// What one session gets: its own writes, and how many were withheld or dropped.
    struct Delivery {
        var writes: [ClipboardWrite] = []
        var withheld = 0
        var dropped = 0
    }

    /// The writes of `sink`'s pages. With `since` (an action's start), only those that began then or later and are the
    /// session's alone; a withheld one waits for the session's next reply. Without it, every write of the session's, and
    /// a count of those withheld. A write still changing is given a moment to finish first.
    func deliver(to sink: Sink, since: ContinuousClock.Instant? = nil) async -> Delivery {
        func involved(_ write: Write) -> Bool {
            write.candidates.contains(sink.key) && since.map { write.started >= $0 } != false
        }
        // A write in progress (a plain-text copy is two messages: the types, then the text) gets one quiet period.
        if current.values.contains(where: { involved($0) && ContinuousClock.now - $0.lastChange < Self.quietPeriod }) {
            try? await Task.sleep(for: Self.quietPeriod)
        }
        for board in current.keys.sorted(by: { $0.rawValue < $1.rawValue }) where current[board].map(involved) == true {
            finish(board, emptying: true)
        }
        prune()
        var delivery = Delivery()
        var kept: [Write] = []
        for var write in finished {
            guard involved(write) else {
                kept.append(write)
                continue
            }
            if write.candidates == [sink.key] {
                guard let content = write.content else { continue }
                if since == nil, delivery.writes.count >= Self.maximumHeld {
                    delivery.dropped += 1
                } else {
                    delivery.writes.append(content)
                }
                continue
            }
            guard since == nil else {
                kept.append(write)
                continue
            }
            delivery.withheld += 1
            write.toldWithheld.insert(sink.key)
            let others = write.candidates.subtracting(write.toldWithheld).filter { sinks[$0]?.sink != nil }
            if !others.isEmpty { kept.append(write) }
        }
        finished = kept
        return delivery
    }

    /// Drops writes nobody collected within `pendingLifetime`.
    private func prune() {
        let now = ContinuousClock.now
        finished.removeAll { write in
            now - write.started > Self.pendingLifetime || write.candidates.allSatisfy { sinks[$0]?.sink == nil }
        }
    }

    /// Writes waiting for delivery, for tests.
    var pendingCount: Int { finished.count + current.count }
}
