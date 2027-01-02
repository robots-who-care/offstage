import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The script input route's dispatcher (`Reader/offstage-script-input.js`, embedded by ReaderScriptPlugin as
/// `ScriptInputSource`). It runs in the agent world next to the reader script, whose helpers it uses, and is installed
/// lazily by the first call into a frame's world, like the reader itself.
@MainActor
enum ScriptInputScript {
    /// The script's `VERSION`. A test checks that the two agree.
    static let version = 5
    static let globalName = "offstageScriptInput"
    static var source: String { ScriptInputSource.text }

    /// An expression for `ReaderScript.body(returning:)` (which installs the reader first): installs the dispatcher in
    /// the frame's world unless this version is there, then evaluates `call` on it (`click(ref, x, y)`).
    static func expression(_ call: String) -> String {
        """
        (() => {
          if (!(globalThis.\(globalName) && globalThis.\(globalName).version === \(version))) {
        \(source)
          }
          return \(globalName).\(call);
        })()
        """
    }
}

/// The script input route (ofs-vhe.9; docs/architecture.md, "Script input route"): the floor under the trusted routes,
/// the input router's last driver (`ScriptInputDriver`, ofs-vhe.10): taken when the capability record lacks the
/// interaction SPI an action needs, when the SPI route could not do an action and sent nothing, or when a test forces it.
/// Every action is one call into the element's frame in Offstage's agent world, so page script cannot redirect it, and
/// every event the dispatcher sends there reaches the page with `isTrusted` false. That call counts as sent for the
/// router (`InputAttempt.willSend`), even when the dispatcher then refuses (conservative: never sent twice).
///
/// - **Click, hover**: at a ref, the point route's steps 1 to 6 first (`pointTarget`: stale checks, WebKit's identity
///   check, the private world's point and hit test with scroll-in, the frames above, the web view's bounds), with the same
///   `targetRefused` reasons; then, in the same call that dispatches, the hit test again at that point, which must land on
///   the element or inside it (else `covered` or `clipped`, nothing sent), the refusals (disabled; a click on a
///   `<select>` or a picker input), and the events. At a point: the hit test there, frame by frame down to the frame that
///   holds it. A node id is refused: it would ignore covers.
/// - **Fill, select, scroll**: at a ref, on its element in its frame (no hit test, as the SPI goes by node). A scroll at a
///   point goes to what is hit there. A fill is text entry's (ofs-vhe.11, `enterTextByScript`): WebKit's editing command
///   `insertText` for a text field, text area or editable content (`ActionRoute.scriptEditing`, trusted input events), the
///   dispatcher's setter and untrusted events for a date, time, color or range field, then the value read back.
/// - **Press**: refused (`capabilityUnavailable`): synthetic key events type nothing, move no focus and submit nothing.
///
/// The route's own refusals (a press, a node id, a click on a `<select>` or a picker input) are `capabilityUnavailable`
/// with `gap: .notOnRoute(.script)`; the router rules out a press and a node id before calling here.
///
/// **Secrets.** A fill's text crosses only as a call argument, never in script source; the dispatcher returns counts and
/// states, never text. A `carriesSecret` action returns `ActionOutcome.filledSummary` or fails with a
/// `SecretActionFailure` category, as the input actor does, and a secret that the field's maxlength would cut is refused
/// instead of typed short. Nothing here logs.
extension ReaderBridge {
    func performByScript(_ action: PageAction, sensitivity: ActionSensitivity, redact: @escaping @Sendable (String) -> String,
                         timeout: Duration) async throws(EngineError) -> ActionOutcome {
        let secret = sensitivity == .carriesSecret
        do {
            if case .fill(let target, let text, let replacing, let entry) = action {
                return try await enterTextByScript(target, text: text, replacing: replacing, mode: entry, sensitivity: sensitivity,
                                                   redact: redact, timeout: timeout)
            }
            if case .select(let target, let value) = action {
                let (summary, match) = try await selectByScript(target, value: value, deadline: ScriptDeadline(timeout))
                return ActionOutcome(summary: secret ? ActionOutcome.filledSummary : redact(summary), route: .script,
                                     optionMatch: secret ? nil : match)
            }
            let summary = try await runByScript(action, secret: secret, deadline: ScriptDeadline(timeout))
            return ActionOutcome(summary: secret ? ActionOutcome.filledSummary : redact(summary), route: .script)
        } catch {
            guard secret else { throw error.redacted(by: redact) }
            throw SecretActionFailure.reduced(error)
        }
    }

