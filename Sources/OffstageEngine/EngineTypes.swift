import Foundation

/// Identifies a browser session. One Claude Code session maps to one browser session.
public struct SessionID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// Identifies a tab, unique across sessions.
public struct TabID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// How a session stores its cookies and site data.
public struct SessionOptions: Sendable, Equatable {
    public enum Storage: Sendable, Equatable {
        /// Kept in memory and lost on unload: tests and throwaway sessions.
        case ephemeral
        /// A persistent profile, so logins survive restarts. The same identifier reopens it.
        case persistent(profile: UUID)
    }

    public var storage: Storage

    public init(storage: Storage) {
        self.storage = storage
    }
}

/// One open tab, as listed by `tabs(in:)`.
public struct TabSummary: Sendable, Equatable {
    public let tab: TabID
    public let url: URL?
    public let title: String?

    public init(tab: TabID, url: URL?, title: String?) {
        self.tab = tab
        self.url = url
        self.title = title
    }
}

/// Where `navigate` goes.
public enum NavigationTarget: Sendable, Equatable {
    case url(URL)
    case back
    case forward
    case reload
}

/// Where a navigation ended.
public struct NavigationOutcome: Sendable, Equatable {
    /// The page's URL after redirects.
    public let url: URL?
    public let title: String?
    /// The main document's HTTP status, or nil when the page did not come over HTTP.
    public let statusCode: Int?
    /// Every URL the navigation passed through before `url`, in order.
    public let redirectedFrom: [URL]
    /// True when the page committed but had not finished loading when the timeout came. The
    /// page is usable; its subresources are still arriving.
    public let isStillLoading: Bool

    public init(url: URL?, title: String?, statusCode: Int? = nil, redirectedFrom: [URL] = [], isStillLoading: Bool = false) {
        self.url = url
        self.title = title
        self.statusCode = statusCode
        self.redirectedFrom = redirectedFrom
        self.isStillLoading = isStillLoading
    }
}

/// The first main-frame load that began while an action ran, as it stood when the action and its settle ended
/// (`BrowserEngine.watchingNextLoad(in:during:)`, ofs-vhe.15).
public enum MainFrameLoad: Sendable, Equatable {
    /// No main-frame load began. The page may still have changed without one (script, a same-document URL change),
    /// and a load that began before the watch (a page paused in its own load handler) is not counted.
    case none
    /// One began and had not committed a document yet: the next page had not arrived.
    case pending
    /// One finished, or committed and was still loading (`NavigationOutcome.isStillLoading`).
    case loaded(NavigationOutcome)
    /// One began and failed: a network error, an HTTP 4xx or 5xx page, a refused download, or its tab closed.
    case failed(EngineError)
}

/// What `read` returns.
public enum ReadMode: Sendable, Equatable {
    /// The visible text (`innerText`), read from an isolated world.
    case text
    /// The visible text as Markdown (ofs-5uz.5): what `text` reads, in the same order and frame sections, with headings,
    /// lists, links (each target in its shortest form that resolves to the same address against the page's URL, or a
    /// frame's against that frame's), code, quotes and small tables marked up.
    case markdown
    /// The engine's structured snapshot, with refs that `PageAction` can target (`PageContent.snapshot`). The read
    /// becomes the one refs resolve against, replacing the previous snapshot read of the tab.
    case snapshot
}

/// A page read.
public struct PageContent: Sendable, Equatable {
    public let url: URL?
    public let title: String?
    /// The read as text: the visible text, or for a snapshot every line in the reader's line format.
    public let body: String
    /// The structured snapshot (`ReadMode.snapshot`); nil for other modes.
    public let snapshot: PageSnapshot?
    /// The page loaded another document during the read, so the engine read it again, once, in the document that replaced
    /// it (ofs-5uz.4): everything here is the new document's.
    public var readAgainAfterNavigation: Bool
    /// The tab is hidden and the page is waiting on rendering a hidden tab never does, so what it adds after that is not
    /// in this read (ofs-od0); nil otherwise. A read never takes the tab live for it (ofs-24d).
    public var renderingWait: RenderingWait?

    public init(url: URL?, title: String?, body: String, snapshot: PageSnapshot? = nil, readAgainAfterNavigation: Bool = false,
                renderingWait: RenderingWait? = nil) {
        self.url = url
        self.title = title
        self.body = body
        self.snapshot = snapshot
        self.readAgainAfterNavigation = readAgainAfterNavigation
        self.renderingWait = renderingWait
    }
}

/// What an action targets: a ref from the tab's latest snapshot read, a role and name or a text the engine resolves to a
/// ref (ofs-vhe.12), a WebKit node id, or a point in the viewport (CSS pixels, top-left origin).
public enum ElementTarget: Sendable, Equatable {
    /// A WebKit node id (`uid`) from a text extraction, sent to WebKit as it is: WebKit acts on the node
    /// itself, scrolling it in and ignoring anything that covers it. Dev tools and tests use it; agents use `ref`.
    case node(String)
    case point(x: Double, y: Double)
    /// A ref from the tab's latest snapshot read (a uid such as `177` or a script ref such as `s1x2.3`),
    /// resolved against that read (ofs-vhe.8). A click, a hover, and a key press or scroll at a ref with no
    /// uid go by the point route: the element is scrolled into view, a point of its own (or of a child) is
    /// hit-tested in Offstage's private world, and the input goes to that point only when the hit is the
    /// element or inside it; otherwise the action fails with `EngineError.targetRefused`. Fill, select, and a
    /// key press or scroll at a ref with a uid go to WebKit's node id.
    case ref(String)
    /// The element whose snapshot role is `role` and, with `name`, whose shown name matches it: case-insensitive substring
    /// by default, the whole string case-sensitively with `exact` (`ElementLocator`). The engine reads the page again for
    /// the action, which becomes the tab's held read, resolves the target to one ref there, and acts on that ref exactly as
    /// on `.ref`; `ActionOutcome.resolvedTarget` names it. More than one match fails with `EngineError.ambiguousTarget`, none
    /// with `targetNotFound`, both before anything is sent.
    case role(String, name: String? = nil, exact: Bool = false)
    /// The element that shows `text`: a line whose shown name or text matches it, a line without a ref standing for its
    /// nearest ancestor with one (`ElementLocator`). Resolved as `role` is.
    case text(String, exact: Bool = false)

    /// The locator a role or text target carries; nil for a ref, a node and a point.
    public var locator: ElementLocator? {
        switch self {
        case .role(let role, let name, let exact): .role(role, name: name, exact: exact)
        case .text(let text, let exact): .text(text, exact: exact)
        case .node, .point, .ref: nil
        }
    }

