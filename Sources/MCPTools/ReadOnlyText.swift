import Foundation
import OffstageEngine

/// Offstage's words about the read-only switch (ofs-5uz.32): the refusal notices, the hint on every read-only refusal, and
/// the lines `navigate`'s `read_only` and the `tabs` list give.
public enum ReadOnlyText {
    /// The hint on every refusal of a call while the session is read-only.
    public static let offHint =
        "Only the person using this Mac can turn read-only off, from this session's row in Offstage's menu bar menu; ask them if "
        + "you need to write. Reading pages still works."

    /// The refusal of `read_only: false`.
    public static let cannotTurnOff =
        "read_only only turns read-only on, never off: only the person using this Mac can turn it off, from this session's row "
        + "in Offstage's menu bar menu"

    /// The `read_only` argument of `navigate`.
    public static let argumentDescription =
        "True makes this session read-only: pages load, writes (POST, PUT, PATCH, DELETE) are refused. Only the person can turn it off."

    /// The sentence for the outcome line when read-only went on, or was on already.
    public static func turnedOn(_ turnOn: ReadOnlyTurnOn) -> String {
        if turnOn.wasAlreadyOn { return "This session is already read-only." }
        guard turnOn.change != nil else {
            return "This session is read-only now: its browser opens with every read-only layer, and writes are refused."
        }
        return "This session is read-only now: writes are refused, evaluate, sign_in and fill_totp too."
    }

    /// The detail lines for a turn-on: what happened to each tab, and any layer missing.
    public static func details(for turnOn: ReadOnlyTurnOn) -> [String] {
        guard let change = turnOn.change, !turnOn.wasAlreadyOn else { return [] }
        var lines = change.tabs.map(tabLine)
        if !change.layers.missing.isEmpty {
            lines.append("read-only layers missing: " + change.layers.missing.map { "\($0.layer.rawValue) (\($0.reason))" }.joined(separator: "; ")
                + ". The others still refuse writes.")
        }
        return lines
    }

    static func tabLine(_ change: ReadOnlyTabChange) -> String {
        switch change {
        case .replaced(let tab): "tab \(tab): its page was loaded again in a new view with every read-only layer (history kept)."
        case .reloaded(let tab): "tab \(tab): its page was loaded again under read-only."
        case .blank(let tab): "tab \(tab): blank, nothing to load again."
        case .kept(let tab, let reason): "tab \(tab): not loaded again: \(reason)."
        }
    }

    /// The `tabs` list's line while the session is read-only.
    public static func listLine(_ status: ReadOnlyStatus) -> String {
        let who = status.turnedOnBy == .profile ? "its profile's default" : "an agent"
        return "This session is read-only (turned on by \(who)): writes are refused, evaluate, sign_in and fill_totp too. \(offHint)"
    }

    // MARK: Notices

    /// One refused write, or one that went out despite read-only. The target's origin is the page's choice, so it goes in
    /// the untrusted block.
    static func notice(_ refusal: WriteRefusal, actingOn tab: TabID?) -> ReplyNotice {
        let place = refusal.tab == tab ? "" : " on tab \(refusal.tab)"
        let times = refusal.count > 1 ? " (\(refusal.count) times)" : ""
        let pageText = refusal.origin.map { "write target: \($0)" }
        let target = refusal.origin == nil ? "" : " Its target's origin is in the page block."
        if refusal.wentOut {
            let what = [refusal.method, refusal.kind.map { "\($0) request" } ?? "request"].compactMap { $0 }.joined(separator: " ")
            return ReplyNotice(line: "read-only: a \(what)\(place) went out despite read-only\(times): the request observer saw it "
                + "sent, and no layer refused it.\(target)", pageText: pageText)
        }
        return ReplyNotice(line: "read-only: Offstage refused \(words(for: refusal))\(place)\(times) (\(layerWords(refusal.layer))); "
            + "nothing was sent.\(target)", pageText: pageText)
    }

    private static func words(for refusal: WriteRefusal) -> String {
        let method = refusal.method.map { "\($0) " } ?? ""
        switch refusal.route {
        case .navigation: return "a \(method)navigation"
        case .newWindow: return "a \(method)navigation into a new window"
        case .fetch: return "a \(method)fetch"
        case .xhr: return "a \(method)XHR"
        case .beacon: return "a beacon"
        case .webSocket: return "a new WebSocket"
        case .form: return "a \(method)form submit"
        case .worker: return "a worker (its requests cannot be checked)"
        case .sharedWorker: return "a shared worker"
        case .serviceWorker: return "a service worker"
        case .webRTC: return "a WebRTC connection"
        case .webTransport: return "a WebTransport session"
        case .blockedLoad: return "a load (WebKit does not say its kind or method)"
        case .request: return "a \(method)request"
        }
    }

    private static func layerWords(_ layer: ReadOnlyLayer) -> String {
        switch layer {
        case .navigationPolicy: "navigation policy"
        case .ruleList, .ruleListReports: "rule list"
        case .featureFlags: "feature flags"
        case .pageWrapper: "page wrapper"
        case .requestObserver: "request observer"
        }
    }
}