    private func runByScript(_ action: PageAction, secret: Bool, deadline: ScriptDeadline) async throws(EngineError) -> String {
        switch action {
        case .click(let target): return try await pointerByScript(.click, at: target, deadline: deadline)
        case .hover(let target): return try await pointerByScript(.hover, at: target, deadline: deadline)
        case .fill(let target, let text, let replacing, _):
            // Text entry (`enterTextByScript`) takes fills before this; kept for completeness.
            let (ref, scriptRef, frame) = try await scriptTarget(target, action: "fill", deadline: deadline)
            InputAttempt.willSend()
            let reply = try await callInFrame(ScriptInputScript.expression("fill(ref, text, replacing, secret)"),
                                              ["ref": scriptRef, "text": text, "replacing": replacing, "secret": secret],
                                              frame: frame, ref: ref, timeout: try deadline.remaining())
            return try Self.fillSummary(reply, ref: ref, replacing: replacing)
        case .select(let target, let value):
            // `performByScript` takes selects before this (`selectByScript`, with how the option matched); kept for completeness.
            return try await selectByScript(target, value: value, deadline: deadline).summary
        case .press:
            throw .capabilityUnavailable(Self.pressDetail, gap: .notOnRoute(.script))
        case .scroll(let target, let direction):
            let delta = Self.scrollDelta(direction, viewport: webView.bounds.size)
            switch target {
            case .point(let x, let y):
                let label = Self.pointLabel(x, y)
                let (frame, local) = try await framePoint(x: x, y: y, label: label, deadline: deadline)
                InputAttempt.willSend()
                let reply = try await ReaderScript.call(ScriptInputScript.expression("scroll(null, x, y, dx, dy)"),
                                                        arguments: ["x": local.x, "y": local.y, "dx": delta.width, "dy": delta.height],
                                                        in: webView, frame: frame, world: world, timeout: try deadline.remaining())
                return try Self.scrollSummary(reply, ref: label, direction: direction)
            case .ref, .node, .role, .text:
                let (ref, scriptRef, frame) = try await scriptTarget(target, action: "scroll", deadline: deadline)
                InputAttempt.willSend()
                let reply = try await callInFrame(ScriptInputScript.expression("scroll(ref, null, null, dx, dy)"),
                                                  ["ref": scriptRef, "dx": delta.width, "dy": delta.height],
                                                  frame: frame, ref: ref, timeout: try deadline.remaining())
                return try Self.scrollSummary(reply, ref: ref, direction: direction)
            }
        }
    }

    // MARK: Select

    /// A select at its element in its frame: the dispatcher finds the option by the rule every route shares (by value, else
    /// by trimmed label; `offstageReader.matchOption`, ofs-6kw, ofs-pel), chooses it by its index and sends `input` and
    /// `change`. Returns the summary and how the text matched the option (`OptionMatch`, ofs-vhe.19).
    private func selectByScript(_ target: ElementTarget, value: String,
                                deadline: ScriptDeadline) async throws(EngineError) -> (summary: String, match: OptionMatch?) {
        let (ref, scriptRef, frame) = try await scriptTarget(target, action: "select", deadline: deadline)
        InputAttempt.willSend()
        let reply = try await callInFrame(ScriptInputScript.expression("select(ref, wanted)"), ["ref": scriptRef, "wanted": value],
                                          frame: frame, ref: ref, timeout: try deadline.remaining())
        let summary = try Self.selectSummary(reply, ref: ref, wanted: value)
        let match = ((reply as? [String: Any])?["by"] as? String).flatMap(OptionMatch.init(rawValue:))
        return (summary, match)
    }