    /// What every input path below the router says of a role or text target that reached it unresolved: the engine
    /// resolves them to a ref before routing (ofs-vhe.12), so this is a bug, never an answer to the agent.
    public static let unresolvedLocator = EngineError.invalidRequest("a role or text target must be resolved to a ref before the input route sees it")
}

/// One input action.
public enum PageAction: Sendable, Equatable {
    case click(ElementTarget)
    case hover(ElementTarget)
    /// Text entry into a field (ofs-vhe.11): `replacing` replaces the field's value, otherwise the text goes after it; `entry`
    /// says how the text goes in (`TextEntryMode`: automatic, the default, paste-style or per-key). At a ref the field's value
    /// is read back afterward and the outcome says whether it matches (`ActionOutcome.textEntry`).
    case fill(ElementTarget, text: String, replacing: Bool, entry: TextEntryMode = .automatic)
    /// Real key presses into the focused element, or into `target` after clicking it. Each key is
    /// its own interaction, so a six-box code advances between them.
    case press(keys: String, target: ElementTarget?)
    /// Chooses the option of a `<select>` that `value` names, in two tiers (ofs-pel): the options whose value is `value`
    /// exactly, or, when none is, those whose trimmed label is `value` trimmed. Matches in that tier with different values
    /// choose nothing (`OptionMismatch`, ambiguous); matches that share one value choose the first that is enabled. The
    /// option's value goes to WebKit's `selectMenuItem` (measured: it matches by value, not by label;
    /// harness/fixtures/notes/select-change.md), the option is then made the selected one by its index when WebKit chose
    /// another with the same value, and the page is told with `input` and `change` events afterward; the select is never
    /// clicked. At a ref the outcome says how the option matched (`ActionOutcome.optionMatch`); a text that chooses nothing
    /// fails with `EngineError.optionMismatch`, which lists the options.
    case select(ElementTarget, value: String)
    /// Scrolls the scrollable area at `target` by `direction`.
    case scroll(ElementTarget, direction: ScrollDirection)
}

extension PageAction {
    /// What the action is aimed at; nil for a key press into whatever has the focus.
    public var target: ElementTarget? {
        switch self {
        case .click(let target), .hover(let target), .fill(let target, _, _, _), .select(let target, _), .scroll(let target, _): target
        case .press(_, let target): target
        }
    }

    /// The same action aimed at `target` instead (a key press without a target stays without one).
    public func retargeted(to target: ElementTarget) -> PageAction {
        switch self {
        case .click: .click(target)
        case .hover: .hover(target)
        case .fill(_, let text, let replacing, let entry): .fill(target, text: text, replacing: replacing, entry: entry)
        case .press(let keys, let old): .press(keys: keys, target: old == nil ? nil : target)
        case .select(_, let value): .select(target, value: value)
        case .scroll(_, let direction): .scroll(target, direction: direction)
        }
    }
}

/// Where a scroll goes. One step is one viewport page.
public enum ScrollDirection: String, Sendable, Equatable, CaseIterable {
    case up, down, left, right
}

/// Whether an action carries a resolved secret (a password or one-time code). The engine returns
/// WebKit's summary and error text only for `ordinary` actions: that text can quote what was typed.
public enum ActionSensitivity: Sendable, Equatable {
    case ordinary
    case carriesSecret
}

/// What the engine reported after an action.
public struct ActionOutcome: Sendable, Equatable {
    /// What a secret-carrying action reports on success, in place of the engine's description.
    public static let filledSummary = "filled"
    /// What a secret-carrying fill reports when its text went in but the field's value could not be read back to verify it
    /// (`TextEntryReport.unreadable`, ofs-vhe.11): the page replaced the field or left the document right after the input.
    public static let unverifiedFillSummary = "filled, not verified"

    /// The engine's description of what happened, when it gives one. Always nil, or one of the fixed `filledSummary` and
    /// `unverifiedFillSummary`, for an action that carries a secret; otherwise, on the script route, it says the input
    /// was untrusted script events. `route` says so in every case.
    public let summary: String?
    /// A confirm or prompt that opened while the action ran and is now held. The page is paused
    /// until it is answered, so the action returned as soon as the dialog opened instead of waiting
    /// for the page (ofs-vhe.17). Nil when no dialog is held.
    public let openedDialog: PageDialog?
    /// The route that delivered the action (ofs-vhe.9): trusted input through WebKit's interaction SPI, or untrusted
    /// script events. Nil when the engine does not say (a stub engine).
    public let route: ActionRoute?
    /// The routes that could not do the action before `route` did (the input router, ofs-vhe.10), in the order they were
    /// tried, each with why; empty when the first route tried did it. A route the capability record rules out is not
    /// tried, so it is not listed. The action tools show these on the reply's input line
    /// (`ToolReply.withInput(from:)`), so an agent knows when its click arrived as script events because the trusted
    /// route failed.
    public let failedRoutes: [RouteFailure]
    /// What the page wrote to the clipboard while the action ran (ofs-vhe.32): kept off the system clipboard and given
    /// here, text redacted by the engine's redactor. A write the engine cannot tie to this session alone, or one made
    /// after the action, comes on the session's next reply instead (`PageNotices.clipboardWrites`).
    ///
    /// The action tools (the click tool, ofs-vhe.18, and ofs-vhe.19-20) must put these in their reply with
    /// `ToolReply.withClipboardWrites(from:)` before `withPageNotices`; nothing else reports them.
    public let clipboardWrites: [ClipboardWrite]
    /// For a role or text target (ofs-vhe.12), the element it resolved to, by ref, in the read the engine took for the
    /// action (now the tab's held read), so the agent can use the ref next. Its `name` is page text. Nil for a ref, node
    /// or point target.
    public let resolvedTarget: ResolvedTarget?
    /// For an action at a ref with actionability checks (ofs-vhe.13), how they went: the checks passed, the time in them,
    /// and how long the action waited for its element when it waited at all (`ActionabilityReport.waited`), so the click
    /// and fill tools can say so. Nil for an action that checks nothing (a scroll, a key press at an element with a node id,
    /// a node or point target) and for a dialog that cut the action short.
    public let actionability: ActionabilityReport?
    /// For a fill at a ref (ofs-vhe.11), how its text went in and whether the field's value, read back afterward, is what the
    /// fill should have produced (`TextEntryReport`). An ordinary fill whose value differs still succeeds, with the field's
    /// shown value in `TextEntryReport.mismatch` (page text, already redacted); a secret-carrying one fails instead. Nil for
    /// every other action, a fill at a node id or a point, and a dialog that cut the action short.
    public let textEntry: TextEntryReport?
    /// For a select at a ref (ofs-vhe.19), how the text given matched the option chosen: its label or its value. Nil for every
    /// other action, a select at a node id, and a dialog that cut the action short.
    public let optionMatch: OptionMatch?

