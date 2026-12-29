import Foundation
import OffstageEngine

/// The `tabs` tool: list, new, select and close (docs/feature-priorities.md section 5).
///
/// Pages open popups (`window.open`, `target=_blank`, OAuth windows) as hidden tabs of the same
/// session; they show up in `list` with the tab that opened them. The current tab, which calls
/// that name no tab act on, is defined by `TabManaging`. `list` also gives the session's name, when
/// the agent has set one with `navigate`'s `session_name`.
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
        let named = try await tabs.sessionName(for: caller).map { " Session name: \"\($0)\"." } ?? ""
        guard !entries.isEmpty else { return .note("There are no open tabs. Navigate, or open one with action new." + named) }
        let current = entries.first(where: \.isCurrent)?.id
        let outcome = "\(entries.count) open tab\(entries.count == 1 ? "" : "s")."
            + (current.map { " Current: \($0)." } ?? "") + named
        return .content(outcome, url: nil, title: nil, body: entries.map(Self.line(for:)).joined(separator: "\n"))
    }

    private func open(for caller: CallerIdentity, url: String?) async throws -> ToolReply {
        let address = try url.map(NavigateTool.url(from:))
        let tab = try await tabs.openNewTab(for: caller)
        guard let address else { return .note("Opened tab \(tab.tab) and made it current.") }
        do {
            let outcome = try await engine.navigate(tab.tab, to: .url(address), timeout: NavigateTool.defaultTimeout)
            // Opening with an address is an action like navigate: settle before the reply (ofs-vhe.15).
            let settle = await SettleAfterAction.wait(in: tab.tab, using: engine)
            let settled = try? await PageFingerprint.capture(of: tab, using: engine, includingText: false)
            return ToolReply.action("Opened tab \(tab.tab) and made it current.", url: (settled?.url ?? outcome.url)?.absoluteString,
                                    title: settled?.title ?? outcome.title, pageChanged: true)
                .withSettle(settle)
        } catch {
            return .failure("Opened tab \(tab.tab) and made it current, but it did not load: \(EngineToolCall.message(for: error))")
        }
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

    /// One tab as a line of the untrusted block: its id and role, then the page's address and title.
    private static func line(for entry: TabEntry) -> String {
        var flags = entry.isCurrent ? ["current"] : []
        if let opener = entry.openedBy { flags.append("opened by \(opener)") }
        let heading = ([entry.id] + (flags.isEmpty ? [] : ["(\(flags.joined(separator: ", ")))"])).joined(separator: " ")
        return "\(heading)\n  url: \(entry.url ?? "about:blank")\n  title: \(oneLine(entry.title ?? ""))"
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}