    // MARK: Click and hover

    private func pointerByScript(_ kind: ReaderPointerKind, at target: ElementTarget, deadline: ScriptDeadline) async throws(EngineError) -> String {
        let call = ScriptInputScript.expression("\(kind.rawValue)(ref, x, y)")
        switch target {
        case .ref(let ref):
            let point = try await pointTarget(ref, timeout: try deadline.remaining())
            if kind == .click, point.opensMenu { throw .capabilityUnavailable(Self.pickerDetail("select"), gap: .notOnRoute(.script)) }
            guard let own = point.guardTargets.first, let frame = held?.frame(key: own.frameKey) else {
                throw .targetRefused(ref, reason: .unreachable)
            }
            InputAttempt.willSend()
            let reply = try await callInFrame(call, ["ref": own.scriptRef, "x": point.framePoint.x, "y": point.framePoint.y],
                                              frame: frame, ref: ref, timeout: try deadline.remaining())
            return try Self.pointerSummary(kind, reply, ref: ref)
        case .point(let x, let y):
            let label = Self.pointLabel(x, y)
            let (frame, local) = try await framePoint(x: x, y: y, label: label, deadline: deadline)
            InputAttempt.willSend()
            let reply = try await ReaderScript.call(call, arguments: ["ref": NSNull(), "x": local.x, "y": local.y], in: webView,
                                                    frame: frame, world: world, timeout: try deadline.remaining())
            return try Self.pointerSummary(kind, reply, ref: label)
        case .node(let node):
            throw .capabilityUnavailable(Self.nodeDetail(node), gap: .notOnRoute(.script))
        case .role, .text:
            throw ElementTarget.unresolvedLocator
        }
    }

    /// The frame that holds the point (x, y) of the web view, and the point in that frame's viewport: the main frame's
    /// hit test at the point, and while it lands on a frame element, that frame's (WebKit names the frame from the
    /// element's window, `frames.convert-rect` places it), at most `ReaderFrames.maximumDepth` levels down. Without the mapping, a
    /// point inside a frame is the capability error `frameUnreachableError`.
    private func framePoint(x: Double, y: Double, label: String, deadline: ScriptDeadline) async throws(EngineError) -> (WKFrameInfo?, CGPoint) {
        let scale = webView.pageZoom * webView.magnification
        let main = CGPoint(x: x / scale, y: y / scale)
        var frame: WKFrameInfo?
        var local = main
        for _ in 0...ReaderFrames.maximumDepth {
            let reply = try await ReaderScript.call("offstageReader.frameHit(x, y)", arguments: ["x": local.x, "y": local.y], in: webView,
                                                    frame: frame, world: world, timeout: try deadline.remaining())
            guard let object = reply as? [String: Any], object["status"] as? String == "ok", object["isFrame"] as? Bool == true,
                  let handle = object["window"] as? WKJSHandle else { return (frame, local) }
            guard let child = await ReaderFrames.frameInfo(for: handle) else { throw .targetRefused(label, reason: .frameUnmapped) }
            guard SPIFeatures.of(webView).isUsable(.frameRectConversion) else {
                throw Self.frameUnreachableError(label, crossOrigin: isCrossOrigin(child))
            }
            guard let offset = await liveOffset(of: child) else { throw .targetRefused(label, reason: .frameUnmapped) }
            frame = child
            local = CGPoint(x: main.x - offset.x, y: main.y - offset.y)
        }
        return (frame, local)
    }

    // MARK: Targets

    /// The ref, its script ref and its frame, for an action on the element itself. A point is not a target for these
    /// (`invalidRequest`); a node id needs the SPI.
    func scriptTarget(_ target: ElementTarget, action: String,
                              deadline: ScriptDeadline) async throws(EngineError) -> (String, String, ReaderReadFrame) {
        let ref: String
        switch target {
        case .ref(let value): ref = value
        case .node(let node): throw .capabilityUnavailable(Self.nodeDetail(node), gap: .notOnRoute(.script))
        case .point: throw .invalidRequest("\(action) needs a ref from a read, not a point")
        case .role, .text: throw ElementTarget.unresolvedLocator
        }
        let resolved = try await resolve(ref, timeout: try deadline.remaining())
        guard let scriptRef = resolved.scriptRef, let frame = resolved.frame else { throw .targetRefused(ref, reason: .unreachable) }
        return (ref, scriptRef, frame)
    }

