import Foundation
import OffstageEngine

/// The `navigate` tool: opens a URL, goes back or forward, or reloads, and reports where the tab
/// ended up. It replaces browser_navigate, _navigate_back,
/// _navigate_forward and _reload.
///
/// Redirects are followed; the reply carries the final URL. A network failure or an HTTP 4xx/5xx
/// page is an error reply. After the load the page settles like every action's (`SettleAfterAction`,
/// ofs-vhe.15): no request in flight and the DOM quiet for 500 ms, capped at 10 s, so a page that
/// loads its data by XHR after its load event is read with that data right after the reply. A page
/// that had not settled at the cap is still a success, with a line that says why. The call takes up
/// to its load timeout (`timeoutMs`, default 30 s) plus `SettleAfterAction.longestWait`.
///
/// `session_name` names the caller's browser session in the menubar. It is applied before the page loads, so the menu shows it while a slow page
/// is still loading, and its outcome ends the reply whatever the navigation did: a name already in use is
/// refused but the page still loads, and the reply asks the agent to choose another.
///
/// `read_only: true` turns the caller's session read-only (ofs-5uz.32, `ReadOnlySwitching`), after the name and before
/// the page loads, so a URL in the same call loads read-only from its first request; with neither `url` nor `action`
/// the call only turns it on. It is here, not in a tool of its own, because like `session_name` it is a setting of the
/// whole session that belongs with the first navigation. `read_only: false` is refused: only the person turns it off,
/// from the session's row in the menu bar menu. When it cannot be turned on, no page is loaded.
///
/// `saved_logins: false` gives the caller's session a store that keeps nothing (ofs-5mq.3, `SavedLoginsSwitching`): its
/// browser starts signed out and its cookies and site data are gone when the session ends. It is applied after the name
/// and before read-only and the page, and only while the session's browser is not open yet, since a browser never changes
/// its store: once it is open on the profile's saved logins, the call loads no page and says the opt-out applies to a
/// session that asks before its first page. With neither `url` nor `action` the call only opts out. `saved_logins: true`
/// is refused: nothing turns saved logins back on for a session that keeps none.
///
/// `keep_days` keeps the caller's session that many days from now (1 to 30; more is cut to 30) if Claude Code disconnects,
/// when the person asks (`SessionKeeping`). It is applied with the name, before the opt-out, read-only and the page, and a
/// keep that cannot be applied is a note. With neither `url` nor `action` the call only applies the keep and loads no
/// page, so the agent can keep a session mid-task without reloading a page the person may be using; a keep that cannot be
/// applied is then the call's failure.
public struct NavigateTool: ToolRunning {
    /// How long a navigation's load may take when the call gives no `timeoutMs`. The settle after it
    /// comes on top (`SettleAfterAction.longestWait`).
    public static let defaultTimeout: Duration = .seconds(30)
    /// The longest a call may ask for; a bigger `timeoutMs` is capped, not refused.
    public static let maximumTimeout: Duration = .seconds(120)
    /// The longest a call with the default timeout takes: the load, then the settle.
    public static let defaultCallBound: Duration = defaultTimeout + SettleAfterAction.longestWait

    /// The pages `navigate` opens by address. Local files and script URLs are not the web.
    static let allowedSchemes: Set<String> = ["http", "https"]

    private let engine: any BrowserEngine
    private let tabs: any TabResolving & SessionNaming

    public init(engine: any BrowserEngine, tabs: any TabResolving & SessionNaming) {
        self.engine = engine
        self.tabs = tabs
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let arguments = ToolArguments(call.arguments)
        let readOnly = try arguments.bool("read_only")
        if readOnly == false { throw EngineError.invalidRequest(ReadOnlyText.cannotTurnOff) }
        let savedLogins = try arguments.bool("saved_logins")
        if savedLogins == true { throw EngineError.invalidRequest(SavedLoginsText.cannotTurnOn) }
        let requestedKeep = try SessionKeep.request(from: arguments)
        let target = try Self.target(from: arguments, optional: readOnly == true || savedLogins == false || requestedKeep != nil)
        let timeout = try Self.timeout(from: arguments)
        let requestedTab = try arguments.string("tab")
        let requestedName = try arguments.string("session_name")
        let nameSentence = await applySessionName(requestedName, for: call.caller)
        let keep = await applyKeep(requestedKeep, for: call.caller)
        let sessionNote = [nameSentence, keep?.sentence].compactMap { $0 }.joined(separator: " ").nilIfEmpty
        // A call that asks for the keep alone, and did not get it, did nothing it asked for.
        if target == nil, readOnly == nil, savedLogins == nil, requestedName == nil, let keep, !keep.applied {
            return .failure(keep.sentence)
        }
        var savedLoginsNote: String?
        if savedLogins == false {
            do throws(EngineError) {
                let optOut = try await turnOffSavedLogins(for: call.caller)
                // No page loads on a store the call asked not to use.
                if case .browserOpen(let profile) = optOut {
                    return .failure(Self.joined(SavedLoginsText.tooLate(profile: profile), sessionNote))
                }
                savedLoginsNote = SavedLoginsText.sentence(for: optOut)
            } catch {
                return .failure(Self.joined(EngineToolCall.message(for: error), sessionNote))
            }
        }
        var readOnlyDetails: [String] = []
        var readOnlyNote: String?
        if readOnly == true {
            do throws(EngineError) {
                let turnOn = try await turnOnReadOnly(for: call.caller)
                readOnlyNote = ReadOnlyText.turnedOn(turnOn)
                readOnlyDetails = ReadOnlyText.details(for: turnOn)
            } catch {
                // No page loads without the read-only the call asked for.
                return .failure(Self.joined(EngineToolCall.message(for: error), sessionNote))
            }
        }
        let nameNote = [savedLoginsNote, readOnlyNote, sessionNote].compactMap { $0 }.joined(separator: " ").nilIfEmpty
        guard let target else { return ToolReply(outcome: nameNote ?? "", details: readOnlyDetails) }
        var reply = try await navigate(to: target, timeout: timeout, requestedTab: requestedTab, nameNote: nameNote, call: call)
        reply.details.insert(contentsOf: readOnlyDetails, at: 0)
        return reply
    }

