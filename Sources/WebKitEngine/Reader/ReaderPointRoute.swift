import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// Where input at a ref may go, by the point route (ofs-vhe.8).
struct ReaderPointTarget: Equatable, Sendable {
    let ref: String
    /// In the web view's coordinates: the main frame's viewport, CSS pixels at page zoom 1.
    let point: CGPoint
    /// In the element's own frame's viewport.
    let framePoint: CGPoint
    /// `box` (one of the element's own boxes) or `child` (a descendant's box).
    let via: String
    /// The element was scrolled into view to find the point.
    let scrolled: Bool
    /// WebKit's identity check ran on the element and passed (a uid line with `read.target-node` or
    /// `read.client-attributes`); false for an orphan, which has no uid to check.
    let identityChecked: Bool
    /// The hit at the point is in a menu-style `<select>` (the element, an ancestor or a descendant of it in the flat
    /// tree), judged in the element's own frame: a click there opens the select's native menu.
    let opensMenu: Bool
    /// The element's frame, then every frame above it, each with the script ref the guard holds there: the element in
    /// its own frame, the frame element that holds the next frame down in each frame above.
    let guardTargets: [GuardTarget]

    struct GuardTarget: Equatable, Sendable {
        let frameKey: String
        let scriptRef: String
    }
}

/// The kinds of input the point route sends at a point. Click and hover are the guard kinds of `offstageReader.guard`;
/// a scroll goes unguarded (WebKit's scroll interaction sends the page no event the guard could judge first).
enum ReaderPointerKind: String, Sendable {
    case click, hover, scroll
}

/// The point route (ofs-vhe.8): how a ref becomes a trusted input target that page script
/// cannot redirect.
///
/// 1. **Resolve** the ref against the held read, with the bridge's stale checks (`resolve`).
/// 2. **Identity** (a uid line): WebKit's identity check (`NodeIdentity`) confirms that the element the reader script
///    holds for the ref is the node the read named. The join already tied them by WebKit's own client attribute or by
///    WebKit's selector path resolved in the private world; the check closes the race a page could run against the
///    selector path, and costs a targeted extraction of one element. An orphan (a script ref, no uid) was matched by
///    the read's own description of it and has nothing to check.
/// 3. **Point**, in the element's frame, in Offstage's private world (`offstageReader.target`): boxes from the private
///    world's `getClientRects` (own boxes, then its children's, so an element with an empty box of its own, or one
///    covered where its content is not, still has a point), the center of each box's part inside the viewport, and the
///    private world's hit test there (`elementFromPoint`, through every author shadow root): the first point whose hit
///    is the element or inside it wins. When no box is in view, or every point is covered, the element is scrolled to
///    the center of the viewport and the pass runs again once. The read's rects are never used: they are the page at
///    read time.
/// 4. **Frames above**: for an element in a subframe, its point moves into each parent frame's viewport
///    (`SPIWebView.convertRect`, WebKit's mapping), and each parent's own hit test there must land on the frame element
///    that holds the frame below, asked of WebKit (the element's content window as a handle, its `WKFrameInfo`, the
///    reader's document id there), never worked out from places. So an overlay in a parent frame over the subframe is
///    a cover too.
/// 5. **Visible bounds**: the main-frame point must be inside the web view.
/// 6. **Menu gate**: a click whose hit is in a menu-style `<select>` (judged in the element's own frame, so a select in
///    a cross-origin frame counts) is a capability error (`gap: .menuGate`) while `popups.menu-gate` is missing
///    (ofs-b29), as `PickerRefusal` refuses it for other targets; the input actor's own probe sees only the main frame,
///    so it is skipped for these clicks. Like every refusal here, it is an answer: the input router never retries it by
///    script (ofs-vhe.10).
/// 7. **Input**: a guard in each of those frames (`offstageReader.guard`), then `_performInteraction` at the point
///    (`InputActor`), then the guards come off. A guard cancels the sequence whose first pointer event lands outside
///    its element, which only happens when the page changed between the hit test and the input. A scroll at a point
///    (an orphan's) has no guard: the scroll interaction sends no wheel event to judge, so a page that moves the
///    element in that moment scrolls whatever is at the point instead.
///
/// Any check that fails throws `EngineError.targetRefused` with a `TargetRefusal` naming it (and what covers the
/// element), before anything is sent; the guard's refusal (`intercepted`) comes after its event was stopped.
///
/// **Why page script cannot redirect it.** Each content world has its own JavaScript prototypes and wrappers, so a page
/// that replaces `getBoundingClientRect`, `getClientRects`, `elementFromPoint`, `elementsFromPoint`, `scrollIntoView` or
/// `setAttribute` in its own world changes nothing the private world calls, and the agent world's
/// `legacyBuiltinOverridesEnabled` is off, so named elements cannot shadow `document` members there either. Nothing is
/// written into the page for the route (no attribute, no mark). The hit test is the layout's own, the same one the
/// trusted event then takes; what page script can still do is change the page itself, which the hit test sees and the
/// guard catches. A WebKit-side hit test (`_hitTestAtPoint:inFrameCoordinateSpace:inContentWorld:`) would see the
/// same layout, but it is another private symbol, covers only the first viewport, returns text nodes about half the
/// time and was never mapped across frames (the spike 6 uid join), so the private world's hit test is used.
extension ReaderBridge {
    // MARK: Actions at a ref