    public init(summary: String?, openedDialog: PageDialog? = nil, route: ActionRoute? = nil, failedRoutes: [RouteFailure] = [],
                clipboardWrites: [ClipboardWrite] = [], resolvedTarget: ResolvedTarget? = nil, actionability: ActionabilityReport? = nil,
                textEntry: TextEntryReport? = nil, optionMatch: OptionMatch? = nil) {
        self.summary = summary
        self.openedDialog = openedDialog
        self.route = route
        self.failedRoutes = failedRoutes
        self.clipboardWrites = clipboardWrites
        self.resolvedTarget = resolvedTarget
        self.actionability = actionability
        self.textEntry = textEntry
        self.optionMatch = optionMatch
    }

    /// The same outcome, saying which route delivered it and which routes could not before it.
    public func delivered(by route: ActionRoute, after failedRoutes: [RouteFailure] = []) -> ActionOutcome {
        ActionOutcome(summary: summary, openedDialog: openedDialog, route: route, failedRoutes: failedRoutes, clipboardWrites: clipboardWrites,
                      resolvedTarget: resolvedTarget, actionability: actionability, textEntry: textEntry, optionMatch: optionMatch)
    }

    /// The same outcome with the clipboard writes made during the action.
    public func withClipboardWrites(_ writes: [ClipboardWrite]) -> ActionOutcome {
        ActionOutcome(summary: summary, openedDialog: openedDialog, route: route, failedRoutes: failedRoutes, clipboardWrites: writes,
                      resolvedTarget: resolvedTarget, actionability: actionability, textEntry: textEntry, optionMatch: optionMatch)
    }

    /// The same outcome, naming the element a role or text target resolved to.
    public func resolved(to target: ResolvedTarget?) -> ActionOutcome {
        ActionOutcome(summary: summary, openedDialog: openedDialog, route: route, failedRoutes: failedRoutes, clipboardWrites: clipboardWrites,
                      resolvedTarget: target, actionability: actionability, textEntry: textEntry, optionMatch: optionMatch)
    }

    /// The same outcome with how its actionability checks went.
    public func withActionability(_ report: ActionabilityReport?) -> ActionOutcome {
        ActionOutcome(summary: summary, openedDialog: openedDialog, route: route, failedRoutes: failedRoutes, clipboardWrites: clipboardWrites,
                      resolvedTarget: resolvedTarget, actionability: report, textEntry: textEntry, optionMatch: optionMatch)
    }
}

/// An input route that could not do an action, and why, so the router tried the next route (ofs-vhe.10). Only these
/// reasons ever move an action to another route, and only when the failed route had sent the page nothing; every other
/// failure (a refusal, a stale ref, a bad request, a page that rejected the input) is the action's answer.
public struct RouteFailure: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// What the route needs is missing on this Mac now: the feature's name (`input.interaction.click`), or the web
        /// view's text extraction switch. Found when the route came to use it, after the capability record let it start
        /// (a key press at a ref with no WebKit node id clicks its point first, which needs the click route).
        case unavailable(String)
        /// WebKit refused the interaction call: nothing of it reached the page, and nothing was sent before it.
        case refusedByWebKit
        /// The route cannot address the target: the SPI route fills and selects by WebKit node id, and the ref's element
        /// has none (a widget the extraction gave no uid).
        case targetUnaddressable
        /// The route ran out of time before it sent the page anything.
        case timedOutBeforeSending
        /// The route does not take this action on this target, found once the target was looked at and before anything
        /// was sent (ofs-5uz.3): the NSEvent route never clicks a `<select>`, enters no fixed-form value and types into no
        /// frame. The text is Offstage's own fixed words, never the page's.
        case notOnRoute(String)
    }

    /// The route that failed.
    public let route: ActionRoute
    public let reason: Reason

    public init(route: ActionRoute, reason: Reason) {
        self.route = route
        self.reason = reason
    }

    /// Why, in a few words that never quote the page, WebKit or a typed value: what the tool reply shows.
    public var reasonText: String {
        switch reason {
        case .unavailable(let what): "\(what) is unavailable"
        case .refusedByWebKit: "WebKit refused the interaction before anything reached the page"
        case .targetUnaddressable: "the element has no WebKit node id, which this route needs"
        case .timedOutBeforeSending: "it timed out before sending anything"
        case .notOnRoute(let why): why
        }
    }
}

/// How an action reached the page (ofs-vhe.9). The router (ofs-vhe.10) orders the routes from the capability record;
/// every action outcome names the one that ran. A tool reply carries it as MCPTools' `InputRoute`.
public enum ActionRoute: String, Sendable, Equatable, CaseIterable {
    /// Trusted input through WebKit's text-extraction interaction SPI (`_performInteraction`), inside the page's process.
    case spi
    /// Trusted input through `NSEvent`s sent to the live host window of the page's own view, through
    /// `-[NSWindow sendEvent:]` (M5, ofs-5uz.3): a tab hosted live only.
    case nsevent
    /// Synthetic DOM events dispatched from Offstage's private content world: the floor when the SPI is missing. The page
    /// sees them with `isTrusted` false, CSS `:hover` does not follow them, and key presses are not available.
    case script
    /// A paste-style fill on the script route (ofs-vhe.11): WebKit's editing command `insertText`, run from Offstage's private
    /// content world after focusing the field there. The page sees trusted `beforeinput` and `input` of type `insertText`, but
    /// no key, pointer or `paste` event, and the focus moved by script. Its own label, because those events are trusted where
    /// the script route's own are not; the script route's driver delivers it (`driverRoute`).
    case scriptEditing = "script-editing"

    /// Whether the page sees the input events as trusted.
    public var isTrusted: Bool { self != .script }

    /// The input route whose driver delivers this label: the script route for `scriptEditing`, else the route itself.
    public var driverRoute: ActionRoute { self == .scriptEditing ? .script : self }

    /// One line for outcomes and logs; the script route's says the page sees untrusted input.
    public var summary: String {
        switch self {
        case .spi: "trusted input through WebKit's interaction SPI"
        case .nsevent: "trusted input through NSEvent"
        case .script: "untrusted script events (the page sees isTrusted false)"
        case .scriptEditing: "WebKit's editing command run from Offstage's script (trusted beforeinput and input, no key or pointer events)"
        }
    }
}

/// A JSON-like value crossing the script boundary.
public indirect enum ScriptValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([ScriptValue])
    case object([String: ScriptValue])
}