    // MARK: Replies

    /// The dispatcher's reply as an object, after its stale check.
    private static func object(_ reply: Any?, ref: String) throws(EngineError) -> [String: Any] {
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the script input returned nothing") }
        try throwIfStale(object, ref: ref)
        return object
    }

    /// A role token from the page, cleaned the way covers are (`CoveringElement`).
    private static func role(_ object: [String: Any]) -> String {
        CoveringElement(role: object["role"] as? String ?? "", name: "", tag: "").role
    }

    static func pointerSummary(_ kind: ReaderPointerKind, _ reply: Any?, ref: String) throws(EngineError) -> String {
        let object = try object(reply, ref: ref)
        switch object["status"] as? String {
        case "ok": break
        case "covered":
            let cover = cover(object["cover"], inParentFrame: false)
            throw .targetRefused(ref, reason: cover.containsTarget ? .clipped(by: cover) : .covered(by: cover))
        case "out-of-view": throw .targetRefused(ref, reason: .outOfView)
        case "disabled": throw .targetRefused(ref, reason: .disabled)
        case "picker": throw .capabilityUnavailable(pickerDetail(object["kind"] as? String ?? "select"), gap: .notOnRoute(.script))
        default: throw .scriptFailed("the script input's reply had no status")
        }
        let route = ActionRoute.script.summary
        guard kind == .click else {
            return "Moved the pointer onto the element (\(role(object))) with \(route); CSS :hover does not follow them."
        }
        var text = "Clicked the element (\(role(object))) with \(route)."
        if object["pointerDownCanceled"] as? Bool == true { text += " The page canceled pointerdown, so mousedown and mouseup were not sent and the focus did not move." }
        if object["mouseDownCanceled"] as? Bool == true { text += " The page canceled mousedown, so the focus did not move." }
        if object["clickCanceled"] as? Bool == true { text += " The page canceled the click, so its default action did not run." }
        return text
    }

    static func fillSummary(_ reply: Any?, ref: String, replacing: Bool) throws(EngineError) -> String {
        let object = try object(reply, ref: ref)
        switch object["status"] as? String {
        case "ok": break
        case "disabled": throw .targetRefused(ref, reason: .disabled)
        case "read-only": throw .targetRefused(ref, reason: .notEditable)
        case "file": throw untypeable(kind: "file", role: "")
        case "not-text": throw untypeable(kind: "none", role: object["role"] as? String ?? "")
        case "rejected-value":
            throw .invalidRequest("this \(CoveringElement(role: object["type"] as? String ?? "", name: "", tag: "").role) field does not take that text, "
                + "so nothing was typed (a date takes the form 2026-12-24, a time 13:45, a color #1a2b3c, a number digits)")
        case "canceled": throw .actionFailed("the page canceled the input (its beforeinput listener called preventDefault), so nothing was typed")
        case "too-long": throw .actionFailed("the field's maxlength is shorter than the text, so nothing was typed")
        default: throw .scriptFailed("the script input's reply had no status")
        }
        let typed = (object["typed"] as? NSNumber)?.intValue ?? 0
        let cut = (object["cut"] as? NSNumber)?.intValue ?? 0
        let field = "the element (\(role(object)))"
        var text = typed == 0 && replacing && cut == 0
            ? "Cleared \(field) with \(ActionRoute.script.summary)."
            : "Typed \(typed) character\(typed == 1 ? "" : "s") into \(field) with \(ActionRoute.script.summary)."
        if cut > 0 { text += " The field's maxlength left out the last \(cut), as a keyboard would." }
        if object["adjusted"] as? Bool == true { text += " The field dropped line breaks or edge spaces from the text, as it does for pasted text." }
        return text
    }

