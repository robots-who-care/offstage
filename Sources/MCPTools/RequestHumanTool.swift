import Foundation
import MCP
import OffstageEngine

/// The `request_human` tool (ofs-ml8.6; docs/architecture.md, "request_human"): the agent asks the person to step in, for a
/// captcha, a one-time approval or a decision only they can make, and the call waits until they hand the page back.
///
/// - **Arguments.** `reason` (required): one sentence in the agent's words, shown to the person in the menu's handoff card
///   and the window; made one line and safe as a session name is (`SessionName.sanitized`), cut to `reasonLimit` characters,
///   and with every double quotation mark, guillemet and corner bracket made a plain apostrophe (`unquoted`), because the
///   card shows it inside quotation marks and a mark of the agent's own could close them early, so that its next words
///   would look like Offstage's. `timeoutMs`: how long to wait for the person to take the page over, `defaultTimeout` by
///   default, raised to `minimumTimeout` and capped at `maximumTimeout` (the reply says so). `tab`: the tab to hand over,
///   which becomes the session's current tab so the person's Show Session shows it; else the current tab, as every tool
///   picks it (with several tabs the agent opened, a call that names none is refused with the list).
/// - **While it waits.** The session waits for the person (`HumanHandoffs`): the menu's handoff card shows the reason and
///   the deadline, the icon shows needs you, and the handoff's notification posts; the call is marked waiting for the person
///   (`HumanWait`, so the Mac may idle-sleep); and an MCP progress notification goes out every `progressInterval` (15 s),
///   saying how long is left, so the client's idle timeout does not end the call. A call that joins a handoff another call
///   of the session began waits on that handoff's deadline: its progress and a timed-out reply count from the handoff's
///   start and state the handoff's time limit, not the joining call's own.
/// - **Taking over.** The person opens the session's window (Show Session). From then on the deadline no longer applies:
///   the call waits until they hand the page back, however long they take.
/// - **Results.** Handed back (they closed the window or pressed Hand Back), Couldn't Do It (they pressed it), timed out
///   (nobody took over in time) or canceled (the call, or its session, ended). Each reply says what happened and what to do
///   next, and names the page where it is now (url and title, in the untrusted block). Only a hand-back is a success.
/// - **Refused** before it starts while every session is paused, or while the person already has the session's window open
///   (after the human lease's brief wait), as every action is (`PauseClass`).
public struct RequestHumanTool: ToolRunning {
    /// How long the call waits for the person to take the page over when `timeoutMs` is not given.
    public static let defaultTimeout: Duration = .seconds(600)
    /// The shortest wait a call can ask for; a shorter `timeoutMs` is raised to it.
    public static let minimumTimeout: Duration = .seconds(5)
    /// The longest wait a call can ask for; a longer `timeoutMs` is capped.
    public static let maximumTimeout: Duration = .seconds(1800)
    /// The longest reason shown, in characters.
    public static let reasonLimit = 200
    /// How often a progress notification goes out while the call waits: within the 15 to 20 s the client's idle timeout
    /// allows.
    public static let progressInterval: Duration = .seconds(15)
    /// The arguments the schema has.
    static let argumentNames: Set<String> = ["reason", "timeoutMs", "tab"]

    /// What the call asks for.
    struct Request: Equatable {
        var reason: String
        var timeout: Duration
        var tab: String?
        /// Offstage's line when the reason was cut or the time limit changed.
        var notes: [String] = []
    }

    private let tabs: any TabManaging
    private let handoffs: HumanHandoffs
    private let progressInterval: Duration

