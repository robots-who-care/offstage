import Foundation
import OffstageEngine
import WebKit

/// What the local network fence knew of a navigation it refused (ofs-e3o): the address, of which only the person's question
/// reads its host and an Allow opens its host's root (never its path or query); the tab's page then; and the page of the
/// frame that started it (a new tab's opener, for a tab with no page yet).
struct LocalNavigationAttempt {
    var destination: URL?
    var page: URL?
    var sourcePage: URL?
}

/// The session's questions to the person about its pages' refused navigations to local addresses (ofs-e3o), kept by the
/// session (`WebKitSession.localQuestions`).
///
/// - **One question per tab and host.** A refusal asks (`LocalNavigationAsking.ask`, the app's person approvals) unless a
///   question for that tab and host already waits, which it then joins. A page asks at most
///   `WebKitSession.maximumLocalQuestionsPerPage` questions, however they end, until its tab loads another page
///   (`LocalNavigationQuestionBook.asked`), so a page that probes many addresses raises a few questions in all, and its
///   other refusals stay plain ones.
/// - **Nothing waits on it.** The refusal stands at once, the agent's call goes on, and its reply says the navigation waits
///   on the person (`LocalNavigationRefusal.waitsOnPerson`); the reply after the answer says what became of it
///   (`PageNotice.localNavigationAnswered`).
/// - **An allow** opens the root of the first address asked for in the tab (`LocalNetworkPolicy.hostRoot`: its scheme, host
///   and port at the path `/`, since the question shows the host alone), as Offstage's own navigation (the navigate tool's
///   path, so the fence lets it and its redirects through, and macOS may ask for Local Network access), only while the tab
///   is still on the page that asked. Like the navigate tool, it waits for a hosting switch moving the tab, and it never
///   loads while a secret fill is still typing into that page or a dialog holds it. Allow for This Session is remembered by
///   the asker; the fence asks it before it refuses (`allowsLocalHost`).
/// - **Deny, or no answer in time,** keeps the refusal; a retry from the same page does not ask again until the tab loads
///   another page (`quiet`).
/// - **Withdrawn** when the tab loads another page, closes or is released: the asking task is canceled, which takes the card
///   and the notification down. An allowed address that a secret fill or a dialog keeps from opening for
///   `localQuestionOpenWait` is withdrawn too. A host the person allowed for the session stays allowed either way, and the
///   reply says so (`LocalNavigationAnswer.Outcome.withdrawn`'s `forSession`).
struct LocalNavigationQuestionBook {
    struct Key: Hashable, Sendable {
        var tab: TabID
        var host: String
    }

    struct Pending {
        var id: Int
        /// The root of the first address asked for (`LocalNetworkPolicy.hostRoot`): what an allow opens.
        var destination: URL
        /// The tab's page when the question was asked; nil for a tab with no page yet.
        var page: URL?
        var inSessionWindow: Bool
        /// The person answered Allow for This Session: the host is allowed for the session, even if the address is then
        /// withdrawn before it opens.
        var allowedForSession = false
        var task: Task<Void, Never>?
    }

    /// How many questions a tab's page has asked.
    struct Asked {
        var page: URL?
        var count: Int
    }

    var nextID = 0
    var pending: [Key: Pending] = [:]
    /// Hosts the person denied, or left unanswered, by the page that asked: a retry from that page stays a plain refusal.
    var quiet: [Key: URL?] = [:]
    /// The questions each tab's page has asked since the tab committed another page, however they ended (answered, left
    /// unanswered or withdrawn): a denial frees no room for another host.
    var asked: [TabID: Asked] = [:]

    /// How many questions `page` has asked in `tab`.
    func askedCount(in tab: TabID, on page: URL?) -> Int {
        guard let record = asked[tab], WebKitSession.samePage(record.page, page) else { return 0 }
        return record.count
    }
}