    /// The summary of a select's reply, or its error: a text that chose nothing fails with the `optionMismatch` the SPI route
    /// gives for the same select and text (`ReaderOptionMatch`).
    static func selectSummary(_ reply: Any?, ref: String, wanted: String) throws(EngineError) -> String {
        let object = try object(reply, ref: ref)
        switch object["status"] as? String {
        case "not-select": throw SelectRules.notASelect
        case "disabled": throw .targetRefused(ref, reason: .disabled)
        default: break
        }
        _ = try ReaderOptionMatch.require(object, wanted: wanted)
        let index = ((object["index"] as? NSNumber)?.intValue ?? 0) + 1
        let count = (object["count"] as? NSNumber)?.intValue ?? 0
        return "Chose option \(index) of \(count) and told the page with input and change, with \(ActionRoute.script.summary)."
    }

    static func scrollSummary(_ reply: Any?, ref: String, direction: ScrollDirection) throws(EngineError) -> String {
        let object = try object(reply, ref: ref)
        switch object["status"] as? String {
        case "ok": break
        case "covered":
            let cover = cover(object["cover"], inParentFrame: false)
            throw .targetRefused(ref, reason: cover.containsTarget ? .clipped(by: cover) : .covered(by: cover))
        case "out-of-view": throw .targetRefused(ref, reason: .outOfView)
        default: throw .scriptFailed("the script input's reply had no status")
        }
        let area = object["area"] as? String == "element" ? "the scrollable area" : "the page"
        let moved = (object["moved"] as? NSNumber)?.doubleValue ?? 0
        guard moved > 0 else { return "Nothing scrolled: \(area) is already at its end going \(direction.rawValue) (script route, untrusted)." }
        return "Scrolled \(area) \(direction.rawValue) by script (script route, untrusted: it sends no input event, so the page sees only scroll events)."
    }

    // MARK: Details

    static func pointLabel(_ x: Double, _ y: Double) -> String { "point \(Int(x.rounded())),\(Int(y.rounded()))" }

    static func nodeDetail(_ node: String) -> String {
        "the script route (untrusted script events) acts on refs from a read and on points, not on a WebKit node id (\(node)); "
            + "that needs \(SPIFeature.interactionByNode.rawValue)"
    }

    static let pressDetail = "press is not available on the script route (untrusted script events): synthetic key events type nothing, "
        + "move no focus and submit no form, so they cannot stand in for keys; it needs \(SPIFeature.interactionKeyPress.rawValue). "
        + "Use fill for text"

    /// Why a click on a `<select>` or a picker input is refused on the script route, and what to use instead.
    static func pickerDetail(_ kind: String) -> String {
        let prefix = "the script route (untrusted script events) does not click"
        switch kind {
        case "select": return "\(prefix) a <select>: choose its option with select"
        case "file": return "\(prefix) a file input: it takes files, which Offstage does not upload yet"
        default:
            let label = ["datetime-local": "date and time", "color": "color"][kind] ?? CoveringElement(role: kind, name: "", tag: "").role
            return "\(prefix) a \(label) field, whose click opens a picker: type the value with fill (a date as 2026-12-24, "
                + "a time as 13:45, a color as #1a2b3c)"
        }
    }

    /// One viewport in `direction`, as the SPI's scroll takes it.
    static func scrollDelta(_ direction: ScrollDirection, viewport: CGSize) -> CGSize {
        switch direction {
        case .up: CGSize(width: 0, height: -viewport.height)
        case .down: CGSize(width: 0, height: viewport.height)
        case .left: CGSize(width: -viewport.width, height: 0)
        case .right: CGSize(width: viewport.width, height: 0)
        }
    }
}

/// One deadline for every call of a script action.
struct ScriptDeadline {
    let instant: ContinuousClock.Instant

    init(_ timeout: Duration) { instant = .now + timeout }

    func remaining() throws(EngineError) -> Duration {
        let left = ContinuousClock.now.duration(to: instant)
        guard left > .zero else { throw .timedOut(operation: "script input") }
        return left
    }
}