    /// Runs `action`, whose target is a ref (`ElementTarget.ref`), resolved against the held read: a click or hover by
    /// the point route; a fill by text entry (`enterText`, ofs-vhe.11: paste-style by the uid or per key into the focus the
    /// private world gives, then the value read back); select by the uid (`select`); a key press or scroll at the uid when the ref has
    /// one (for a key press, the menu gate judged in the element's own frame), else at the checked point (a key press then
    /// clicks the point first, as the plan does for points, and follows the focus the click left, into a frame too). A secret
    /// action's errors are reduced to `SecretActionFailure`, as the input actor reduces them.
    func perform(_ action: PageAction, sensitivity: ActionSensitivity, redact: @escaping @Sendable (String) -> String,
                 timeout: Duration) async throws(EngineError) -> ActionOutcome {
        do {
            return try await performResolved(action, sensitivity: sensitivity, redact: redact, timeout: timeout)
        } catch {
            guard sensitivity == .carriesSecret else { throw Self.redacting(error, redact) }
            // The input actor has already reduced its own errors; keep those as they are.
            throw SecretActionFailure.reduced(error)
        }
    }

    private func performResolved(_ action: PageAction, sensitivity: ActionSensitivity, redact: @escaping @Sendable (String) -> String,
                                 timeout: Duration) async throws(EngineError) -> ActionOutcome {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "input at a ref") }
            return left
        }
        switch action {
        case .click(.ref(let ref)):
            return try await pointer(.click, at: ref, sensitivity: sensitivity, redact: redact, timeout: try remaining())
        case .hover(.ref(let ref)):
            return try await pointer(.hover, at: ref, sensitivity: sensitivity, redact: redact, timeout: try remaining())
        case .fill(.ref(let ref), let text, let replacing, let entry):
            return try await enterText(ref, text: text, replacing: replacing, mode: entry, sensitivity: sensitivity, redact: redact,
                                       timeout: try remaining())
        case .select(.ref(let ref), let value):
            return try await select(ref, value: value, redact: redact, timeout: try remaining())
        case .press(let keys, .ref(let ref)?):
            let target = try await resolve(ref, timeout: try remaining())
            if let uid = target.line.uid {
                let menuChecked = try await checkMenuForPress(target, timeout: try remaining())
                return try await input.perform(.press(keys: keys, target: .node(uid)), sensitivity: sensitivity, redact: redact,
                                               timeout: try remaining(), menuChecked: menuChecked)
            }
            _ = try await pointer(.click, at: ref, sensitivity: sensitivity, redact: redact, timeout: try remaining())
            // The click put the focus on the element, which may be inside a frame (ofs-285.1).
            return try await pressAtFocus(keys, sensitivity: sensitivity, redact: redact, timeout: try remaining(), afterClicking: ref)
        case .scroll(.ref(let ref), let direction):
            let target = try await resolve(ref, timeout: try remaining())
            if let uid = target.line.uid {
                return try await input.perform(.scroll(.node(uid), direction: direction), sensitivity: sensitivity, redact: redact,
                                               timeout: try remaining())
            }
            return try await pointer(.scroll, at: ref, direction: direction, sensitivity: sensitivity, redact: redact,
                                     timeout: try remaining())
        default:
            return try await input.perform(action, sensitivity: sensitivity, redact: redact, timeout: try remaining())
        }
    }

    /// A click, hover or scroll (`direction`) at the ref's checked point, with the guard on for a click or hover (see the
    /// extension's notes). The input goes by the SPI route (`InputActor`), or with `nsevents` by the NSEvent route
    /// (ofs-5uz.3), which never clicks a menu-style `<select>`: that is a route gap before anything is sent, whether or not
    /// the menu gate is in place.
    func pointer(_ kind: ReaderPointerKind, at ref: String, direction: ScrollDirection = .down, sensitivity: ActionSensitivity = .ordinary,
                 redact: @escaping @Sendable (String) -> String = { $0 }, timeout: Duration = .seconds(10),
                 nsevents: NSEventSender? = nil) async throws(EngineError) -> ActionOutcome {
        let deadline = ContinuousClock.now + timeout
        let target = try await pointTarget(ref, timeout: timeout)
        // 6. The menu gate, judged in the element's own frame. The NSEvent route clicks no select at all.
        if kind == .click, target.opensMenu, nsevents != nil {
            throw NSEventInput.gap(NSEventInput.menuReason, NSEventInput.menuDetail)
        }
        if kind == .click, target.opensMenu, let detail = NativePopupSuppression.menuRefusalDetail(for: webView) {
            throw .capabilityUnavailable(detail, gap: .menuGate)
        }
        let guards = kind == .scroll ? [] : await armGuards(target.guardTargets, kind: kind, ref: ref)
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else {
            await releaseGuards(guards)
            throw .timedOut(operation: "input at a ref")
        }
        let point = ElementTarget.point(x: target.point.x, y: target.point.y)
        let action: PageAction = switch kind {
        case .click: .click(point)
        case .hover: .hover(point)
        case .scroll: .scroll(point, direction: direction)
        }
        let outcome: ActionOutcome
        do {
            if let nsevents {
                outcome = try await nsevents.perform(action, deadline: ContinuousClock.now + left)
            } else {
                outcome = try await input.perform(action, sensitivity: sensitivity, redact: redact, timeout: left, menuChecked: true)
            }
        } catch {
            await releaseGuards(guards)
            throw error
        }
        let verdicts = await releaseGuards(guards)
        if let stopped = verdicts.first(where: { $0.judged == false }) {
            throw .targetRefused(ref, reason: .intercepted(by: stopped.cover ?? CoveringElement(role: "none", name: "", tag: "nothing")))
        }
        return outcome
    }

    /// The menu gate for a key press at a ref's node (Space or an arrow key on a focused `<select>` can open its menu),
    /// judged in the element's own frame, as the point route judges a click: the input actor's own probe marks the node
    /// through the main frame and cannot look into a cross-origin frame, so while `popups.menu-gate` is missing it would
    /// refuse every press there as if the field were a select. Throws the menu gate's refusal for an element in a menu-style
    /// select. Returns whether the menu was judged here (the input actor's probe is then skipped); false when the join left
    /// the line no script ref or the element did not answer, so that probe decides as before.
    private func checkMenuForPress(_ target: Target, timeout: Duration) async throws(EngineError) -> Bool {
        guard let detail = NativePopupSuppression.menuRefusalDetail(for: webView) else { return true }
        guard let scriptRef = target.scriptRef, let frame = target.frame else { return false }
        let reply = try await callInFrame("(() => { const el = offstageReader.element({ ref }); return el ? offstageReader.inMenuList(el) : null; })()",
                                          ["ref": scriptRef], frame: frame, ref: target.ref, timeout: timeout)
        guard let opensMenu = reply as? Bool else { return false }
        if opensMenu { throw .capabilityUnavailable(detail, gap: .menuGate) }
        return true
    }

    // MARK: The point

    /// Steps 1 to 5 of the point route for `ref`: where input may go, or `targetRefused` naming the check that failed.
    /// Scrolls the element (and so its frames) into view when it is out of view or covered.
    func pointTarget(_ ref: String, timeout: Duration = .seconds(10)) async throws(EngineError) -> ReaderPointTarget {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "finding a point for a ref") }
            return left
        }
        let target = try await resolve(ref, timeout: timeout)
        guard let scriptRef = target.scriptRef, let frame = target.frame, let held else { throw .targetRefused(ref, reason: .unreachable) }

        // 2. Identity.
        var identityChecked = false
        if let uid = target.line.uid {
            identityChecked = try await checkIdentity(of: scriptRef, uid: uid, in: frame, ref: ref, timeout: try remaining())
        }

        // 3 to 5, twice at most: when a frame above the element's has its point outside the viewport or covered, or
        // the point is outside the web view, the element is scrolled to the center (which scrolls every frame above)
        // and the checks run again.
        var attempt = 0
        while true {
            do {
                return try await placePoint(ref: ref, scriptRef: scriptRef, frame: frame, held: held, force: attempt > 0,
                                            identityChecked: identityChecked, timeout: try remaining())
            } catch let retry as RetryAfterScroll {
                attempt += 1
                if attempt > 1 { throw .targetRefused(ref, reason: retry.reason) }
            } catch let error as EngineError {
                throw error
            } catch {
                throw .scriptFailed(error.localizedDescription)
            }
        }
    }

    /// A refusal from a frame above the element's or from the web view's bounds, which scrolling may clear.
    private struct RetryAfterScroll: Error {
        let reason: TargetRefusal
    }

    /// Steps 3 to 5 once. Throws `EngineError`, or `RetryAfterScroll` for what a scroll may clear.
    private func placePoint(ref: String, scriptRef: String, frame: ReaderReadFrame, held: ReaderRead, force: Bool,
                            identityChecked: Bool, timeout: Duration) async throws -> ReaderPointTarget {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "finding a point for a ref") }
            return left
        }
        // 3. The point in the element's frame.
        let reply = try await callInFrame("offstageReader.target(ref, { force })", ["ref": scriptRef, "force": force], frame: frame,
                                          ref: ref, timeout: try remaining())
        guard let object = reply as? [String: Any] else { throw EngineError.scriptFailed("the reader script returned no point") }
        try Self.throwIfStale(object, ref: ref)
        switch object["status"] as? String {
        case "ok": break
        case "covered":
            let cover = Self.cover(object["cover"], inParentFrame: false)
            throw EngineError.targetRefused(ref, reason: cover.containsTarget ? .clipped(by: cover) : .covered(by: cover))
        case "no-box": throw EngineError.targetRefused(ref, reason: .noBox)
        case "out-of-view": throw EngineError.targetRefused(ref, reason: .outOfView)
        default: throw EngineError.scriptFailed("the reader script's point had no status")
        }
        guard let x = (object["x"] as? NSNumber)?.doubleValue, let y = (object["y"] as? NSNumber)?.doubleValue else {
            throw EngineError.scriptFailed("the reader script's point had no coordinates")
        }
        let framePoint = CGPoint(x: x, y: y)
        var guards = [ReaderPointTarget.GuardTarget(frameKey: frame.key, scriptRef: scriptRef)]

        // 4. Every frame above the element's.
        var mainPoint = framePoint
        if !frame.isMainFrame {
            let offset = try await requiredOffset(of: frame, in: held, ref: ref)
            mainPoint = CGPoint(x: framePoint.x + offset.x, y: framePoint.y + offset.y)
            var child = frame
            var depth = 0
            while let parentKey = child.parentKey {
                depth += 1
                guard depth <= ReaderFrames.maximumDepth + 1, let parent = held.frame(key: parentKey) else {
                    throw EngineError.targetRefused(ref, reason: .frameUnmapped)
                }
                let parentOffset = try await requiredOffset(of: parent, in: held, ref: ref)
                let local = CGPoint(x: mainPoint.x - parentOffset.x, y: mainPoint.y - parentOffset.y)
                let frameRef = try await checkFrameAbove(child, in: parent, at: local, ref: ref, timeout: try remaining())
                guards.append(ReaderPointTarget.GuardTarget(frameKey: parent.key, scriptRef: frameRef))
                child = parent
            }
        }

        // 5. Inside the web view.
        let scale = webView.pageZoom * webView.magnification
        let viewPoint = CGPoint(x: mainPoint.x * scale, y: mainPoint.y * scale)
        guard webView.bounds.contains(viewPoint) else { throw RetryAfterScroll(reason: .outOfView) }
        return ReaderPointTarget(ref: ref, point: viewPoint, framePoint: framePoint, via: object["via"] as? String ?? "box",
                                 scrolled: object["scrolled"] as? Bool ?? false, identityChecked: identityChecked,
                                 // A reply that does not say counts as a select: with no gate, an unknown target is not worth a menu.
                                 opensMenu: object["opensMenu"] as? Bool ?? true, guardTargets: guards)
    }

    /// Step 2 alone for `ref`, timed, for the ref oracle's cost measurement (`WebKitEngine.checkedIdentity`): whether the
    /// check ran and passed, and how long it took. Nil for a line with no uid or no script ref (nothing to check).
    func timedIdentity(_ ref: String, timeout: Duration = .seconds(10)) async throws(EngineError) -> (checked: Bool, duration: Duration)? {
        let target = try await resolve(ref, timeout: timeout)
        guard let uid = target.line.uid, let scriptRef = target.scriptRef, let frame = target.frame else { return nil }
        let clock = ContinuousClock()
        let start = clock.now
        let checked = try await checkIdentity(of: scriptRef, uid: uid, in: frame, ref: ref, timeout: timeout)
        return (checked, clock.now - start)
    }

    /// The identity check for a uid line (step 2). Returns whether it ran; throws `identityMismatch` when WebKit names
    /// another node, `staleRef` when the element is gone.
    func checkIdentity(of scriptRef: String, uid: String, in frame: ReaderReadFrame, ref: String,
                       timeout: Duration) async throws(EngineError) -> Bool {
        let features = SPIFeatures.of(webView)
        guard features.isUsable(.targetNode) || features.isUsable(.clientAttributes) else { return false }
        let value = try await callInFrame("offstageReader.handle(ref)", ["ref": scriptRef], frame: frame, ref: ref, timeout: timeout)
        guard let handle = value as? WKJSHandle else { throw .staleRef(ref, reason: .elementGone) }
        switch try await NodeIdentity.check(handle, is: uid, crossOriginFrame: frame.isCrossOrigin ? frame.info : nil, in: webView,
                                            timeout: min(timeout, .seconds(5))) {
        case .same: return true
        // WebKit cannot say (the element has no uid now, and no node carries the read's), or cannot check at all: the
        // hit test still holds the input to the ref's element.
        case .unconfirmed, .unavailable: return false
        case .different: throw .targetRefused(ref, reason: .identityMismatch)
        }
    }

    /// Step 4 for one frame: the hit test of `parent` at `point` (its viewport) must land on the frame element that
    /// holds `child`. Returns that element's script ref in `parent`, for the guard.
    private func checkFrameAbove(_ child: ReaderReadFrame, in parent: ReaderReadFrame, at point: CGPoint, ref: String,
                                 timeout: Duration) async throws -> String {
        let reply = try await callInFrame("offstageReader.frameHit(x, y)", ["x": point.x, "y": point.y], frame: parent, ref: ref,
                                          timeout: timeout)
        guard let object = reply as? [String: Any] else { throw EngineError.scriptFailed("the reader script returned no hit") }
        switch object["status"] as? String {
        case "ok": break
        case "out-of-view", "none": throw RetryAfterScroll(reason: .outOfView)
        default: throw EngineError.scriptFailed("the reader script's hit had no status")
        }
        if object["isFrame"] as? Bool == true, let handle = object["window"] as? WKJSHandle, let frameRef = object["ref"] as? String,
           await frameKey(of: handle) == child.key {
            return frameRef
        }
        throw RetryAfterScroll(reason: .covered(by: Self.cover(object["cover"], inParentFrame: true)))
    }

    /// The read's key for the frame whose window `handle` stands for: WebKit's `WKFrameInfo` for it, and the reader
    /// script's document id there. Nil when WebKit cannot tell or the frame does not answer.
    private func frameKey(of handle: WKJSHandle) async -> String? {
        guard let info = await ReaderFrames.frameInfo(for: handle) else { return nil }
        return try? await ReaderScript.call("offstageReader.documentId", in: webView, frame: info, world: world, timeout: .seconds(3)) as? String
    }

    static func cover(_ value: Any?, inParentFrame: Bool) -> CoveringElement {
        let object = value as? [String: Any] ?? [:]
        return CoveringElement(role: object["role"] as? String ?? "none", name: object["name"] as? String ?? "",
                               tag: object["tag"] as? String ?? "nothing", inParentFrame: inParentFrame,
                               containsTarget: object["containsTarget"] as? Bool ?? false)
    }

    // MARK: The guard

    struct ArmedGuard {
        let frame: ReaderReadFrame
        let token: String
        /// A frame above the element's (its guard holds the frame element).
        let isAbove: Bool
    }

    struct GuardVerdict {
        /// True: the first event landed on the element; false: elsewhere (stopped); nil: no event reached this frame.
        let judged: Bool?
        let cover: CoveringElement?
    }

    /// Arms the guard in each target's frame. A frame whose guard cannot be armed goes without one (a script failure);
    /// a stale element there fails the action.
    private func armGuards(_ targets: [ReaderPointTarget.GuardTarget], kind: ReaderPointerKind, ref: String) async -> [ArmedGuard] {
        var armed: [ArmedGuard] = []
        for (index, target) in targets.enumerated() {
            guard let frame = held?.frame(key: target.frameKey) else { continue }
            let reply = try? await callInFrame("offstageReader.guard(ref, kind)", ["ref": target.scriptRef, "kind": kind.rawValue],
                                               frame: frame, ref: ref, timeout: .seconds(3))
            guard let object = reply as? [String: Any], object["status"] as? String == "ok", let token = object["token"] as? String else {
                continue
            }
            armed.append(ArmedGuard(frame: frame, token: token, isAbove: index > 0))
        }
        return armed
    }

    /// Takes the guards off and returns what each saw. A frame that cannot be reached (it navigated, a dialog paused it)
    /// reports nothing: its guard removes itself at its first event after 5 s.
    @discardableResult
    private func releaseGuards(_ guards: [ArmedGuard]) async -> [GuardVerdict] {
        var verdicts: [GuardVerdict] = []
        for armed in guards {
            guard let reply = try? await ReaderScript.call("offstageReader.unguard(token)", arguments: ["token": armed.token], in: webView,
                                                           frame: armed.frame.info, world: world, documentId: armed.frame.key,
                                                           timeout: .seconds(2)) as? [String: Any],
                  reply["status"] as? String == "ok" else { continue }
            let judged = reply["judged"] as? Bool
            verdicts.append(GuardVerdict(judged: judged, cover: judged == false ? Self.cover(reply["cover"], inParentFrame: armed.isAbove) : nil))
        }
        return verdicts
    }
}
