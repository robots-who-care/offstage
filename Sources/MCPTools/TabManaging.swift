import OffstageEngine

/// One tab as the `tabs` tool lists it.
public struct TabEntry: Sendable, Equatable {
    public var id: String
    public var url: String?
    public var title: String?
    /// The tab whose page opened this one (a popup); nil for tabs the agent opened.
    public var openedBy: String?
    /// Whether calls that name no tab act on this one.
    public var isCurrent: Bool

    public init(id: String, url: String?, title: String?, openedBy: String?, isCurrent: Bool) {
        self.id = id
        self.url = url
        self.title = title
        self.openedBy = openedBy
        self.isCurrent = isCurrent
    }
}

/// What the `tabs` tool asks of the session registry, on top of finding a tab.
///
/// The current tab is the one a call acts on when it names none. A tab the agent opens becomes
/// current; selecting makes one current; a popup the page opens does not (it is listed, with
/// `openedBy`, and the agent selects it); when the current tab closes, the tab that opened it
/// becomes current, else the newest remaining. While more than one open tab was opened by the agent
/// (popups aside), a call that names no tab is refused instead (`TabRequiredRefusal`, ofs-5uz.28).
public protocol TabManaging: TabResolving {
    /// The caller's tabs, oldest first, including popups the engine opened that the registry has
    /// not been told about yet. A caller with no browser session yet has none.
    func listTabs(for caller: CallerIdentity) async throws(EngineError) -> [TabEntry]

    /// Opens a blank tab and makes it current. It counts as one the agent opened.
    func openNewTab(for caller: CallerIdentity) async throws(EngineError) -> TabTarget

    /// Makes the named tab current.
    func selectTab(_ tab: String, for caller: CallerIdentity) async throws(EngineError) -> TabTarget

    /// Closes the named tab.
    func closeTab(_ tab: String, for caller: CallerIdentity) async throws(EngineError)
}