extension WebKitSession {
    /// The most questions one page may ask in its tab, until the tab loads another page.
    static let maximumLocalQuestionsPerPage = 3
    /// How long an allowed address waits for a secret fill still typing into the page that asked, or a dialog holding it,
    /// before the question is withdrawn instead (`localQuestionOpenWait`).
    static let defaultLocalQuestionOpenWait: Duration = .seconds(30)

    /// Whether the person allowed `host` for the rest of the session (Allow for This Session): the fence lets it through.
    func allowsLocalHost(_ host: String) -> Bool {
        localNavigationAsker?.allowsForSession(host) ?? false
    }

    /// Asks the person about a refused navigation in `tab`, or joins the question already waiting for that tab and host.
    /// Returns whether a question now waits on the person for it: false without an asker, while the asker cannot ask (a
    /// pause), for a host the person denied or left unanswered on this page, once the page has asked its limit, or for a
    /// host the person allowed for the session already (only a frame is refused then, and the rule list would block its
    /// load anyway).
    func askAboutLocalNavigation(_ attempt: LocalNavigationAttempt, in tab: WebKitTab, inSessionWindow: Bool) -> Bool {
        guard let asker = localNavigationAsker, let host = LocalNetworkPolicy.host(of: attempt.destination),
              let destination = LocalNetworkPolicy.hostRoot(of: attempt.destination) else { return false }
        let key = LocalNavigationQuestionBook.Key(tab: tab.id, host: host)
        if localQuestions.pending[key] != nil { return true }
        if allowsLocalHost(host) { return false }
        if let quiet = localQuestions.quiet[key], Self.samePage(quiet, attempt.page) { return false }
        let asked = localQuestions.askedCount(in: tab.id, on: attempt.page)
        guard asked < Self.maximumLocalQuestionsPerPage, asker.canAsk() else { return false }
        localQuestions.asked[tab.id] = LocalNavigationQuestionBook.Asked(page: attempt.page, count: asked + 1)
        localQuestions.nextID += 1
        let id = localQuestions.nextID
        let pageHost = (attempt.page ?? attempt.sourcePage)?.host(percentEncoded: false)
        let question = LocalNavigationQuestion(tab: tab.id, pageHost: pageHost.flatMap { $0.isEmpty ? nil : $0 }, host: host,
                                               inSessionWindow: inSessionWindow)
        localQuestions.pending[key] = LocalNavigationQuestionBook.Pending(id: id, destination: destination, page: attempt.page,
                                                                          inSessionWindow: inSessionWindow)
        localQuestions.pending[key]?.task = Task { [weak self] in
            let decision = await asker.ask(question)
            await self?.localQuestionEnded(key, id: id, with: decision)
        }
        return true
    }

    /// A main frame committed in `tab`: a question its earlier page asked is withdrawn, and so are the quiet a denial left
    /// and the count of the questions that page asked. A commit of the same page (a reload, a view replaced for hosting)
    /// changes nothing.
    func localQuestionsPageCommitted(in tab: WebKitTab) {
        let page = tab.fencePage
        localQuestions.quiet = localQuestions.quiet.filter { $0.key.tab != tab.id || Self.samePage($0.value, page) }
        if let asked = localQuestions.asked[tab.id], !Self.samePage(asked.page, page) { localQuestions.asked[tab.id] = nil }
        withdrawLocalQuestions(because: .leftPage) { key, entry in key.tab == tab.id && !Self.samePage(entry.page, page) }
    }

    /// `tab` closed or was released: its questions are withdrawn.
    func localQuestionsTabClosed(_ tab: TabID) {
        localQuestions.quiet = localQuestions.quiet.filter { $0.key.tab != tab }
        localQuestions.asked[tab] = nil
        withdrawLocalQuestions(because: .tabClosed) { key, _ in key.tab == tab }
    }

