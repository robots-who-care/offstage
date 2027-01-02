import Credentials
import Foundation

/// The boundary between Offstage and the browser engine that renders its pages.
///
/// Every session and tab operation goes through this protocol: creating sessions and tabs,
/// navigating, reading, acting, evaluating script, exporting and importing state, and
/// unloading. The MCP tools and history depend on this module only, never on WebKit, which
/// keeps the hybrid fallback (another engine behind the same protocol) open.
/// `WebKitEngine` is the only conformer.
///
/// Every call that touches a page takes a timeout: a hidden or suspended page can leave an
/// engine callback pending forever. Errors are always `EngineError`.
public protocol BrowserEngine: AnyObject, Sendable {
    // MARK: Sessions and tabs

    /// Creates a browser session: its own cookie and storage profile, with no tabs yet.
    func createSession(_ options: SessionOptions) async throws(EngineError) -> SessionID

    /// Opens a blank tab in the session.
    func openTab(in session: SessionID) async throws(EngineError) -> TabID

    /// Closes one tab. The session and its other tabs are unaffected.
    func closeTab(_ tab: TabID) async throws(EngineError)

    /// The session's open tabs, oldest first.
    func tabs(in session: SessionID) async throws(EngineError) -> [TabSummary]

    // MARK: Pages

    /// Loads a URL, or goes back, forward or reloads, and waits for the load to finish.
    func navigate(_ tab: TabID, to target: NavigationTarget, timeout: Duration) async throws(EngineError) -> NavigationOutcome

    /// Reads the page's content in the requested form.
    ///
    /// A fill lock on the tab, or on a tab its page can reach, refuses the read with `fillLocked`, in every mode; a lock that
    /// engaged while the read ran drops what it read the same way (ofs-57v.7, `fillLock(blocking:)`).
    func read(_ tab: TabID, as mode: ReadMode, timeout: Duration) async throws(EngineError) -> PageContent

    /// Performs one input action on the page as trusted user input.
    func perform(_ action: PageAction, in tab: TabID, timeout: Duration) async throws(EngineError) -> ActionOutcome

    /// As `perform`, saying whether the action carries a resolved secret. For `carriesSecret` the
    /// outcome is `ActionOutcome.filledSummary` (`unverifiedFillSummary` for a fill whose field could not be read back,
    /// ofs-vhe.11) and a failure is `fill failed: <category>`: the
    /// engine's own summary and error text can quote the typed value, so they never leave the
    /// engine. An engine that cannot promise that must not be given secrets. A `carriesSecret` action engages the tab's fill
    /// lock before anything is sent (ofs-57v.7, `fillLock(blocking:)`).
    func perform(_ action: PageAction, sensitivity: ActionSensitivity, in tab: TabID,
                 timeout: Duration) async throws(EngineError) -> ActionOutcome

