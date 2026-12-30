import Foundation
import MCP

/// What a steps call did, and the one reply it makes of it (`StepsToolHandler`).
///
/// The reply's first line is Offstage's outcome for the whole call. Then each step that ran has a header line,
/// `step 2 of 4: click` (with ` (failed)` on the one that failed, or ` (cancelled)` on one a cancel ended), followed by
/// that step's reply exactly as the response contract rendered it, its untrusted block whole. After a stop a last line
/// lists the steps not run: `not run: step 3 (fill), step 4 (read)`. Page text is only ever inside the steps' own blocks.
///
/// Within the inline limit (`ResponseContract.spillLimit`) that is the whole reply. Above it, the whole text is saved to a
/// `steps-` file in the session's spill folder, and the reply keeps the outcome, the file's lines and, under each header,
/// Offstage's own lines of that step (everything before its untrusted block): every step's, or the failed (or cancelled)
/// step's and the others' outcome lines, or every step's outcome line cut short, whichever is the first to fit. Content other than
/// text that a step's reply carried follows the text, in step order.
struct StepsReport {
    /// One step that ran, and its reply as the agent would have received it on its own.
    struct Ran {
        var tool: V1Tool
        var result: CallTool.Result

        /// The reply's text items, joined.
        var text: String {
            result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
        }
    }

    /// Why the call ended before its last step. Indexes count from 0; the reply numbers steps from 1.
    enum Stop: Equatable {
        /// The step at this index replied with an error.
        case failed(at: Int)
        /// The step at this index was not started: its bound would have taken the call past its limit.
        case limit(before: Int, elapsed: Duration, bound: Duration, limit: Duration)
        /// The call was cancelled before the step at this index started.
        case cancelled(before: Int)
        /// The call was cancelled while the step at this index ran, and the step replied with an error, the cancel's.
        case cancelledStep(at: Int)
        /// The person paused every session while the call ran (ofs-ml8.13), so the step at this index was not started.
        case paused(before: Int)
    }

    /// How a step's reply appears in the inline reply.
    enum Detail {
        /// All of it, its untrusted block included.
        case whole
        /// Offstage's own lines, before its untrusted block.
        case ownLines
        /// Its outcome line, the first, cut at `outcomeLength` characters.
        case outcome
    }

    /// The longest outcome line the last inline form keeps.
    static let outcomeLength = 200

    /// Every step the call planned, by tool.
    var planned: [V1Tool]
    var ran: [Ran] = []
    var stop: Stop?

    init(planned: [V1Tool]) {
        self.planned = planned
    }

    /// An error unless every step ran and none failed.
    var isError: Bool { stop != nil }

    // MARK: Lines

    /// Offstage's outcome for the whole call.
    var outcome: String {
        let count = planned.count
        switch stop {
        case nil:
            return count == 1 ? "Ran the one step." : "Ran all \(count) steps in order."
        case .failed(let index):
            let rest = notRunPhrase(from: index + 1).map { ", so \($0)" } ?? ""
            return "Step \(index + 1) of \(count) (\(planned[index].rawValue)) failed\(rest)."
        case .limit(let index, let elapsed, let bound, let limit):
            return "Stopped before step \(index + 1) of \(count) (\(planned[index].rawValue)): its bound of \(WaitTool.seconds(bound)) "
                + "would take this call past its limit of \(Self.minutes(limit)) (\(WaitTool.seconds(elapsed)) have gone), so "
                + "\(notRunPhrase(from: index) ?? ""). Run the rest in another call."
        case .cancelled(before: let index):
            return "The call was cancelled before step \(index + 1) of \(count), so \(notRunPhrase(from: index) ?? "")."
        case .cancelledStep(let index):
            let rest = notRunPhrase(from: index + 1).map { ", so \($0)" } ?? ""
            return "The call was cancelled during step \(index + 1) of \(count) (\(planned[index].rawValue))\(rest)."
        case .paused(before: let index):
            let done = index == 0 ? "No step ran" : (index == 1 ? "Step 1 ran and is reported below" : "Steps 1 to \(index) ran and are reported below")
            return "paused: the person paused every session from Offstage's menu bar icon while this call ran, so it stopped before "
                + "step \(index + 1) of \(count) (\(planned[index].rawValue)) and \(notRunPhrase(from: index) ?? ""). \(done). "
                + SessionPause.nextStep
        }
    }

    /// The header line above the step at `index`.
    func header(_ index: Int) -> String {
        let mark = switch stop {
        case .failed(index)?: " (failed)"
        case .cancelledStep(index)?: " (cancelled)"
        default: ""
        }
        return "step \(index + 1) of \(planned.count): \(planned[index].rawValue)\(mark)"
    }