/// A session's portable state.
public struct SessionState: Sendable, Equatable, Codable {
    public var cookies: [CookieRecord]
    /// The open tabs' URLs, oldest first.
    public var tabURLs: [URL]

    public init(cookies: [CookieRecord], tabURLs: [URL]) {
        self.cookies = cookies
        self.tabURLs = tabURLs
    }
}

/// One cookie, engine-neutral.
public struct CookieRecord: Sendable, Equatable, Codable {
    public var name: String
    public var value: String
    public var domain: String
    public var path: String
    public var expires: Date?
    public var isSecure: Bool
    public var isHTTPOnly: Bool
    public var sameSite: String?

    public init(name: String, value: String, domain: String, path: String, expires: Date?,
                isSecure: Bool, isHTTPOnly: Bool, sameSite: String?) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.isSecure = isSecure
        self.isHTTPOnly = isHTTPOnly
        self.sameSite = sameSite
    }
}

/// How much `unload` frees (the idle-unload tiers: the pages released, then the helper processes ended too).
public enum UnloadDepth: Sendable, Equatable {
    /// Release every tab's page and its in-page state. The session's storage stays.
    case releasePages
    /// As `releasePages`, then also end the engine's helper processes where it can.
    case terminateProcesses
}

/// A page event, delivered through `events(for:)`.
public enum EngineEvent: Sendable, Equatable {
    case navigationCommitted(TabID, url: URL?)
    case navigationFinished(TabID, url: URL?)
    case navigationFailed(TabID, url: URL?, message: String)
    case titleChanged(TabID, title: String?)
    case redirected(TabID, from: URL, to: URL)
    /// The page's URL changed without a navigation finishing (a script changed the history).
    case urlChanged(TabID, url: URL?)
    case tabClosed(TabID)
    /// The page opened a tab itself (`window.open`, `target=_blank`, an OAuth popup). The engine
    /// created it hidden; `openedBy` is the tab whose page asked. Tabs made by `openTab` send no event.
    case tabOpened(TabID, openedBy: TabID?)
    /// The page opened a JavaScript dialog. An alert is followed at once by `dialogClosed`; a
    /// confirm or prompt is either answered in advance or held until it is answered or dismissed.
    case dialogOpened(TabID, PageDialog)
    /// A dialog ended, and how. An answer to a prompt carries the text the agent sent, which a page
    /// can ask for anything (a password included): listeners must not record it. History keeps
    /// visits only (ofs-vhe.27).
    case dialogClosed(TabID, PageDialog, DialogResolution)
    /// The page asked for the camera, the microphone or the location and was refused.
    case permissionRefused(TabID, PermissionRefusal)
}

/// Why an engine call failed.
public enum EngineError: Error, Sendable, Equatable, CustomStringConvertible {
    case unknownSession(SessionID)
    case unknownTab(TabID)
    /// The call did not finish within its timeout.
    case timedOut(operation: String)
    /// A capability this call needs is missing; `detail` says which and why, and `gap` says what kind of gap it is, for
    /// code that must tell them apart (ofs-vhe.10): something this Mac lacks, the menu gate's refusal, an input route's own
    /// limit, or no input route at all.
    case capabilityUnavailable(String, gap: CapabilityGap = .system)
    case navigationFailed(String)
    /// The server answered the main document with a 4xx or 5xx status. `message` is the line
    /// `navigationFailed` would carry (status, reason and address).
    case httpStatus(Int, url: URL?, message: String)
    /// The address is a file download, which v1 does not save (downloads are v1.x). The
    /// navigation was refused and the tab stays on the page it had.
    case downloadBlocked(url: URL?, filename: String?, mimeType: String?)
    case scriptFailed(String)
    case actionFailed(String)
    /// The request cannot work as given (for example, going back with no history).
    case invalidRequest(String)
    /// The ref (`ref`) no longer names an element: it came from a document the frame no longer holds,
    /// or from a read that has since lost the element. A new read gives current refs.
    case staleRef(String, reason: StaleRefReason)
    /// A held confirm or prompt pauses the page this call needs, so the call returned at once
    /// instead of waiting (ofs-vhe.17). The dialog is on the call's tab, or on a tab whose page
    /// shares its process (a popup and its opener). The description names the dialog's kind, id and
    /// tab only: its message and origin are page text, which a tool puts in the untrusted block.
    case blockedByDialog(PageDialog)
    /// Input at the ref (`ref`) was refused before anything reached the page (ofs-vhe.8): its element
    /// cannot take a pointer event at a point now (`reason`). Nothing was clicked, hovered or typed. Through
    /// `BrowserEngine.perform` only the refusals waiting cannot clear come this way, at once (`clipped`, `unreachable`,
    /// `identityMismatch`, `frameUnmapped`); the rest are retried until the actionability cap and end as `notActionable`.
    case targetRefused(String, reason: TargetRefusal)
    /// The element at the ref did not become actionable before the actionability cap ran out (ofs-vhe.13): the check that
    /// failed last (visible, enabled, editable, stable, receives events), what it found, how long the action waited. The
    /// description gives the ref, the check, the wait and a cover's role and tag only: a cover's name is page text, which a
    /// tool puts in the untrusted block. Nothing was sent, unless the last finding is `intercepted`.
    case notActionable(NotActionable)
    /// A secret filled on the lock's tab has not been submitted, so the call was refused (or its result dropped, when
    /// the lock engaged while it ran): nothing from the page came back. The description contains `fill-locked`.
    case fillLocked(FillLock)
    /// The agent's script threw, or did not parse (`evaluate`, ofs-5uz.7). The description gives the error's name and
    /// place only: its message is page text, which a tool puts in the untrusted block.
    case scriptException(ScriptException)
    /// A role or text target matched more than one element in the read taken for the action (ofs-vhe.12), so nothing was
    /// sent. The candidates carry refs from that read, now the tab's held read: the agent targets one by ref. The
    /// description gives the count, the agent's query and the refs only: candidate names are page text, which a tool puts
    /// in the untrusted block.
    case ambiguousTarget(AmbiguousTarget)
    /// A role or text target matched no element the action could go to in the read taken for it (ofs-vhe.12): nothing
    /// matched, or every match lacks a ref and an ancestor with one. Nothing was sent. The description quotes only the
    /// agent's query, and says when the read was incomplete (`IncompleteRead`), since a match could be in what it left out.
    case targetNotFound(TargetNotFound)
    /// A select action's text chose no option (ofs-6kw, ofs-pel): no option matched, the one that matched is disabled, or
    /// several matched with different values. Nothing was selected. The description quotes only the agent's text: the
    /// options it carries are page text, which a tool lists only in the untrusted block.
    case optionMismatch(OptionMismatch)
    /// The page loaded another document while a read ran, and again while the engine read it a second time in the document
    /// that replaced it (ofs-5uz.4), so nothing was read. `operation` names the read ("read", "read for the target").
    case pageKeptNavigating(operation: String)
    /// The page loaded another document while the agent's script ran, and again while the engine ran it a second time in
    /// the document that replaced it, which it does only for a script the call says is safe to run twice (`evaluate`'s
    /// `repeatable`, ofs-5uz.4), so no result came back. What the script did in either document stays done.
    case scriptKeptNavigating
    /// The session's pages are in a window the person opened to use them (ofs-ml8.3), so a call that would act on a page
    /// (input, a navigation, a script, a dialog answer, closing a tab) was refused before anything reached it. Calls that
    /// only read or watch a page still run.
    case humanActive
    /// The session is read-only (ofs-5uz.32), and the call is one read-only refuses before it starts (`ReadOnlyRefusal`).
    /// Only the person turns read-only off.
    case readOnly(ReadOnlyRefusal)
    /// An HTTP request the fetch tool sent got no response (ofs-5uz.9): the connection failed, the page refused it (CORS),
    /// or the address does not resolve. `message` is Offstage's words and the system's reason, never a cookie or a body.
    case requestFailed(String)