    private func withdrawLocalQuestions(because reason: LocalNavigationAnswer.Withdrawal,
                                        where matches: (LocalNavigationQuestionBook.Key, LocalNavigationQuestionBook.Pending) -> Bool) {
        for (key, entry) in localQuestions.pending.sorted(by: { $0.value.id < $1.value.id }) where matches(key, entry) {
            localQuestions.pending[key] = nil
            entry.task?.cancel()
            let outcome = LocalNavigationAnswer.Outcome.withdrawn(reason, forSession: entry.allowedForSession)
            record(.localNavigationAnswered(LocalNavigationAnswer(tab: key.tab, host: key.host, outcome: outcome,
                                                                   inSessionWindow: entry.inSessionWindow)))
        }
    }

    /// The asker answered question `id`, or it ended without an answer. A question withdrawn meanwhile said so already.
    private func localQuestionEnded(_ key: LocalNavigationQuestionBook.Key, id: Int, with decision: LocalNavigationDecision) async {
        guard let entry = localQuestions.pending[key], entry.id == id else { return }
        let outcome: LocalNavigationAnswer.Outcome
        switch decision {
        case .allowOnce, .allowForSession:
            // The entry stays while the address waits to open, so a refusal meanwhile joins it, and a withdrawal meanwhile
            // says the host is allowed for the session all the same when it is.
            let forSession = decision == .allowForSession
            localQuestions.pending[key]?.allowedForSession = forSession
            guard let opened = await openAllowedAddress(entry, key: key, forSession: forSession),
                  localQuestions.pending[key]?.id == id else { return }
            outcome = opened
        case .deny:
            localQuestions.quiet[key] = entry.page
            outcome = .denied
        case .timedOut:
            localQuestions.quiet[key] = entry.page
            outcome = .timedOut
        case .paused:
            outcome = .paused
        case .ended:
            // The Claude session ended: no reply is left to carry it.
            localQuestions.pending[key] = nil
            return
        }
        localQuestions.pending[key] = nil
        record(.localNavigationAnswered(LocalNavigationAnswer(tab: key.tab, host: key.host, outcome: outcome,
                                                               inSessionWindow: entry.inSessionWindow)))
    }

    /// Opens an allowed address in its tab as Offstage's own navigation, with the navigate tool's guards: once no hosting
    /// switch is moving the tab (an idle swap, a reveal, the read-only switch, an idle release, a crash recovery, whose own
    /// loads and saves it would otherwise race), no secret fill is typing into the page that asked (its keys would go to
    /// the local page) and no dialog holds the page (the load would dismiss it unanswered). A fill or a dialog is waited
    /// for up to `localQuestionOpenWait`, then the question is withdrawn. Nil when the question was withdrawn meanwhile (its
    /// withdrawal said so).
    private func openAllowedAddress(_ entry: LocalNavigationQuestionBook.Pending, key: LocalNavigationQuestionBook.Key,
                                    forSession: Bool) async -> LocalNavigationAnswer.Outcome? {
        let clock = ContinuousClock()
        let deadline = clock.now + localQuestionOpenWait
        while true {
            _ = await hostingSwitches.waitUntilSettled(key.tab)
            // From here to the load nothing is awaited: what the checks see is what the load meets.
            guard localQuestions.pending[key]?.id == entry.id else { return nil }
            guard let tab = self.tab(key.tab) else { return .withdrawn(.tabClosed, forSession: forSession) }
            guard Self.samePage(tab.fencePage, entry.page) else { return .withdrawn(.leftPage, forSession: forSession) }
            let filling = tab.secretFills.inFlight > 0
            let held = blockingDialog(for: tab) != nil
            if !filling, !held {
                tab.loadOwnAddress(entry.destination)
                return .opened(forSession: forSession)
            }
            if clock.now >= deadline { return .withdrawn(filling ? .secretFill : .dialog, forSession: forSession) }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Whether two page addresses are the same page: equal but for a fragment, or both none.
    nonisolated static func samePage(_ first: URL?, _ second: URL?) -> Bool {
        func page(_ url: URL?) -> Substring? { url.map { $0.absoluteString.prefix { $0 != "#" } } }
        return page(first) == page(second)
    }
}
