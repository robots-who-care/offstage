import Foundation
import OffstageEngine

/// The `tabs` tool: list, new, select and close.
///
/// Pages open popups (`window.open`, `target=_blank`, OAuth windows) as hidden tabs of the same
/// session; they show up in `list` with the tab that opened them. The current tab, which calls
/// that name no tab act on, is defined by `TabManaging`. `list` also gives the session's name, when
/// the agent has set one with `navigate`'s `session_name`.
///
/// `new` leads its reply with the new tab's id, so a subagent that opens its own tab can pass it on
/// every call: once the agent has more than one tab open, a call that names none is refused
/// (`TabRequiredRefusal`, ofs-5uz.28).
public struct TabsTool: ToolRunning {
    private let engine: any BrowserEngine
    private let tabs: any TabManaging & SessionNaming

    public init(engine: any BrowserEngine, tabs: any TabManaging & SessionNaming) {
        self.engine = engine
        self.tabs = tabs
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let arguments = ToolArguments(call.arguments)
        switch try arguments.string("action") ?? "list" {
        case "list": return try await list(for: call.caller)
        case "new": return try await open(for: call.caller, url: arguments.string("url"))
        case "select": return try await select(for: call.caller, tab: Self.requiredTab(arguments, action: "select"))
        case "close": return try await close(for: call.caller, tab: Self.requiredTab(arguments, action: "close"))
        case let other: throw EngineError.invalidRequest("action must be list, new, select or close, not \"\(other)\"")
        }
    }

    // MARK: Actions

    private func list(for caller: CallerIdentity) async throws -> ToolReply {
        let entries = try await tabs.listTabs(for: caller)
        let peers = await tabs.profilePeers(for: caller)
        let ownName = try await tabs.sessionName(for: caller).map { " Session name: \"\($0)\"." } ?? ""
        let others = peers.isEmpty ? ""
            : " Other sessions on this profile: \(peers.map(\.words).joined(separator: ", "))." + ProfilePeer.namesNote(for: peers)
        let named = ownName + others
        // The mode (ofs-5uz.32), on its own line: a session turned read-only says so on every list.
        let mode = await (tabs as? any ReadOnlySwitching)?.readOnlyStatus(for: caller).map { [ReadOnlyText.listLine($0)] } ?? []
        guard !entries.isEmpty else {
            return ToolReply(outcome: "There are no open tabs. Navigate, or open one with action new." + named, details: mode)
        }
        let current = entries.first(where: \.isCurrent)?.id
        let outcome = "\(entries.count) open tab\(entries.count == 1 ? "" : "s")."
            + (current.map { " Current: \($0)." } ?? "") + named
        var reply = ToolReply.content(outcome, url: nil, title: nil, body: entries.map(Self.line(for:)).joined(separator: "\n"))
        reply.details = mode
        return reply
    }

    private func open(for caller: CallerIdentity, url: String?) async throws -> ToolReply {
        let address = try url.map(NavigateTool.url(from:))
        let tab = try await tabs.openNewTab(for: caller)
        let opened = Self.openedSentence(for: tab.tab)
        guard let address else { return .note(opened) }
        do {
            let outcome = try await engine.navigate(tab.tab, to: .url(address), timeout: NavigateTool.defaultTimeout)
            // Opening with an address is an action like navigate: settle before the reply (ofs-vhe.15).
            let settle = await SettleAfterAction.wait(in: tab.tab, using: engine)
            let settled = try? await PageFingerprint.capture(of: tab, using: engine, includingText: false)
            return ToolReply.action(opened, url: (settled?.url ?? outcome.url)?.absoluteString,
                                    title: settled?.title ?? outcome.title, pageChanged: true)
                .withSettle(settle)
        } catch {
            return EngineToolCall.failureReply(for: error, leading: "\(opened) It did not load:")
        }
    }

    /// The first line of `new`'s reply: the tab's id leads it (ofs-5uz.28).
    static func openedSentence(for tab: TabID) -> String {
        "\(tab): opened this tab and made it current. Pass this id as tab on your calls."
    }

    private func select(for caller: CallerIdentity, tab: String) async throws -> ToolReply {
        let target = try await tabs.selectTab(tab, for: caller)
        return .note("Tab \(target.tab) is now current.")
    }

    private func close(for caller: CallerIdentity, tab: String) async throws -> ToolReply {
        try await tabs.closeTab(tab, for: caller)
        let remaining = try await tabs.listTabs(for: caller)
        let tail = remaining.first(where: \.isCurrent).map { " Tab \($0.id) is current." } ?? " No tabs are open."
        return .note("Closed tab \(tab)." + tail)
    }

    // MARK: Arguments and text

    private static func requiredTab(_ arguments: ToolArguments, action: String) throws(EngineError) -> String {
        guard let tab = try arguments.string("tab") else { throw .invalidRequest("give the tab to \(action); list the tabs to see their ids") }
        return tab
    }

    /// One tab as a line of the untrusted block: its id and role, then the page's address and title. The tab
    /// refusal (`TabRequiredRefusal`) lists tabs with it too.
    static func line(for entry: TabEntry) -> String {
        "\(heading(for: entry))\n  url: \(entry.url ?? "about:blank")\n  title: \(oneLine(entry.title ?? ""))"
    }

    /// A tab's id and role, with nothing a page controls: `<id>`, `<id> (current)` or `<id> (opened by <id>)`.
    static func heading(for entry: TabEntry) -> String {
        var flags = entry.isCurrent ? ["current"] : []
        if let opener = entry.openedBy { flags.append("opened by \(opener)") }
        return ([entry.id] + (flags.isEmpty ? [] : ["(\(flags.joined(separator: ", ")))"])).joined(separator: " ")
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}