    public var description: String {
        switch self {
        case .unknownSession(let session): "no session \(session)"
        case .unknownTab(let tab): "no tab \(tab)"
        case .timedOut(let operation): "\(operation) timed out"
        case .capabilityUnavailable(let detail, _): "capability unavailable: \(detail)"
        case .navigationFailed(let message): "navigation failed: \(message)"
        case .httpStatus(_, _, let message): "navigation failed: \(message)"
        case .downloadBlocked(let url, let filename, let mimeType):
            "navigation refused: \(url?.absoluteString ?? "the address") is a file download"
                + (filename.map { " (\($0)" + (mimeType.map { ", \($0)" } ?? "") + ")" } ?? "")
                + " and downloads are not supported yet"
        case .scriptFailed(let message): "script failed: \(message)"
        case .actionFailed(let message): "action failed: \(message)"
        case .invalidRequest(let message): "invalid request: \(message)"
        case .staleRef(let ref, let reason): "stale ref \(ref): \(reason.rawValue)"
        case .blockedByDialog(let dialog):
            "blocked: a \(dialog.kind.rawValue) (dialog \(dialog.id)) is open on tab \(dialog.tab) and pauses the page until it is answered"
        case .targetRefused(let ref, let reason):
            if case .intercepted = reason { "input refused for ref \(ref): \(reason.description)" }
            else { "input refused for ref \(ref): \(reason.description); nothing was sent" }
        case .notActionable(let failure) where failure.judgedFromRead:
            "not actionable: ref \(failure.ref) failed the \(failure.check.rawValue) check as the read describes it (the reader "
                + "cannot reach the element on the page, and waiting would not change the read, so Offstage did not wait): "
                + "\(failure.finding.description); nothing was sent"
        case .notActionable(let failure):
            "not actionable: ref \(failure.ref) failed the \(failure.check.rawValue) check after waiting \(failure.waitedText) "
                + "(\(failure.attempts) \(failure.attempts == 1 ? "try" : "tries")): \(failure.finding.description)"
                + (failure.finding.isIntercepted ? "" : "; nothing was sent")
        case .fillLocked(let lock) where lock.reason == .filledField:
            "fill-locked: a field on tab \(lock.tab) still holds a secret Offstage filled, so that page, and pages that can reach it, "
                + "are not scripted until the field is cleared or the page loads another document"
        case .fillLocked(let lock) where lock.reason == .rejectedCode:
            "fill-locked: a field on tab \(lock.tab) still holds part of a one-time code that the page did not take and Offstage "
                + "could not clear, so that page, and pages that can reach it, are read with the field and the code left out but are "
                + "not scripted, captured or fetched from until the field is cleared or the page loads another document"
        case .fillLocked(let lock):
            "fill-locked: a secret filled on tab \(lock.tab) has not been submitted yet, so that page, and pages that can reach it, "
                + "are not read or scripted until the form's submit loads another page or the field is cleared"
        case .scriptException(let exception):
            exception.didRun ? "the script threw \(exception.label)\(exception.place)"
                : "the script did not run: \(exception.label)\(exception.place)"
        case .ambiguousTarget(let ambiguity):
            "ambiguous target: \(ambiguity.total) elements match \(ambiguity.locator) in a new read of the page, so nothing was sent; "
                + (ambiguity.total > ambiguity.candidates.count ? "the first \(ambiguity.candidates.count) by ref: " : "their refs: ")
                + ambiguity.candidates.map(\.ref).joined(separator: ", ") + (ambiguity.incompleteRead.map { "; " + $0.clause } ?? "")
        case .targetNotFound(let miss):
            switch miss.reason {
            case .noMatch: "no element matches \(miss.locator) in a new read of the page, so nothing was sent"
                + (miss.incompleteRead.map { "; " + $0.clause } ?? "")
            case .noRef(let matches):
                "\(matches == 1 ? "1 line matches" : "\(matches) lines match") \(miss.locator) in a new read of the page, but none is an "
                    + "element with a ref or inside one, so there is nothing to act on and nothing was sent"
                    + (miss.incompleteRead.map { "; " + $0.clause } ?? "")
            }
        case .optionMismatch(let miss): miss.description
        case .pageKeptNavigating(let operation):
            "the page kept navigating: it loaded another document during the \(operation), and again during a second \(operation) "
                + "in the new one, so nothing was read"
        case .scriptKeptNavigating:
            "the page kept navigating: it loaded another document while the script ran, and again while it ran a second time in "
                + "the new one, so no result came back; what the script did in each document stays done"
        case .humanActive: "human active: the person is using this session in a window they opened from Offstage's menu bar icon"
        case .readOnly(let refusal): "read-only: this session is read-only, and read-only refuses \(refusal.rawValue); nothing was done"
        case .requestFailed(let message): "request failed: \(message)"
        }
    }

    /// The refusal an input error carries: `targetRefused`'s reason, or `notActionable`'s last finding; nil for any other
    /// error. Its cover's name is page text.
    public var refusal: TargetRefusal? {
        switch self {
        case .targetRefused(_, let reason): reason
        case .notActionable(let failure): failure.finding
        default: nil
        }
    }
}