    private func turnOffSavedLogins(for caller: CallerIdentity) async throws(EngineError) -> SavedLoginsOptOut {
        guard let switching = tabs as? any SavedLoginsSwitching else {
            throw .capabilityUnavailable("this Offstage cannot open a session without saved logins")
        }
        return try await switching.turnOffSavedLogins(for: caller)
    }

    private func turnOnReadOnly(for caller: CallerIdentity) async throws(EngineError) -> ReadOnlyTurnOn {
        guard let switching = tabs as? any ReadOnlySwitching else {
            throw .capabilityUnavailable("this Offstage has no read-only switch")
        }
        return try await switching.turnOnReadOnly(for: caller)
    }

    private func navigate(to target: NavigationTarget, timeout: Duration, requestedTab: String?, nameNote: String?,
                          call: ToolCall) async throws -> ToolReply {
        let tab: TabTarget
        do {
            tab = try await tabs.resolveTab(for: call.caller, requested: requestedTab)
        } catch let error as EngineError where nameNote != nil {
            // The name was settled before the page failed; the agent must still hear about it.
            return .failure(Self.joined(EngineToolCall.message(for: error), nameNote))
        } catch let refusal as TabRequiredRefusal {
            // Several agent tabs and no tab named (ofs-5uz.28): no page was touched, but a name was settled first.
            guard let nameNote else { throw refusal }
            var reply = refusal.reply
            reply.details.append(nameNote)
            return reply
        }
        let reply: ToolReply
        do {
            let before = try await fingerprintBefore(target, in: tab)
            let outcome = try await engine.navigate(tab.tab, to: target, timeout: timeout)
            // After the load, before anything reads the page: data a page fetches after its load event is in.
            let settle = await SettleAfterAction.wait(in: tab.tab, using: engine)
            // The page as it stands after the settle: a script may have moved it on during the wait (a
            // client-side redirect, a title set after the data arrived). The load's own values stand in
            // when the tab can no longer be read (closed during the wait).
            let settled = try? await PageFingerprint.capture(of: tab, using: engine, includingText: false)
            let page = PageFingerprint(url: settled?.url ?? outcome.url, title: settled?.title ?? outcome.title, text: nil)
            let pageChanged = try await Self.pageChanged(to: page, since: before, in: tab, using: engine)
            reply = ToolReply.action(Self.joined(Self.sentence(for: target, outcome: outcome, settle: settle), nameNote),
                                     url: page.url?.absoluteString, title: page.title, pageChanged: pageChanged)
                .withSettle(settle)
        } catch {
            // A failed load's error names the address it ended at, which a redirect may have chosen: in the page block.
            reply = EngineToolCall.failureReply(for: error, note: nameNote)
        }
        // Dialogs the page opened, alerts it showed and permissions it was refused (ofs-vhe.17).
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Session name

    /// Applies `session_name` when the call gives one and returns what the reply says about it;
    /// nil when the call gives none. A name the registry cannot apply is a note, like a refused
    /// one, not an error: the page still loads.
    private func applySessionName(_ raw: String?, for caller: CallerIdentity) async -> String? {
        guard let raw else { return nil }
        guard let name = SessionName(sanitizing: raw) else { return SessionNameChange.ignoredSentence }
        do {
            return try await tabs.nameSession(name, for: caller).sentence
        } catch {
            return SessionNameChange.notAppliedSentence(for: error)
        }
    }

    /// Applies `keep_days` when the call gives it and returns what the reply says and whether it was applied; nil when the
    /// call gives none. A keep that cannot be applied is a note.
    private func applyKeep(_ request: SessionKeep.Request?, for caller: CallerIdentity) async -> (sentence: String, applied: Bool)? {
        guard let request else { return nil }
        guard let keeping = tabs as? any SessionKeeping else {
            let error = EngineError.capabilityUnavailable("this Offstage cannot keep a session longer")
            return (SessionKeep.notAppliedSentence(for: error), false)
        }
        do {
            let change = try await keeping.keepSession(forDays: request.days, for: caller)
            return (SessionKeep.sentence(for: change, capped: request.wasCapped), true)
        } catch {
            return (SessionKeep.notAppliedSentence(for: error), false)
        }
    }

    private static func joined(_ sentence: String, _ note: String?) -> String {
        [sentence, note].compactMap { $0 }.joined(separator: " ")
    }

    // MARK: Change detection

    /// The tab before the call. Its text is read only when the call can land on the same address
    /// (a reload, or the current URL again), the one case where the text decides `pageChanged`.
    private func fingerprintBefore(_ target: NavigationTarget, in tab: TabTarget) async throws(EngineError) -> PageFingerprint {
        let summary = try await PageFingerprint.capture(of: tab, using: engine, includingText: false)
        let staysOnAddress = target == .reload || target == summary.url.map(NavigationTarget.url)
        guard staysOnAddress else { return summary }
        return try await PageFingerprint.capture(of: tab, using: engine, includingText: true)
    }

    // MARK: Arguments

    /// The request as an engine target. Exactly one of `url` and `action` must be given, or neither when `optional` (a
    /// call that only turns read-only on, or only opts out of saved logins): nil then.
    static func target(from arguments: ToolArguments, optional: Bool = false) throws(EngineError) -> NavigationTarget? {
        let address = try arguments.string("url")
        let action = try arguments.string("action")
        switch (address, action) {
        case (nil, nil) where optional: return nil
        case (nil, nil): throw .invalidRequest("give a url to open, or an action: back, forward or reload")
        case (.some, .some): throw .invalidRequest("give either a url or an action, not both")
        case (let address?, nil): return .url(try url(from: address))
        case (nil, let action?): return try historyTarget(named: action)
        }
    }

    static func url(from address: String) throws(EngineError) -> URL {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else {
            throw .invalidRequest("\"\(trimmed)\" is not an address; include the scheme, for example https://example.com")
        }
        guard allowedSchemes.contains(scheme) else {
            throw .invalidRequest("only http and https addresses can be opened, not \(scheme):")
        }
        guard url.host?.isEmpty == false else { throw .invalidRequest("\"\(trimmed)\" has no host name") }
        return url
    }

    private static func historyTarget(named action: String) throws(EngineError) -> NavigationTarget {
        switch action {
        case "back": .back
        case "forward": .forward
        case "reload": .reload
        default: throw .invalidRequest("action must be back, forward or reload, not \"\(action)\"")
        }
    }

    private static func timeout(from arguments: ToolArguments) throws(EngineError) -> Duration {
        guard let milliseconds = try arguments.milliseconds("timeoutMs") else { return defaultTimeout }
        return min(.milliseconds(milliseconds), maximumTimeout)
    }

    // MARK: Reply

    /// Whether the page now differs from the one before the call. A new address or title says so;
    /// a load that ended where it began (a reload) is judged by the page's text.
    private static func pageChanged(
        to page: PageFingerprint, since before: PageFingerprint, in tab: TabTarget, using engine: any BrowserEngine
    ) async throws(EngineError) -> Bool {
        if page.url != before.url || page.title != before.title { return true }
        let after = try await PageFingerprint.capture(of: tab, using: engine, includingText: true)
        return after.text != before.text
    }

    /// Offstage's own words about what happened. The final URL and title come from the page and
    /// travel in the response's page block, not here. A load that was still going at its timeout is
    /// said to be so only when the settle did not follow it further: a settled page finished loading,
    /// and a capped one's settle line says whether it still was.
    private static func sentence(for target: NavigationTarget, outcome: NavigationOutcome,
                                 settle: Result<SettleOutcome, EngineError>) -> String {
        var parts = [verb(for: target)]
        if !outcome.redirectedFrom.isEmpty {
            let count = outcome.redirectedFrom.count
            parts.append("Followed \(count) redirect\(count == 1 ? "" : "s").")
        }
        var followed = false
        if case .success(let settled) = settle { followed = settled.reason == nil || settled.reason == .cap }
        if outcome.isStillLoading && !followed { parts.append("The page is usable but was still loading when the wait ended.") }
        return parts.joined(separator: " ")
    }

    private static func verb(for target: NavigationTarget) -> String {
        switch target {
        case .url: "Opened the page."
        case .back: "Went back."
        case .forward: "Went forward."
        case .reload: "Reloaded the page."
        }
    }
}

/// What a tab showed at one moment, enough to tell whether a navigation changed it.
struct PageFingerprint: Equatable {
    var url: URL?
    var title: String?
    /// The visible text, or nil when the page could not be read (a blank tab).
    var text: String?

    /// Reads the tab's summary and, when it has a page, its text.
    static func capture(
        of tab: TabTarget, using engine: any BrowserEngine, includingText: Bool
    ) async throws(EngineError) -> PageFingerprint {
        let summary = try await engine.tabs(in: tab.session).first { $0.tab == tab.tab }
        guard includingText, let url = summary?.url else { return PageFingerprint(url: summary?.url, title: summary?.title, text: nil) }
        let text = try? await engine.read(tab.tab, as: .text, timeout: .seconds(5)).body
        return PageFingerprint(url: url, title: summary?.title, text: text)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