    public init(tabs: any TabManaging, handoffs: HumanHandoffs, progressInterval: Duration = RequestHumanTool.progressInterval) {
        self.tabs = tabs
        self.handoffs = handoffs
        self.progressInterval = progressInterval
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let request = try Self.parse(call.arguments)
        guard let session = call.caller.claudeSessionID else {
            throw EngineError.invalidRequest("request_human needs a Claude Code session: this helper was started without "
                + "CLAUDE_CODE_SESSION_ID, so the person has no session to open")
        }
        guard try await !tabs.listTabs(for: call.caller).isEmpty else {
            throw EngineError.invalidRequest("there is no page to hand over yet: open one with navigate, then call request_human")
        }
        // The tab the person's Show Session shows is the session's current one.
        let target = if let tab = request.tab {
            try await tabs.selectTab(tab, for: call.caller)
        } else {
            try await tabs.resolveTab(for: call.caller, requested: nil)
        }
        let end = await HumanWait.during { await waitReporting(session: session, request: request) }
        let page = try? await tabs.listTabs(for: call.caller).first { $0.id == target.tab.rawValue }
        return Self.reply(end, request: request, page: page.map { PageContent(url: $0.url, title: $0.title) },
                          handedOverTab: target.tab.rawValue)
    }

    /// Waits for the handoff's end, sending a progress notification every `progressInterval` meanwhile: the time since the
    /// handoff began against its time limit, which for a call that joined a pending handoff are that handoff's.
    private func waitReporting(session: String, request: Request) async -> HandoffEnd {
        let handoffs = handoffs
        let interval = progressInterval
        let timeout = request.timeout
        return await withTaskGroup(of: HandoffEnd?.self) { group in
            group.addTask { await handoffs.wait(session: session, reason: request.reason, timeout: timeout) }
            group.addTask {
                let ownStart = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard !Task.isCancelled else { break }
                    let pending = handoffs.pending(in: session)
                    let elapsed = ContinuousClock.now - (pending?.started ?? ownStart)
                    let limit = pending?.timeout ?? timeout
                    let takenOver = pending?.isTakenOver ?? false
                    await ToolProgress.report?(Self.seconds(elapsed), takenOver ? nil : Self.seconds(limit),
                                               Self.progressMessage(takenOver: takenOver, left: limit - elapsed))
                }
                return nil
            }
            var ended: HandoffEnd?
            for await result in group {
                if let result {
                    ended = result
                    group.cancelAll()
                }
            }
            return ended ?? HandoffEnd(result: .canceled, tookOver: false, waited: .zero)
        }
    }

    // MARK: Arguments

    static func parse(_ values: [String: Value]) throws(EngineError) -> Request {
        let unknown = values.keys.filter { !argumentNames.contains($0) }.sorted()
        if !unknown.isEmpty {
            throw .invalidRequest("request_human takes reason, timeoutMs and tab, not \(unknown.joined(separator: ", "))")
        }
        let arguments = ToolArguments(values)
        guard let raw = try arguments.string("reason") else {
            throw .invalidRequest("give a reason: one sentence saying what the person needs to do")
        }
        guard let reason = SessionName.sanitized(raw, limit: reasonLimit) else {
            throw .invalidRequest("reason has nothing a person could read: give one sentence saying what they need to do")
        }
        var request = Request(reason: unquoted(reason.text), timeout: defaultTimeout, tab: try arguments.string("tab"))
        if reason.wasShortened { request.notes.append("reason cut to \(reasonLimit) characters for the person") }
        if let milliseconds = try arguments.milliseconds("timeoutMs") {
            let asked = Duration.milliseconds(milliseconds)
            if asked < minimumTimeout {
                request.timeout = minimumTimeout
                request.notes.append("timeoutMs raised to \(spoken(minimumTimeout)) (asked for \(spoken(asked)))")
            } else if asked > maximumTimeout {
                request.timeout = maximumTimeout
                request.notes.append("timeoutMs capped at \(spoken(maximumTimeout)) (asked for \(spoken(asked)))")
            } else {
                request.timeout = asked
            }
        }
        return request
    }

    /// The marks that open or close a quotation: the ASCII and typographic double quotation marks, the low and reversed
    /// ones, the guillemets (double and single), the CJK corner brackets and double prime quotation marks, the fullwidth and
    /// halfwidth forms, and the characters that look like a double quotation mark (double primes, the modifier letters, the
    /// Hebrew gershayim, the ornamental quotation marks). Single quotation marks and the apostrophe stay: they cannot close
    /// the card's double quotation marks, and words need them.
    static let quotationMarks: Set<Unicode.Scalar> = [
        "\u{0022}", "\u{00AB}", "\u{00BB}", "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{2039}", "\u{203A}",
        "\u{2E42}", "\u{300C}", "\u{300D}", "\u{300E}", "\u{300F}", "\u{301D}", "\u{301E}", "\u{301F}", "\u{FE41}",
        "\u{FE42}", "\u{FE43}", "\u{FE44}", "\u{FF02}", "\u{FF62}", "\u{FF63}", "\u{02BA}", "\u{02DD}", "\u{02EE}",
        "\u{05F4}", "\u{2033}", "\u{2036}", "\u{275D}", "\u{275E}", "\u{1F676}", "\u{1F677}", "\u{1F678}",
    ]

    /// `text` with each of `quotationMarks` made a plain apostrophe: the handoff card shows the reason inside quotation
    /// marks, and none of the agent's own can close them, so nothing after it reads as Offstage's words.
    static func unquoted(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { quotationMarks.contains($0) ? "'" : $0 }))
    }

    // MARK: Replies

    /// The reply for a handoff's end: one line saying what happened, then what to do next. `handedOverTab` is the tab the
    /// call handed over; the reply names the tab the person last showed in the window only when it is another one.
    static func reply(_ end: HandoffEnd, request: Request, page: PageContent?, handedOverTab: String? = nil) -> ToolReply {
        let waited = spoken(end.waited)
        var reply: ToolReply
        switch end.result {
        case .handedBack:
            reply = .note(end.tookOver
                ? "handed back: the person took the page over and handed it back after \(waited)."
                : "handed back: the person handed the page back after \(waited), without opening it.")
            reply.details.append("Read the page before you act: it may have changed while the person had it.")
        case .couldntDoIt:
            reply = .failure("couldn't do it: the person took the page over but could not do what you asked, and handed it back "
                + "after \(waited).")
            reply.details.append("Do not ask again for the same step unless they say so. Read the page, then try another way, or "
                + "tell the user what is blocked.")
        case .timedOut:
            reply = .failure("timed out: nobody took the page over within \(spoken(end.timeout ?? request.timeout)). Nothing was done.")
            reply.details.append("The person may be away. Try another way, or tell the user what you need from them; call "
                + "request_human again when they say they are back.")
        case .canceled:
            reply = .failure(end.reason.map { "canceled: \($0) while the call waited for the person. Nothing more was done." }
                ?? "canceled: the call was canceled while it waited for the person. Nothing more was done.")
        }
        if let shown = end.personShowedTab, shown != handedOverTab, [.handedBack, .couldntDoIt].contains(end.result) {
            reply.details.append("In the window the person last showed tab \(shown). Your current tab is unchanged; name \(shown) "
                + "as tab to act on that one.")
        }
        reply.details += request.notes
        if end.result == .handedBack || end.result == .couldntDoIt { reply.page = page }
        return reply
    }

    /// What a progress notification says.
    static func progressMessage(takenOver: Bool, left: Duration) -> String {
        takenOver ? "The person has the page; waiting for them to hand it back."
            : "Waiting for the person to take the page over (\(spoken(max(left, .zero))) left)."
    }

    /// A duration as a reply says it: "42 s", "1 min 12 s", "10 min".
    static func spoken(_ duration: Duration) -> String {
        let total = Int(seconds(duration).rounded())
        let (minutes, secondsLeft) = (total / 60, total % 60)
        if minutes == 0 { return "\(secondsLeft) s" }
        return secondsLeft == 0 ? "\(minutes) min" : "\(minutes) min \(secondsLeft) s"
    }

    static func seconds(_ duration: Duration) -> Double {
        PersonApprovals.seconds(duration)
    }
}