/// What kind of gap a `capabilityUnavailable` error is (ofs-vhe.10). The input router never reads it: it moves an action
/// to another route only on what a driver reports as a `RouteFailure`. It is here so that code above the engine (the
/// action tools' hints, tests) can tell the menu gate's refusal and an input route's own limits apart without reading the
/// text.
public enum CapabilityGap: Sendable, Equatable {
    /// Something this Mac or this build lacks: a private feature missing or failing its launch probe, a switch off, a gate
    /// not in place.
    case system
    /// `popups.menu-gate` is missing, so a hidden session never clicks or keys into a menu-style `<select>`, on any route
    /// (ofs-b29). An answer, never a reason to try another route: choose the option with select.
    case menuGate
    /// The input route that ran does not do this action or target: the script route presses no keys, takes no WebKit
    /// node id and clicks no `<select>` or picker input; the SPI route fills and selects only by WebKit node id; the NSEvent
    /// route hovers, selects and pastes not at all and clicks no `<select>`.
    case notOnRoute(ActionRoute)
    /// No input route can do this action here, so nothing was sent; the detail gives each route's reason.
    case noInputRoute
    /// The NSEvent route is refused because a session window is revealed to the person (`InjectionScope.Refusal`,
    /// ofs-i77): it works again once they close the window. Given when the route refuses so itself, and for an action with no
    /// route left when the NSEvent route was ruled out for this reason. Nothing this Mac lacks, so the hint says when it
    /// ends instead.
    case sessionRevealed
}

/// Why input at a ref was refused (`EngineError.targetRefused`, ofs-vhe.8), or what an actionability check found
/// (`NotActionable.finding`, ofs-vhe.13). Each case up to `intercepted` is one check of the point route, in the order it
/// runs; `disabled`, `notEditable`, `hidden` and `unstable` come from the actionability checks before any route runs
/// (`disabled` and `notEditable` also from the script route's dispatcher, at the moment it dispatches). The actionability
/// loop retries those with an `actionabilityCheck` until its cap and fails at once on the others (`clipped`,
/// `unreachable`, `identityMismatch`, `frameUnmapped`), which waiting cannot clear.
public enum TargetRefusal: Sendable, Equatable, CustomStringConvertible {
    /// The reader script cannot reach the element (a uid line the read's join missed, such as a file input's
    /// own button), so no point of it can be checked.
    case unreachable
    /// WebKit's identity check found that the element the reader script holds for the ref is not the node the
    /// read named (`read.target-node`): something changed the page between the read and now.
    case identityMismatch
    /// The element has no box with area: not rendered, collapsed, or empty with no rendered child.
    case noBox
    /// No point of the element could be brought into the viewport, even after scrolling it into view.
    case outOfView
    /// The element is in a frame whose place in the page WebKit cannot tell, so its point cannot be mapped.
    case frameUnmapped
    /// The hit test at the element's point lands on another element (in the element's frame, or in a frame
    /// above it, on what covers the frame).
    case covered(by: CoveringElement)
    /// The element takes the pointer at none of the points found for it: the hit test there lands on an element that
    /// contains it, so the element is clipped or truncated at its place (an ellipsis over the end of a line, an
    /// ancestor's overflow) or has `pointer-events: none`. A user could not click it there either.
    case clipped(by: CoveringElement)
    /// The point passed the hit test, but the input's first pointer event then landed on another element: the
    /// page moved or covered the element in between. Offstage's guard canceled that event and the rest of the
    /// sequence before any handler on a node ran (page listeners on `window` added before the guard saw them).
    case intercepted(by: CoveringElement)
    /// The element is disabled: `:disabled`, or `aria-disabled="true"` on it or an ancestor, as the reader's element state
    /// counts it. The script route (ofs-vhe.9) checks it before a click, fill or select; nothing was sent.
    case disabled
    /// The element takes no typing now: a read-only field (`readonly`, or `aria-readonly="true"`). Checked before a fill.
    case notEditable
    /// The element's computed visibility is hidden or collapse: it has boxes, but they are not painted and take no pointer
    /// (ofs-vhe.13).
    case hidden
    /// The element moved while the stable check sampled it (`movedBy`: the largest change of a box coordinate between two
    /// samples, CSS pixels), or, with `movedBy` nil, the page did not answer the stable check in the time left (ofs-vhe.13).
    case unstable(movedBy: Double?)

    /// A short, stable name for the check, for logs and the ref oracle.
    public var check: String {
        switch self {
        case .unreachable: "unreachable"
        case .identityMismatch: "identity-mismatch"
        case .noBox: "no-box"
        case .outOfView: "out-of-view"
        case .frameUnmapped: "frame-unmapped"
        case .covered: "covered"
        case .clipped: "clipped"
        case .intercepted: "intercepted"
        case .disabled: "disabled"
        case .notEditable: "not-editable"
        case .hidden: "hidden"
        case .unstable: "unstable"
        }
    }

    /// The actionability check this finding fails (ofs-vhe.13); nil for a refusal waiting cannot clear, which fails an
    /// action at once.
    public var actionabilityCheck: ActionabilityCheck? {
        switch self {
        case .noBox, .outOfView, .hidden: .visible
        case .disabled: .enabled
        case .notEditable: .editable
        case .unstable: .stable
        case .covered, .intercepted: .receivesEvents
        case .unreachable, .identityMismatch, .frameUnmapped, .clipped: nil
        }
    }

    var isIntercepted: Bool {
        if case .intercepted = self { return true }
        return false
    }

    /// What covered the element, took its input, or contains it where it is clipped; nil for the other cases. Its name is
    /// page text.
    public var cover: CoveringElement? {
        switch self {
        case .covered(let cover), .intercepted(let cover), .clipped(let cover): cover
        default: nil
        }
    }

    public var description: String {
        switch self {
        case .unreachable: "the reader cannot reach this element to check a point of it; read the page again"
        case .identityMismatch: "the element is no longer the one the read named (WebKit's identity check)"
        case .noBox: "the element has no visible box"
        case .outOfView: "the element cannot be scrolled into view"
        case .frameUnmapped: "the element's frame cannot be placed in the page"
        case .covered(let cover): "covered by \(cover.label)"
        case .clipped(let container): "the element takes the pointer nowhere it was found: a click there lands on \(container.standardKind), which contains it (the element is clipped or truncated there, or takes no pointer input)"
        case .intercepted(let cover): "the element moved or was covered as the input was sent: it landed on \(cover.label) and was stopped"
        case .disabled: "the element is disabled"
        case .notEditable: "the field is read-only"
        case .hidden: "the element is hidden (its computed visibility is hidden)"
        case .unstable(let movedBy?): "the element is moving: it moved up to \(Self.pixels(movedBy)) between two samples"
        case .unstable(nil): "the page did not answer the stable check in the time left"
        }
    }
}