    /// The step whose error reply ended the call: the one that failed, or the one a cancel ended.
    var endingStep: Int? {
        switch stop {
        case .failed(let index)?, .cancelledStep(let index)?: index
        default: nil
        }
    }

    /// The last line when steps were not run: each by number and tool.
    var notRunLine: String? {
        guard ran.count < planned.count else { return nil }
        let first = ran.count
        return "not run: " + (first..<planned.count).map { "step \($0 + 1) (\(planned[$0].rawValue))" }.joined(separator: ", ")
    }

    /// `step 4 was not run`, `steps 3 and 4 were not run`, `steps 3 to 6 were not run`; nil when no step is left.
    private func notRunPhrase(from index: Int) -> String? {
        let count = planned.count
        switch count - index {
        case ...0: return nil
        case 1: return "step \(count) was not run"
        case 2: return "steps \(index + 1) and \(count) were not run"
        default: return "steps \(index + 1) to \(count) were not run"
        }
    }

    private static func minutes(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        guard seconds >= 60, seconds % 60 == 0 else { return WaitTool.seconds(duration) }
        return seconds == 60 ? "1 minute" : "\(seconds / 60) minutes"
    }

    // MARK: The reply

    /// The combined reply: whole when it fits the contract's inline limit, otherwise saved to a file with each step's own
    /// lines inline.
    func result(contract: ResponseContract, caller: CallerIdentity) -> CallTool.Result {
        let others = ran.flatMap { step in step.result.content.filter { if case .text = $0 { false } else { true } } }
        let whole = compose(facts: []) { _ in .whole }
        let limit = contract.spillLimit
        guard whole.unicodeScalars.count > limit else { return CallTool.Result(content: [.text(whole)] + others, isError: isError) }
        let facts = spill(whole, contract: contract, caller: caller)
        let ending = endingStep
        let forms: [(Int) -> Detail] = [{ _ in .ownLines }, { $0 == ending ? .ownLines : .outcome }, { _ in .outcome }]
        var text = ""
        for form in forms {
            text = compose(facts: facts, detail: form)
            if text.unicodeScalars.count <= limit { break }
        }
        return CallTool.Result(content: [.text(text)] + others, isError: isError)
    }

    /// The reply's lines: the outcome, `facts`, each step's header and its reply in the given detail, the not-run line.
    func compose(facts: [String], detail: (Int) -> Detail) -> String {
        var lines = [outcome] + facts
        for (index, step) in ran.enumerated() {
            lines.append(header(index))
            let text = step.text
            switch detail(index) {
            case .whole:
                lines.append(text)
            case .ownLines:
                lines += Self.ownLines(of: text)
            case .outcome:
                let first = text.prefix { $0 != "\n" }
                lines.append(first.count > Self.outcomeLength ? String(first.prefix(Self.outcomeLength)) + "…" : String(first))
            }
        }
        if let notRunLine { lines.append(notRunLine) }
        return lines.joined(separator: "\n")
    }

    /// The lines of a rendered reply before its untrusted block: Offstage's own (`ResponseContract`'s layout puts the
    /// block last, and page text inside it cannot open a block of its own: `ResponseContract.neutralizingMarker`).
    static func ownLines(of text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        return Array(lines.prefix { $0 != "<\(ResponseContract.markerName)>" })
    }

    /// Saves the whole reply to the session's spill folder; returns the lines that say where it is, or why it is not.
    private func spill(_ whole: String, contract: ResponseContract, caller: CallerIdentity) -> [String] {
        let limit = contract.spillLimit
        let reason: String
        if let store = contract.spillStore {
            do {
                let record = try store.spill(whole, session: ResponseContract.sessionKey(for: caller), label: V1Tool.steps.rawValue)
                return [
                    "spilled: the combined reply is over \(limit) characters, so all of it is in the file; below, each step keeps "
                        + "Offstage's own lines, or only its outcome line where they do not fit",
                    "file: \(record.path)",
                    "size: \(record.characters) characters, \(record.bytes) bytes",
                ]
            } catch {
                reason = "\(error)"
            }
        } else {
            reason = "no spill folder is available"
        }
        // Not an error of its own: the steps ran, and calling again would run them again.
        return ["file: none: the combined reply is over \(limit) characters and could not be saved to a file (\(reason)), "
            + "so each step keeps only Offstage's own lines, or its outcome line where they do not fit, and its page content "
            + "is left out"]
    }
}
