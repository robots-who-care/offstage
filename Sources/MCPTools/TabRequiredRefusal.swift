/// A tab-scoped call that named no tab while its session has more than one open tab the agent opened
/// (docs/decisions.md, "Subagent tabs"; ofs-5uz.28).
///
/// Subagents share their parent's connection and browser session, and Offstage cannot tell them apart, so
/// the current tab may be the one another agent just opened or selected. Such a call is refused before
/// anything is sent to a page. `ContractToolHandler` turns the refusal into an error reply: Offstage's lines
/// name the tabs by id, and their addresses and titles, which pages control, sit in the untrusted block
/// exactly as the tabs tool's list puts them.
public struct TabRequiredRefusal: Error, Sendable, Equatable, CustomStringConvertible {
    /// How many open tabs the agent opened: two or more. Popups a page opened are not counted.
    public var agentTabCount: Int
    /// Every open tab of the session, popups included, oldest first, as the tabs tool lists them.
    public var tabs: [TabEntry]

    /// The tabs are kept as given with the current-tab flag cleared: no call acts on the current tab while
    /// this refusal applies, and the flag could point an agent at another agent's tab.
    public init(agentTabCount: Int, tabs: [TabEntry]) {
        self.agentTabCount = agentTabCount
        self.tabs = tabs.map { entry in
            var entry = entry
            entry.isCurrent = false
            return entry
        }
    }

    /// The outcome line.
    public var description: String {
        "Nothing was sent: \(agentTabCount) tabs that agents opened are open in this session, so a call must name its tab."
    }

    /// The error reply: the outcome, the tab ids in Offstage's words, what subagents should do, and the list in
    /// the page block.
    public var reply: ToolReply {
        let ids = tabs.map(TabsTool.heading(for:)).joined(separator: "; ")
        return ToolReply(
            outcome: description, isError: true,
            page: PageContent(body: tabs.map(TabsTool.line(for:)).joined(separator: "\n")),
            details: [
                "tabs: \(ids). Call again with tab set to one of them; the page block has their addresses and titles.",
                "Subagents share this browser session: each opens its own tab with tabs new and passes its id as tab on every call.",
            ])
    }
}