extension TargetRefusal {
    /// "12 px", "0.5 px". The value comes from page geometry, so it is clamped to 0 through 1,000,000 first (NaN counts as
    /// 0): converting an infinite or huge value to `Int` would trap.
    public static func pixels(_ value: Double) -> String {
        let value = value.isNaN ? 0 : min(max(value, 0), 1_000_000)
        return value >= 10 || value.rounded() == value ? "\(Int(value.rounded())) px" : String(format: "%.1f px", value)
    }
}

/// What the hit test found on top of an element instead of it: the nearest element at or above the hit that has a
/// role other than generic or a name, else the hit itself. All three fields come from the page, so each is cleaned
/// here: `name` to one line of at most 40 characters with no quotes, control or format characters; `role` to a role
/// token (lowercase letters and hyphens) or `generic`; `tag` to tag-name characters and an id of letters, digits,
/// `-` and `_`. Cleaned, the role, tag and id are still the page's choice (any role token, a custom element's name, any
/// id), so Offstage's own text (error descriptions, a reply's trusted lines) says only `standardKind`: a role from the
/// fixed list of WAI-ARIA roles and an HTML or SVG tag name from a fixed list, never the id (ofs-vhe.13).
public struct CoveringElement: Sendable, Equatable, CustomStringConvertible {
    public let role: String
    public let name: String
    /// The tag, with a short id when the element has one: `div#consent`.
    public let tag: String
    /// True when the cover is in a frame above the element's frame (what covers the frame), false when it is in
    /// the element's own frame.
    public let inParentFrame: Bool
    /// True when the cover contains the element: the element itself does not take pointer events at that point
    /// (`pointer-events: none`, or a box the parent paints over).
    public let containsTarget: Bool

    public init(role: String, name: String, tag: String, inParentFrame: Bool = false, containsTarget: Bool = false) {
        self.role = Self.roleToken(role)
        self.name = Self.shortened(name)
        self.tag = Self.tagLabel(tag)
        self.inParentFrame = inParentFrame
        self.containsTarget = containsTarget
    }

    /// `role "name" (tag)` and where it is: for logs and the ref oracle's report. Its name is page text, so no reply puts
    /// this outside the untrusted block; error descriptions use `label`.
    public var description: String {
        (name.isEmpty ? "\(role) (\(tag))" : "\(role) \"\(name)\" (\(tag))") + place
    }

    /// `standardKind` and where it is, without the name, the id or any role or tag outside the fixed lists (page text):
    /// what error descriptions say (ofs-vhe.13).
    public var label: String { standardKind + place }

    /// `role (tag)` in words from Offstage's fixed lists only: the role when it is a WAI-ARIA role (`standardRoles`), else
    /// `element`; the tag name when it is an HTML or SVG element (`standardTags`), else `custom element` for a name with a
    /// hyphen and `element` for anything else; never the id. `dialog (div)`, `element (custom element)`.
    public var standardKind: String {
        let tagName = String(tag.prefix { $0 != "#" })
        let shownTag = Self.standardTags.contains(tagName) ? tagName : tagName.contains("-") ? "custom element" : "element"
        return "\(Self.standardRoles.contains(role) ? role : "element") (\(shownTag))"
    }

    /// WAI-ARIA 1.2 roles, the ARIA 1.3 drafts' additions, DPUB-ARIA and the graphics roles: every role the reader script's
    /// `roleOf` returns for an element without an author role is among them.
    public static let standardRoles: Set<String> = [
        "alert", "alertdialog", "application", "article", "banner", "blockquote", "button", "caption", "cell", "checkbox", "code",
        "columnheader", "combobox", "comment", "complementary", "contentinfo", "definition", "deletion", "dialog", "directory",
        "document", "emphasis", "feed", "figure", "form", "generic", "grid", "gridcell", "group", "heading", "image", "img",
        "insertion", "link", "list", "listbox", "listitem", "log", "main", "mark", "marquee", "math", "menu", "menubar", "menuitem",
        "menuitemcheckbox", "menuitemradio", "meter", "navigation", "none", "note", "option", "paragraph", "presentation",
        "progressbar", "radio", "radiogroup", "region", "row", "rowgroup", "rowheader", "scrollbar", "search", "searchbox",
        "sectionfooter", "sectionheader", "separator", "slider", "spinbutton", "status", "strong", "subscript", "suggestion",
        "superscript", "switch", "tab", "table", "tablist", "tabpanel", "term", "textbox", "time", "timer", "toolbar", "tooltip",
        "tree", "treegrid", "treeitem",
        "doc-abstract", "doc-acknowledgments", "doc-afterword", "doc-appendix", "doc-backlink", "doc-biblioentry",
        "doc-bibliography", "doc-biblioref", "doc-chapter", "doc-colophon", "doc-conclusion", "doc-cover", "doc-credit",
        "doc-credits", "doc-dedication", "doc-endnote", "doc-endnotes", "doc-epigraph", "doc-epilogue", "doc-errata",
        "doc-example", "doc-footnote", "doc-foreword", "doc-glossary", "doc-glossref", "doc-index", "doc-introduction",
        "doc-noteref", "doc-notice", "doc-pagebreak", "doc-pagefooter", "doc-pageheader", "doc-pagelist", "doc-part",
        "doc-preface", "doc-prologue", "doc-pullquote", "doc-qna", "doc-subtitle", "doc-tip", "doc-toc",
        "graphics-document", "graphics-object", "graphics-symbol",
    ]

    /// HTML elements (the living standard's, and the obsolete ones browsers still parse) and the common SVG and MathML
    /// containers, lowercased as `tagLabel` keeps them.
    public static let standardTags: Set<String> = [
        "a", "abbr", "address", "area", "article", "aside", "audio", "b", "base", "bdi", "bdo", "blockquote", "body", "br", "button",
        "canvas", "caption", "cite", "code", "col", "colgroup", "data", "datalist", "dd", "del", "details", "dfn", "dialog", "div",
        "dl", "dt", "em", "embed", "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "head",
        "header", "hgroup", "hr", "html", "i", "iframe", "img", "input", "ins", "kbd", "label", "legend", "li", "link", "main", "map",
        "mark", "menu", "meta", "meter", "nav", "noscript", "object", "ol", "optgroup", "option", "output", "p", "picture", "pre",
        "progress", "q", "rp", "rt", "ruby", "s", "samp", "script", "search", "section", "select", "slot", "small", "source", "span",
        "strong", "style", "sub", "summary", "sup", "table", "tbody", "td", "template", "textarea", "tfoot", "th", "thead", "time",
        "title", "tr", "track", "u", "ul", "var", "video", "wbr",
        "acronym", "applet", "big", "center", "dir", "font", "frame", "frameset", "marquee", "nobr", "noembed", "noframes", "strike",
        "tt",
        "svg", "g", "path", "rect", "circle", "ellipse", "line", "polyline", "polygon", "text", "tspan", "use", "image",
        "foreignobject", "math",
    ]