    /// Runs an agent's script, the body of an async function with `arguments` bound as its parameters, in `world`,
    /// and returns what it returns (awaited, when a promise). It runs with a user gesture for its synchronous part
    /// (docs/architecture.md, "The evaluate tool").
    ///
    /// - `.isolated` is never the world of the engine's own scripts: the script cannot read or replace them.
    /// - A fill lock on the tab, or on a tab its page can reach, refuses the call with `fillLocked`; a lock that engaged
    ///   while the script ran drops its result the same way (`fillLock(blocking:)`).
    /// - A held dialog refuses it with `blockedByDialog`, like every call that needs the page; a confirm or prompt the
    ///   script opens ends the call at once the same way (the script stays paused there, and its result is lost).
    /// - An exception, or a script that does not parse, is `scriptException`; `timeout` is `timedOut`.
    func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, in tab: TabID,
                  timeout: Duration) async throws(EngineError) -> ScriptValue

    /// `evaluate(_:arguments:world:in:timeout:)`, and for a script the caller says is safe to run twice (`repeatable`),
    /// once more, in the new document, when the page loaded another document while the script ran and the call got no
    /// answer (ofs-5uz.4; docs/architecture.md, "Calls lost to a navigation"). Both runs share `timeout`, and the result
    /// says whether the value is the second run's. A script that returned or threw is never run again, nor one that timed
    /// out, and without `repeatable` the call is `evaluate(_:arguments:world:in:timeout:)` exactly. A second run that loses
    /// its document too is `scriptKeptNavigating`.
    func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, repeatable: Bool, in tab: TabID,
                  timeout: Duration) async throws(EngineError) -> ScriptResult

    /// The fill lock that blocks `tab`: its own, or one held by a tab its page can reach by script (a popup and its
    /// opener). Nil when the tab may be read and scripted. Throws `unknownTab` for a tab that does not exist.
    ///
    /// A lock engages when an action carrying a secret begins on a tab (ofs-57v.7), and again when a history navigation
    /// brings back a document a secret went into (ofs-fph). It is released when that tab's main frame commits another
    /// document (a submit completes so), or once the tab's page holds no filled secret any more: each field a secret went
    /// into was cleared or taken out of the document. A submit the page handles by script and that leaves the fields
    /// filled (a failed sign-in) keeps it. An engine that learns the second only by asking the page asks it here and
    /// before each read, script and screenshot.
    func fillLock(blocking tab: TabID) async throws(EngineError) -> FillLock?

    /// After a one-time code that did not take, when a field kept part of it and Offstage could not clear it (ofs-fwl):
    /// lets reads of the page, in every mode, through the tab's fill lock, with every filled field's value left out and every
    /// run of the code's characters scrubbed (`OneTimeCodeScrub`), so the agent can see what the page says about the code.
    /// Everything else the lock refuses stays refused (`FillLock.Reason.rejectedCode`) until the field is cleared or the page
    /// loads another document. Only a lock whose document had nothing but one-time codes typed into it, with no action
    /// carrying a secret running, is eased: a password or any other secret keeps the whole lock. The next action carrying a
    /// secret on the tab takes it back. Returns whether reads now go through. Throws `unknownTab` for a tab that does not
    /// exist.
    func allowReadsAfterRejectedCode(in tab: TabID) async throws(EngineError) -> Bool

    /// What became of the fields secret fills went into in the main frame's current document (ofs-m0j): whether any still
    /// holds a value, or the page emptied them (all still in the page), or took them away (none left in it). For a tool
    /// that must tell a one-time code the page took (it moved on in place) from one it rejected (it emptied the boxes and
    /// stayed) once the fill lock lifted with no new page. It reads no value: the private world answers only whether
    /// each field is in the page and empty. `unknown` when no secret went into this document, the fields are in a frame,
    /// or the page did not answer. Throws `unknownTab` for a tab that does not exist.
    func filledFieldsState(in tab: TabID) async throws(EngineError) -> FilledFieldsState

    /// Captures the tab's viewport, or one element's box cut to the viewport, as a PNG of the page's own pixels
    /// (`ScreenshotTarget`; docs/architecture.md, "The screenshot tool"). No window is shown for it.
    ///
    /// - A fill lock on the tab, or on a tab its page can reach, refuses the call with `fillLocked`; a lock that engaged
    ///   while the capture ran drops the image the same way, so a filled secret is never captured while the lock holds.
    /// - An element target resolves its ref as actions do: a stale or unknown ref is `staleRef`; an element with no area is
    ///   `targetRefused(.noBox)`, one that cannot be brought into the viewport `targetRefused(.outOfView)`.
    /// - A held dialog refuses it with `blockedByDialog`, like every call that needs the page.
    func screenshot(_ target: ScreenshotTarget, in tab: TabID, timeout: Duration) async throws(EngineError) -> Screenshot

    // MARK: Sign-in (ofs-57v.8)

    /// The sign-in form's username and password fields on the tab, found in a new read or checked as given, and the
    /// security origin of the frame that holds them (`SignInForm`); or why no form was chosen. Not refused by a fill lock:
    /// it answers refs and an origin only, never page text, so sign_in can fill a second step while the first step's field
    /// still holds its value. A held dialog refuses it with `blockedByDialog`, like every call that needs the page.
    func signInForm(_ request: SignInFormRequest, in tab: TabID, timeout: Duration) async throws(EngineError) -> SignInFormSearch

    /// Fills one field of a saved login (`SecretFillRequest`), resolved by `provider` for the security origin of the frame
    /// that holds the target, as that frame is when the value crosses (ofs-57v.5). Runs as an action carrying a secret
    /// (`perform(_:sensitivity:in:timeout:)` with `.carriesSecret`): the value goes in as an argument only, the field is
    /// marked and obscured, the tab's fill lock engages, and the outcome is `filledSummary` or a failure
    /// `fill failed: <category>`; the provider's own text never leaves the engine. `timeout` covers the provider's answer
    /// (which may wait on the person's approval) and the fill.
    func fillSecret(_ request: SecretFillRequest, from provider: any CredentialProvider, in tab: TabID,
                    timeout: Duration) async throws(EngineError) -> ActionOutcome

    /// The console entries the tab's current document collected (`ConsoleRead`; docs/architecture.md, "The console tool"):
    /// calls to `console.log`, `info`, `warn`, `error`, `debug` and `assert`, uncaught exceptions and unhandled promise
    /// rejections of the main frame, from a script installed in the page's own world at document start. `range` says
    /// whether it starts after the engine's cursor for the tab (the default: the last read) or at the document's first entry;
    /// either moves the cursor to the last entry returned.
    ///
    /// - A fill lock on the tab, or on a tab its page can reach, refuses the call with `fillLocked`, and so does a lock that
    ///   engaged while it read: a page can log what was filled.
    /// - A held dialog refuses it with `blockedByDialog`, like every call that needs the page.
    func console(_ range: ConsoleRange, in tab: TabID, timeout: Duration) async throws(EngineError) -> ConsoleRead

    /// The tab's page, or its viewport, as a PDF (`PDFArea`; docs/architecture.md, "The pdf tool"), made by WebKit's
    /// `createPDF` on the tab's view as it is hosted: no window is shown. Text in the page stays text in the PDF.
    ///
    /// - A fill lock on the tab, or on a tab its page can reach, refuses the call with `fillLocked`, and so does a lock that
    ///   engaged while it ran: a PDF of a page holding a filled secret would carry the secret as text.
    /// - A held dialog refuses it with `blockedByDialog`, like every call that needs the page.
    func pdf(_ area: PDFArea, in tab: TabID, timeout: Duration) async throws(EngineError) -> PDFCapture

    /// One HTTP request through the session's login (`FetchRequest`; docs/architecture.md, "The fetch tool"). A target with
    /// the tab's page's origin is fetched from that page, in a script world of the engine's own, so the browser attaches the
    /// page's cookies and no value passes through Offstage (`FetchRoute.page`); any other target (or a tab with no page) on a
    /// connection of the engine's own with copies of the session's cookies for the target's address, following redirects on
    /// that host only (`FetchRoute.copiedCookies`). Cookie values and credential header values never leave the engine. A
    /// `replayedAuthorization` (the requests tool's GET re-fetch) goes with the request as its `Authorization` header.
    ///
    /// - The request is checked by `FetchRules.check` first (`invalidRequest`).
    /// - A read-only session refuses a method that writes with `readOnly(.writeFetch)`, before anything is sent.
    /// - A fill lock on the tab, or on a tab its page can reach, refuses the call with `fillLocked`, and so does a lock that
    ///   engaged while it ran: a server can echo what a page saved of a filled secret.
    /// - A held dialog refuses the page route with `blockedByDialog`; the person's window refuses either with `humanActive`.
    /// - No response is `requestFailed`; `timeout` is `timedOut`.
    func fetch(_ request: FetchRequest, in tab: TabID, timeout: Duration) async throws(EngineError) -> FetchResponse

    /// Every request the tab's pages made that the engine still holds (`RequestLog`; docs/architecture.md, "The requests
    /// tool"), from the guarded resource-load observer: address, method, status, type, timing, and the document and frame
    /// that sent each, and the headers it was sent with (no cookie; held in memory until the tab closes or its main frame
    /// goes to another site, `LoggedRequest.headers`). No body. Nothing is added to the page, so it sees no wrapped `fetch`.
    ///
    /// - A fill lock on the tab, or on a tab its page can reach, refuses the call with `fillLocked`: a page can put what was
    ///   filled into a request's address.
    /// - A tab with no request observer (the feature is unavailable) refuses it with `capabilityUnavailable`.
    func requestLog(in tab: TabID, timeout: Duration) async throws(EngineError) -> RequestLog

    /// Sets the tab's request mark after its newest request, so the requests after it are "since the mark", and returns that
    /// request's id (0 when there is none). It reads nothing of the page, so a fill lock does not refuse it.
    func markRequests(in tab: TabID) async throws(EngineError) -> Int

    // MARK: State and lifetime

    /// Captures what is needed to rebuild the session later: cookies and tab URLs.
    func exportState(of session: SessionID) async throws(EngineError) -> SessionState

    /// Restores exported state into a session: sets the cookies and reopens the tabs.
    func importState(_ state: SessionState, into session: SessionID, timeout: Duration) async throws(EngineError)

    /// Frees the session's memory at the given depth and ends its event streams. The session
    /// stays known: tabs can be opened in it again. Export first if the state matters.
    ///
    /// At either depth, an engine that can write a persistent session's cookies at once does so
    /// before returning, so a quit, a crash or a later store release cannot lose them
    /// (ofs-1t4.22). One that cannot leaves the job to `flushPersistentState`.
    func unload(_ session: SessionID, depth: UnloadDepth) async throws(EngineError)

    /// The session is over (ofs-5mq.3): its pages close and their processes end, as at a hard unload, and a session on a
    /// non-persistent store leaves nothing behind: the store's cookies and site data are removed and the engine forgets
    /// the session. A persistent store stays, since it is a profile's and its other sessions, and later ones, use it.
    /// Never throws: an unknown session has nothing left to end.
    func endSession(_ session: SessionID) async

    /// Writes to disk whatever the persistent stores hold only in memory, so the app can quit
    /// without losing it. The app calls it once, before it terminates. Never throws: a store that
    /// does not confirm within `timeout` is listed in the result, and the quit goes on.
    func flushPersistentState(timeout: Duration) async -> PersistentStateFlush

    // MARK: Events

    /// The session's page events (commits, finishes, titles, redirects), for history and the
    /// menubar. Each call returns a new stream; streams end when the session is unloaded.
    func events(for session: SessionID) async throws(EngineError) -> AsyncStream<EngineEvent>

    // MARK: Dialogs and page policies (ofs-vhe.17)

    /// The confirms and prompts held on the tab, oldest first. Alerts are never held.
    func openDialogs(in tab: TabID) async throws(EngineError) -> [PageDialog]

    /// Answers the oldest confirm or prompt held on the tab and returns it. The page resumes at
    /// once. Throws `invalidRequest` when nothing is held there. The dialog tool (ofs-vhe.27) calls it
    /// inside `watchingNextLoad`, then waits for the page to settle like every action (ofs-vhe.15).
    func answerDialog(_ answer: DialogAnswer, in tab: TabID) async throws(EngineError) -> PageDialog

    /// The file choosers the tab's page opened that Offstage holds for the agent, oldest first (ofs-xqd.6). A page has one
    /// open at a time.
    func openFileChoosers(in tab: TabID) async throws(EngineError) -> [HeldFileChooser]

    /// Answers the oldest held file chooser of the tab with `answer`'s files and returns it. The page's input gets the
    /// files at once, with the `input` and `change` events a person's choice would fire. Throws `invalidRequest` when
    /// nothing is held there. The upload tool calls it; the files were checked before (`UploadPaths`). An answer with no files cancels the chooser.
    func answerFileChooser(_ answer: FileChooserAnswer, in tab: TabID) async throws(EngineError) -> HeldFileChooser

    /// Runs `body` with `preAnswer` in force on the tab: every dialog the tab's page (any of its
    /// frames) opens while `body` runs is answered at once instead of held, when the pre-answer
    /// covers its kind. The scope ends when `body` returns or throws. Click's `acceptDialogs`
    /// (ofs-vhe.18) wraps its action and settle in this. Scopes nest; the innermost wins.
    func answeringDialogs<Value: Sendable>(
        _ preAnswer: DialogPreAnswer, in tab: TabID,
        during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> Value

    /// The session's open dialogs and everything its pages did since the last call that the next
    /// tool reply must report (alerts accepted, dialogs answered in advance or dismissed, refused
    /// permissions). Takes the notices: a second call returns only newer ones.
    func takePageNotices(in session: SessionID) async throws(EngineError) -> PageNotices

    // MARK: Settle (ofs-vhe.14)

    /// Waits until the requested signals (`SettleSignal`) are all quiet, or the cap passes, and says what
    /// it found. Never throws for a busy page: a page that never settles returns `.cap`. A held dialog
    /// returns `.heldDialog` at once, and a tab that closes during the wait `.tabClosed`. Throws
    /// `unknownTab` for a tab that does not exist. Signals the engine cannot observe are skipped and named.
    /// The caller gives the composition, window and cap; the action tools send `SettleRequest.decided`
    /// (ofs-1t4.5) through MCPTools' `SettleAfterAction` (ofs-vhe.15).
    func waitForSettle(in tab: TabID, _ request: SettleRequest) async throws(EngineError) -> SettleOutcome

    /// Waits until the page's data requests have finished (`NetworkQuietRequest`, ofs-78w): the main frame not loading, no
    /// fetch or XMLHttpRequest open by WebKit's count or the page's own count, and the quiet window passed since the page's
    /// last request activity, requests older than the long-request limit left out; or the cap. Never throws for a busy page: that is `.cap`. A held dialog
    /// returns `.heldDialog` at once, a closed tab `.tabClosed`. Throws `unknownTab` for a tab that does not exist. The
    /// action tools run it after a settle that settled, the read tool before it reads, the wait tool for `loaded`.
    func waitForNetworkQuiet(in tab: TabID, _ request: NetworkQuietRequest) async throws(EngineError) -> NetworkQuietOutcome

    // MARK: Loads an action starts (ofs-vhe.15)

    /// Runs `body` and reports the tab's first main-frame load that began while it ran, as that load stood
    /// when `body` returned (`MainFrameLoad`). The watch starts before `body`, so a load the page begins at
    /// once is not missed; a load that began before the call is not this one. The dialog tool wraps its
    /// answer and its settle in this, so the reply can say the answer loaded a page, or that the load
    /// failed; the click tool (ofs-vhe.18) wraps its click and settle the same way. Waits for nothing itself: how
    /// long the load is given is `body`'s (the settle after the action). A tab that closes while `body`
    /// runs reports a load that had begun as failed. Throws what `body` throws, and `unknownTab` for a tab
    /// that does not exist.
    func watchingNextLoad<Value: Sendable>(
        in tab: TabID, during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> (value: Value, load: MainFrameLoad)

    // MARK: Waiting for a condition (ofs-vhe.20)

    /// Waits until every part of `condition` holds at once, or `timeout` passes, and says how it ended (`ConditionOutcome`).
    /// An empty condition waits the whole `timeout` (the wait tool's fixed time), keeping the page awake. Never throws for a
    /// condition that stays unmet: that is `.timedOut`. A held dialog ends the wait at once (`.heldDialog`), as does a tab
    /// that closes (`.tabClosed`) and a canceled task (`.canceled`), which releases every observer the wait set. Throws
    /// `unknownTab` for a tab that does not exist. Not an action: it sends no input and does not settle.
    func waitForCondition(_ condition: PageCondition, in tab: TabID, timeout: Duration) async throws(EngineError) -> ConditionOutcome

    /// The element that has the focus in the tab's main frame, for the press tool's reply; nil when the focus is on the
    /// page itself (the body) or nowhere. Reads only, in the engine's own world.
    func focusedElement(in tab: TabID) async throws(EngineError) -> FocusedElement?
}

extension BrowserEngine {
    /// An engine that keeps nothing of a session beyond its pages ends it with a hard unload.
    public func endSession(_ session: SessionID) async {
        try? await unload(session, depth: .terminateProcesses)
    }

    // An engine whose pages raise no dialogs and ask for no permissions has nothing to hold or report.

    public func openDialogs(in tab: TabID) async throws(EngineError) -> [PageDialog] { [] }

    public func answerDialog(_ answer: DialogAnswer, in tab: TabID) async throws(EngineError) -> PageDialog {
        throw .invalidRequest("no confirm or prompt is open on tab \(tab)")
    }

    public func openFileChoosers(in tab: TabID) async throws(EngineError) -> [HeldFileChooser] { [] }

    public func answerFileChooser(_ answer: FileChooserAnswer, in tab: TabID) async throws(EngineError) -> HeldFileChooser {
        throw .invalidRequest("no file chooser is open on tab \(tab)")
    }

    /// An engine that cannot see the loads its pages start runs `body` and reports none.
    public func watchingNextLoad<Value: Sendable>(
        in tab: TabID, during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> (value: Value, load: MainFrameLoad) {
        (try await body(), .none)
    }

    public func answeringDialogs<Value: Sendable>(
        _ preAnswer: DialogPreAnswer, in tab: TabID,
        during body: @Sendable () async throws(EngineError) -> Value
    ) async throws(EngineError) -> Value {
        try await body()
    }

    public func takePageNotices(in session: SessionID) async throws(EngineError) -> PageNotices { PageNotices() }

    /// An engine that cannot watch its pages has no condition wait.
    public func waitForCondition(_ condition: PageCondition, in tab: TabID, timeout: Duration) async throws(EngineError) -> ConditionOutcome {
        throw .capabilityUnavailable("this engine cannot wait for page conditions")
    }

    /// An engine that cannot see the focus reports none.
    public func focusedElement(in tab: TabID) async throws(EngineError) -> FocusedElement? { nil }

    /// An engine that cannot tell that a page replaced a script's document runs the script once.
    public func evaluate(_ script: String, arguments: [String: ScriptValue], world: ScriptWorld, repeatable: Bool, in tab: TabID,
                         timeout: Duration) async throws(EngineError) -> ScriptResult {
        ScriptResult(value: try await evaluate(script, arguments: arguments, world: world, in: tab, timeout: timeout))
    }

    /// An engine that is never given secrets never holds a fill lock.
    public func fillLock(blocking tab: TabID) async throws(EngineError) -> FillLock? { nil }

    /// An engine that holds no fill lock has none to ease.
    public func allowReadsAfterRejectedCode(in tab: TabID) async throws(EngineError) -> Bool { false }

    /// An engine that is never given secrets knows of no filled field.
    public func filledFieldsState(in tab: TabID) async throws(EngineError) -> FilledFieldsState { .unknown }

    /// An engine that renders no pixels has nothing to capture.
    public func screenshot(_ target: ScreenshotTarget, in tab: TabID, timeout: Duration) async throws(EngineError) -> Screenshot {
        throw .capabilityUnavailable("this engine cannot take screenshots")
    }

    /// An engine that renders no pages makes no PDF.
    public func pdf(_ area: PDFArea, in tab: TabID, timeout: Duration) async throws(EngineError) -> PDFCapture {
        throw .capabilityUnavailable("this engine cannot make PDFs")
    }

    /// An engine without a network route of its own fetches nothing.
    public func fetch(_ request: FetchRequest, in tab: TabID, timeout: Duration) async throws(EngineError) -> FetchResponse {
        throw .capabilityUnavailable("this engine cannot fetch")
    }

    /// An engine that does not watch its pages' requests keeps no request log.
    public func requestLog(in tab: TabID, timeout: Duration) async throws(EngineError) -> RequestLog {
        throw .capabilityUnavailable("this engine keeps no request log")
    }

    /// An engine that does not watch its pages' requests has nothing to mark.
    public func markRequests(in tab: TabID) async throws(EngineError) -> Int {
        throw .capabilityUnavailable("this engine keeps no request log")
    }

    /// An engine that does not watch its pages has no console.
    public func console(_ range: ConsoleRange, in tab: TabID, timeout: Duration) async throws(EngineError) -> ConsoleRead {
        throw .capabilityUnavailable("this engine cannot read the console")
    }

    /// `perform`, with `preAnswer` in force while the action runs (`answeringDialogs`).
    public func perform(_ action: PageAction, sensitivity: ActionSensitivity = .ordinary, answering preAnswer: DialogPreAnswer,
                        in tab: TabID, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        try await answeringDialogs(preAnswer, in: tab) { () async throws(EngineError) -> ActionOutcome in
            try await perform(action, sensitivity: sensitivity, in: tab, timeout: timeout)
        }
    }
}

extension BrowserEngine {
    /// The safe default for engines that do not distinguish secrets: run the action and drop
    /// whatever text came back. A failure is reduced to the fixed category-less form.
    public func perform(_ action: PageAction, sensitivity: ActionSensitivity, in tab: TabID,
                        timeout: Duration) async throws(EngineError) -> ActionOutcome {
        guard sensitivity == .carriesSecret else { return try await perform(action, in: tab, timeout: timeout) }
        let outcome: ActionOutcome
        do {
            outcome = try await perform(action, in: tab, timeout: timeout)
        } catch {
            throw .actionFailed(SecretActionFailure.message(for: error))
        }
        return ActionOutcome(summary: ActionOutcome.filledSummary, route: outcome.route)
    }
}