    private var place: String {
        (inParentFrame ? " in a frame above it" : "")
            + (containsTarget ? ", which contains it: the element itself does not take the pointer there" : "")
    }

    /// Control, format, separator and unassigned characters turned to spaces, whitespace collapsed, quotes dropped,
    /// cut to 40 characters.
    static func shortened(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where scalar != "\"" {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .unassigned, .privateUse, .surrogate: scalars.append(" ")
            default: scalars.append(scalar)
            }
        }
        let plain = String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return plain.count > 40 ? String(plain.prefix(39)) + "~" : plain
    }

    /// A role token as the reader prints one (ASCII lowercase letters and hyphens, starting with a letter, at most 32),
    /// else `generic`.
    static func roleToken(_ role: String) -> String {
        let scalars = role.unicodeScalars
        guard let first = scalars.first, ("a"..."z").contains(first), scalars.count <= 32,
              scalars.allSatisfy({ ("a"..."z").contains($0) || $0 == "-" }) else { return "generic" }
        return role
    }

    /// The tag name's letters, digits and hyphens (lowercased, at most 32), then `#` and the id's ASCII letters, digits,
    /// `-` and `_` (at most 24), when any remain.
    static func tagLabel(_ label: String) -> String {
        let parts = label.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(String.UnicodeScalarView(parts[0].lowercased().unicodeScalars.filter {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-"
        }).prefix(32))
        let id = parts.count > 1 ? String(String.UnicodeScalarView(parts[1].unicodeScalars.filter {
            $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "-" || $0 == "_")
        }).prefix(24)) : ""
        let tag = name.isEmpty ? "element" : name
        return id.isEmpty ? tag : "\(tag)#\(id)"
    }
}

/// Why a ref is stale (`EngineError.staleRef`). A ref is a WebKit node id or a reader script ref, valid
/// for the document it was read from; Offstage counts each frame's documents, so a ref from a document
/// the frame no longer holds fails this way every time, also after back into the page cache, where
/// WebKit would revive the old node ids (ofs-vhe.3).
public enum StaleRefReason: String, Sendable, Equatable, CaseIterable {
    /// The frame that held the ref holds another document now (it navigated, reloaded or came back
    /// from the back-forward cache), or the frame is gone.
    case documentChanged = "the page or frame has loaded another document since it was read"
    /// The ref's document is still loaded, but the latest read no longer has the element: it was
    /// removed or replaced.
    case notInLatestRead = "the latest read no longer has this element"
    /// The latest read has the ref, but the element has left the page since.
    case elementGone = "the element has left the page since the read"
    /// No read of this tab produced the ref.
    case unknown = "no read of this tab produced it"
}

/// The fixed, text-free reasons a secret-carrying action can fail with. The messages never
/// include WebKit's own text, which can quote the typed value.
public enum SecretActionFailure: String, Sendable, CaseIterable {
    case timedOut = "timed out"
    case unavailable = "input unavailable"
    case targetNotFound = "target not found"
    case rejected = "page rejected the input"
    case invalidRequest = "invalid request"
    case dialogOpen = "a dialog is open on the page"
    case notActionable = "target not actionable"
    case fillLocked = "fill-locked"
    case ambiguousTarget = "target matches more than one element"
    /// The field's value, read back after the fill (and after a retry per key in automatic mode), is not the secret (ofs-vhe.11).
    case notAccepted = "value not accepted"
    /// A provider-resolved fill (ofs-57v.5): the credential provider refused the item for the security origin of the frame
    /// that holds the target, or that frame has an opaque origin (a sandboxed frame, a data: document), which no item is for.
    /// Nothing was read from the provider and nothing was typed.
    case originMismatch = "item not for this frame's origin"
    /// A provider-resolved fill (ofs-57v.5): the target's frame loaded another document, or the tab's page moved to another
    /// web view, between the origin check and the moment the value would cross into the page. Nothing was typed after it.
    case frameChanged = "the frame changed before the fill"
    /// A provider-resolved fill (ofs-57v.5): the credential provider could not give the value (not set up, locked, waiting
    /// for the person's approval, refused, out of requests, or failing). Nothing was typed.
    case credentialUnavailable = "credential unavailable"
    /// A provider-resolved fill (ofs-57v.5): the provider has no such item, or the item has no such field. Nothing was typed.
    case itemNotFound = "item not found"

    /// What a secret-carrying action's error says.
    public var message: String { "fill failed: \(rawValue)" }

    /// The message for any engine error: only its kind is kept, never its text.
    public static func message(for error: EngineError) -> String {
        category(of: error).message
    }

    /// The error a secret-carrying action fails with for `error`: one already reduced to a category stays as it is, and so
    /// do text entry's per-key refusal (`TextEntryRules.perKeyRefusal`: Offstage's words only, no text, ofs-vhe.11) and the
    /// refusal for a session the person is using (`humanActive`, which carries no text and was refused before anything was
    /// typed); anything else becomes `actionFailed` with its category's message.
    public static func reduced(_ error: EngineError) -> EngineError {
        if case .humanActive = error { return error }
        if case .readOnly = error { return error }
        if case .actionFailed(let message) = error, allCases.contains(where: { $0.message == message }) { return error }
        if case .invalidRequest(let message) = error, message.hasPrefix(TextEntryRules.perKeyUnsupported) { return error }
        return .actionFailed(message(for: error))
    }

    public static func category(of error: EngineError) -> SecretActionFailure {
        switch error {
        case .timedOut, .pageKeptNavigating, .scriptKeptNavigating: .timedOut
        case .capabilityUnavailable: .unavailable
        case .invalidRequest, .humanActive, .readOnly: .invalidRequest
        case .unknownTab, .unknownSession, .staleRef, .targetNotFound: .targetNotFound
        case .ambiguousTarget: .ambiguousTarget
        case .actionFailed, .scriptFailed, .scriptException, .navigationFailed, .httpStatus, .downloadBlocked, .optionMismatch,
             .requestFailed: .rejected
        case .blockedByDialog: .dialogOpen
        case .targetRefused, .notActionable: .notActionable
        case .fillLocked: .fillLocked
        }
    }
}
