import Foundation
import OffstageEngine

/// One thing the reply says about the page's policies (ofs-vhe.17): a sentence in Offstage's own
/// voice, and the page text that goes with it. The response contract puts `line` with the outcome
/// and `pageText` inside the untrusted block, so a dialog's message can never pass for Offstage.
public struct ReplyNotice: Sendable, Equatable {
    /// Offstage's own sentence. Never holds page text.
    public var line: String
    /// The page's words (a dialog's message, an origin), labeled to match `line`; nil when none.
    public var pageText: String?

    public init(line: String, pageText: String? = nil) {
        self.line = line
        self.pageText = pageText
    }
}

extension ToolReply {
    /// The reply with what the session's pages did since the last reply: dialogs still open,
    /// alerts accepted, dialogs answered in advance or dismissed, refused permissions, and clipboard writes no action
    /// outcome carried (`ToolReply.clipboard`, ofs-vhe.32). Every tool that
    /// acts on a tab ends this way (docs/architecture.md, "Page policies").
    public func withPageNotices(from engine: any BrowserEngine, for tab: TabTarget) async -> ToolReply {
        guard let notices = try? await engine.takePageNotices(in: tab.session), !notices.isEmpty else { return self }
        var reply = self
        reply.notices += PageNoticeText.notices(for: notices, actingOn: tab.tab)
        reply.clipboard.writes += notices.clipboardWrites
        reply.clipboard.withheld += notices.withheldClipboardWrites
        reply.clipboard.dropped += notices.droppedClipboardWrites
        return reply
    }
}

/// Offstage's words for page notices. The page's own text goes in `ReplyNotice.pageText` only.
public enum PageNoticeText {
    /// The longest message a reply quotes for a dialog still open, which the agent must decide on;
    /// the rest is cut with an ellipsis.
    static let maximumMessageLength = 1_000
    /// The longest message quoted for a dialog already closed, so a page that shows 20 long alerts
    /// cannot fill a reply.
    static let maximumClosedMessageLength = 300

    /// True once the dialog tool (ofs-vhe.27) is in the tool surface. `tools/list` is generated from
    /// `V1Tool`, so the hint names the tool exactly when the agent can call it.
    public static var isDialogToolListed: Bool { V1Tool(rawValue: "dialog") != nil }

    /// What the agent can do about a held dialog: answer it with the dialog tool once that is
    /// listed, or close its tab with `tabs`, which dismisses it.
    public static func answerHint(tab: TabID, actingOn current: TabID?, dialogToolListed: Bool = isDialogToolListed) -> String {
        let closing = (tab == current ? "close the tab" : "close tab \(tab)") + " (\(V1Tool.tabs.rawValue), action close)"
        let limit = "unanswered, it is dismissed after \(minutes(PageDialog.holdLimit))."
        guard dialogToolListed else {
            return "No tool can answer it yet: \(closing) to dismiss it, and the page sees Cancel; \(limit)"
        }
        return "Answer it with the dialog tool, or \(closing) to dismiss it; \(limit)"
    }

    /// The dialog tool's own line for a dialog it answered (ofs-vhe.27): answers the agent gives
    /// are not queued as notices, so the tool's reply is where the outcome is said. The page's
    /// text goes in `pageText`, like every other notice.
    public static func answered(_ dialog: PageDialog, with answer: DialogAnswer, actingOn tab: TabID?) -> ReplyNotice {
        closed(dialog, .answered(answer), actingOn: tab)
    }

    public static func notices(for notices: PageNotices, actingOn tab: TabID?) -> [ReplyNotice] {
        var lines = notices.openDialogs.map { open($0, actingOn: tab) }
        lines += notices.openFileChoosers.map { openChooser($0, actingOn: tab) }
        lines += notices.openDownloads.map { openDownload($0, actingOn: tab) }
        lines += notices.events.map { event($0, actingOn: tab) }
        if notices.droppedEvents > 0 {
            let count = notices.droppedEvents
            lines.append(ReplyNotice(line: "\(count) more page notice\(count == 1 ? " was" : "s were") dropped: the page did more than one reply can list."))
        }
        return lines
    }

    // MARK: Local network fence (ofs-4h1, ofs-e3o)

    /// Said in Offstage's words alone: the address is the page's choice, so only its kind is named. When Offstage asked the
    /// person whether to open it (ofs-e3o), the notice says the navigation waits on their answer and a later reply carries
    /// it. Otherwise only a link or a form, which the agent (or the person, in their window) may have clicked, gets the way
    /// to open it: a script, a frame or a new window is the page acting (perhaps in a click's handler), and Offstage never
    /// suggests following the page to an address only the page gave. The question is in the session window while the
    /// person has it open (`askedInSessionWindow`, whichever tab it shows), and in the menu bar menu otherwise.
    static func localNavigation(_ refusal: LocalNavigationRefusal, actingOn tab: TabID?) -> ReplyNotice {
        let place = refusal.tab == tab ? "on this tab" : "on tab \(refusal.tab)"
        let ways = refusal.kinds.map { kind -> String in
            switch kind {
            case .link: "a link"
            case .script: "a script"
            case .form: "a form"
            case .newWindow: "a new window"
            case .frame: "a frame"
            }
        }.joined(separator: ", ")
        let times = refusal.count == 1 ? "once" : "\(refusal.count) times"
        let tried = "page \(place) tried to open a local-network address \(times) (by \(ways)), and Offstage refused: "
        let followable = refusal.kinds.contains { $0 == .link || $0 == .form }
        let navigate = V1Tool.navigate.rawValue
        guard refusal.whileRevealed else {
            let asked = refusal.askedInSessionWindow ? "the session window" : "Offstage's menu bar menu"
            let next = refusal.waitsOnPerson ? " " + waitingOnPerson(where: asked)
                : followable ? " If you mean to go there, use \(navigate) with that address." : ""
            return ReplyNotice(line: "The " + tried + "a public page may not open local addresses on its own." + next)
        }
        let next = refusal.waitsOnPerson ? " " + waitingOnPerson(where: "the session window")
            : followable ? " If the person meant to go there, use \(navigate) with that address once they hand the page back." : ""
        return ReplyNotice(line: "While the person had this session's window open, the " + tried
            + "a public page may not open local addresses, even at the person's own click." + next)
    }

    /// The line a refusal that asked the person ends with, in place of the way to open it.
    private static func waitingOnPerson(where place: String) -> String {
        "Offstage asked the person in \(place) whether to open it: the navigation waits on their answer, your calls do not, "
            + "and the reply after they answer says what they chose."
    }

    /// What became of the person's question (ofs-e3o). Offstage's sentence names no address; the local host, which the page
    /// chose, goes in the page block.
    static func localNavigationAnswer(_ answer: LocalNavigationAnswer, actingOn tab: TabID?) -> ReplyNotice {
        let place = answer.tab == tab ? "on this tab" : "on tab \(answer.tab)"
        let request = "the local-network address the page \(place) asked to open (its host is in the page block)"
        let line: String
        switch answer.outcome {
        case .opened(let forSession):
            line = "The person allowed \(request), and Offstage opened that host's root address in the tab as its own navigation "
                + "(the path /, not the path and query the page gave); read the page to see where it went (macOS may first ask the "
                + "person for Local Network access)."
                + (forSession ? " They allowed that host for the rest of this session, so the page's own navigations to it now go "
                    + "through without asking." : "")
        case .denied:
            line = "The person denied \(request); the navigation stays refused and the tab stays on its page. Do not open it "
                + "yourself unless the person asks you to."
        case .timedOut:
            line = "Nobody answered Offstage's question about \(request) within \(minutes(PersonApprovals.defaultTimeLimit)), so the "
                + "navigation stays refused and the tab stays on its page."
        case .paused:
            line = "The person paused every session, which ended Offstage's question about \(request); the navigation stays "
                + "refused."
        case .withdrawn(let reason, let forSession):
            let why = switch reason {
            case .leftPage: "the tab left the page that asked before the address could open"
            case .tabClosed: "the tab closed"
            case .secretFill: "a secret fill was still typing into the page that asked"
            case .dialog: "a confirm or prompt was still holding the page that asked"
            }
            line = "Offstage withdrew its question about \(request): \(why), so nothing was opened."
                + (forSession ? " The person had chosen Allow for This Session, so that host is allowed for the rest of this session "
                    + "all the same: the page's own navigations to it now go through without asking." : "")
        }
        return ReplyNotice(line: line, pageText: "local-network host: \(limited(answer.host, to: 100))")
    }

    // MARK: Dialogs

    private static func open(_ dialog: PageDialog, actingOn tab: TabID?) -> ReplyNotice {
        let place = dialog.tab == tab ? "this tab" : "tab \(dialog.tab)"
        let line = "Dialog \(dialog.id): a \(dialog.kind.rawValue)\(frameNote(dialog)) is open on \(place), and its page is paused until it is answered. "
            + answerHint(tab: dialog.tab, actingOn: tab) + messageNote(dialog)
        return ReplyNotice(line: line, pageText: quote(dialog, limit: maximumMessageLength))
    }

    private static func closed(_ dialog: PageDialog, _ resolution: DialogResolution, actingOn tab: TabID?) -> ReplyNotice {
        let place = dialog.tab == tab ? "" : " on tab \(dialog.tab)"
        let line: String
        switch resolution {
        case .acceptedAlert:
            line = "Alert \(dialog.id)\(place): the page showed an alert\(frameNote(dialog)) and Offstage pressed OK."
        case .answeredInAdvance(let answer):
            line = "Dialog \(dialog.id)\(place): the page asked a \(dialog.kind.rawValue)\(frameNote(dialog)) and Offstage answered \(button(answer)) at once, as the action asked."
        case .answered(let answer):
            // Only through `answered(_:with:actingOn:)`: the engine queues no notice for an answer the agent gave.
            line = "Dialog \(dialog.id)\(place): the \(dialog.kind.rawValue) was answered \(button(answer))\(sentText(dialog, answer))."
        case .dismissed(let reason):
            line = "Dialog \(dialog.id)\(place): the \(dialog.kind.rawValue)\(frameNote(dialog)) was dismissed because \(reason.rawValue); the page saw Cancel."
        }
        return ReplyNotice(line: line + messageNote(dialog), pageText: quote(dialog, limit: maximumClosedMessageLength))
    }

    private static func event(_ notice: PageNotice, actingOn tab: TabID?) -> ReplyNotice {
        switch notice {
        case .dialogClosed(let dialog, let resolution):
            return closed(dialog, resolution, actingOn: tab)
        case .permissionRefused(let refusal):
            let place = refusal.tab == tab ? "" : " on tab \(refusal.tab)"
            let frame = refusal.isMainFrame ? "" : " (from a frame inside the page)"
            let line = "The page\(place) asked for the \(refusal.kind.rawValue)\(frame) and Offstage refused: pages never get the camera, the microphone or the location."
            return ReplyNotice(line: line, pageText: refusal.origin.map { "\(refusal.kind.rawValue) request from \($0)" })
        case .leftDespiteWarning(let leftTab, let origin, let message):
            let place = leftTab == tab ? "" : " on tab \(leftTab)"
            let flat = limited(message, to: maximumClosedMessageLength)
            let textNote = flat.trimmingCharacters(in: .whitespaces).isEmpty ? "" : " Its text is in the page block."
            var pageText: String?
            if origin != nil || !textNote.isEmpty {
                pageText = "leave warning" + (origin.map { " from \($0)" } ?? "") + (textNote.isEmpty ? "" : ": \(flat)")
            }
            return ReplyNotice(line: "The page\(place) asked to confirm leaving it (unsaved changes, perhaps); Offstage left without asking.\(textNote)",
                               pageText: pageText)
        case .surfaceRefused(let refusal):
            return surface(refusal, actingOn: tab)
        case .fileChooserDismissed(let chooser, let reason):
            return dismissedChooser(chooser, reason, actingOn: tab)
        case .download(let report):
            return download(report, actingOn: tab)
        case .localNavigationRefused(let refusal):
            return localNavigation(refusal, actingOn: tab)
        case .localNavigationAnswered(let answer):
            return localNavigationAnswer(answer, actingOn: tab)
        case .writeRefused(let refusal):
            return ReadOnlyText.notice(refusal, actingOn: tab)
        case .passkey(let step):
            return passkey(step, actingOn: tab)
        case .pageReloaded(let reloaded, .abandonedScriptCall(let seconds)):
            let place = reloaded == tab ? "on this tab" : "on tab \(reloaded)"
            return ReplyNotice(line: "The page \(place) was loaded again: a script call that had timed out was still running in it "
                + "\(seconds) s after its timeout and " + reloadedTail)
        case .pageReloaded(let reloaded, .scriptCallLeftByNavigation(let seconds)):
            let place = reloaded == tab ? "on this tab" : "on tab \(reloaded)"
            return ReplyNotice(line: "The page \(place) was loaded again: the page's navigation had cut off the first run of your "
                + "repeatable script, and that run's call was still open in the old document \(seconds) s after the navigation "
                + "and " + reloadedTail)
        case .pageReloaded(let reloaded, .idleTierOne(let seconds)):
            let place = reloaded == tab ? "on this tab" : "on tab \(reloaded)"
            return ReplyNotice(line: "The page \(place) was loaded again: the session had no call and nothing from the person for "
                + "\(seconds) s, so to let the page's process suspend in hidden hosting, " + replacedTail)
        case .wentLive(let live):
            return wentLive(live, actingOn: tab)
        }
    }

    // MARK: Going live on demand (ofs-57v.15)

    /// A hidden tab Offstage made live on its own, in place. Offstage's words only: the counts, a listed host by its entry
    /// in Offstage's own list, and a key the agent pressed as Offstage spells it (ofs-cmq), never page text.
    static func wentLive(_ live: LiveOnDemand, actingOn tab: TabID?) -> ReplyNotice {
        let subject = live.tab == tab ? "This tab" : "Tab \(live.tab)"
        let inPlace = "in place (the same page, nothing loaded again; its window stays off every display and is never shown)"
        switch live.cause {
        case .renderingWait(let wait):
            let then = switch live.trigger {
            case .wait: "went on waiting"
            case .action: "tried the action again"
            case .settle, .load: "let it settle again"
            case .press: "pressed the key"
            // Neutral: a sign-in can stop before any fill (a choice of logins, a refused origin, no form, a denied approval).
            case .credential: "went on with the call"
            case .screenshot: "went on with the screenshot"
            }
            return ReplyNotice(line: "\(subject) went live: it was hidden, and its page \(wait.waitedOn), which a hidden tab never "
                + "runs, so Offstage made it live \(inPlace) and \(then). It stays live while its pages are on this host, and goes "
                + "back to hidden when it loads a page on another.")
        case .stallingHost(let host):
            return ReplyNotice(line: "\(subject) went live as it loaded a page on \(host), which Offstage lists as a site whose "
                + "pages stall in a hidden tab: \(inPlace). It stays live while its pages are on a listed host, and goes back "
                + "to hidden when it loads a page on another.")
        case .key(let key):
            // ofs-cmq: the key is the agent's press as Offstage spells it (`KeyPress.keys`), never page text.
            return ReplyNotice(line: "\(subject) went live: it was hidden, and \(key) is a key hidden pages cannot receive "
                + "(WebKit's key press, a hidden tab's only key route, has no Home, End, PageUp or PageDown), so Offstage made it "
                + "live \(inPlace) to press it by NSEvent. It stays live while its pages are on this host, and goes back to "
                + "hidden when it loads a page on another.")
        }
    }

    // MARK: Passkey requests (ofs-5uz.34)

    /// A page's passkey request, waiting or ended. Offstage's sentence names no site: the relying party ID is derived from
    /// the page's origin, so it goes in the page block with the action. Nothing else of the request is named, and no
    /// credential ID, user handle or key is ever known here.
    static func passkey(_ step: PasskeyNotice, actingOn tab: TabID?) -> ReplyNotice {
        let place = step.tab == tab ? "the page" : "the page on tab \(step.tab)"
        let wants = step.action == .create ? "make a passkey" : "sign in with the agent's passkey"
        let line: String
        switch step.phase {
        case .waiting:
            line = "A passkey request from \(place) (the site is in the page block) is waiting for the person's approval in Offstage's menu bar menu; "
                + "the page's own call stays pending until they answer or the request's time limit passes."
        case .ended(let result):
            let outcome = switch result {
            case .created: "Offstage made the agent's passkey."
            case .signedIn: "Offstage signed the page in with the agent's passkey."
            case .denied: "the person denied it."
            case .timedOut: "nobody answered in time, so it was refused."
            case .paused: "it was refused because every session is paused."
            case .noPasskey: "the agent has no passkey for that site."
            case .noSession: "it was refused because this browser belongs to no Claude session."
            case .canceled: "it ended without an answer (the page gave up or the session ended)."
            case .locked: "it was refused because the Mac is locked; Offstage's passkeys sign only while it is unlocked."
            case .failed: "it could not be completed (the passkey store failed)."
            case .frameOrigin: "it was refused because the calling frame's origin is opaque or not secure, or Offstage could not "
                + "confirm the frames above it."
            case .framePolicy: "it was refused because the calling frame may not use passkeys: an iframe allow attribute above it "
                + "withholds the feature, or its cross-origin page does not delegate it."
            case .noActivation: "it was refused because a frame from another site may make a passkey only during a user "
                + "activation, such as a click in that frame."
            case .noSecurityKey: "it was refused because the page asked for a security key; Offstage makes platform passkeys only."
            case .unreadable: "it was refused because Offstage could not read the request."
            }
            line = "A passkey request from \(place) to \(wants) ended: \(outcome)"
        }
        // A request refused before it named a site carries its frame's host, empty for an opaque origin.
        let site = step.relyingPartyID.isEmpty ? "" : ", site \(limited(step.relyingPartyID, to: 100))"
        return ReplyNotice(line: line, pageText: "passkey \(step.action.rawValue) request\(site)")
    }

    /// The end of a reload notice, the same for every cause.
    private static let replacedTail = "Offstage replaced the tab's view and restored its history (the same address; the "
        + "session's logins are kept). What the page held only in memory is gone, the globals your scripts set included, and "
        + "refs from before are stale: read the page again."
    /// The end of a reload notice for a call that held the page's process awake.
    private static let reloadedTail = "kept its process awake, so " + replacedTail

    // MARK: File choosers (ofs-xqd.6)

    private static func chooserWhat(_ request: FileChooserRequest) -> String {
        request.allowsDirectories ? "a folder" : request.allowsMultipleSelection ? "files (several at once)" : "a file"
    }

    /// The accepted types and the origin, for the untrusted block: both come from the page.
    private static func chooserPageText(_ chooser: HeldFileChooser) -> String? {
        var details: [String] = []
        let shown = chooser.request.acceptedTypes.prefix(maximumAcceptedTypes).map { limited($0, to: 100) }
        if !shown.isEmpty {
            let more = chooser.request.acceptedTypes.count - shown.count
            details.append("accepts " + shown.joined(separator: ", ") + (more > 0 ? " and \(more) more" : ""))
        }
        guard chooser.origin != nil || !details.isEmpty else { return nil }
        let heading = "file chooser \(chooser.id)" + (chooser.origin.map { " from \($0)" } ?? "")
        return ([heading] + details).joined(separator: ", ")
    }

    /// A chooser the page opened and Offstage holds: said in every reply until it is answered or ends.
    private static func openChooser(_ chooser: HeldFileChooser, actingOn tab: TabID?) -> ReplyNotice {
        let place = chooser.tab == tab ? "this tab" : "tab \(chooser.tab)"
        let frame = chooser.isMainFrame ? "" : " (from a frame inside the page)"
        let tabArgument = chooser.tab == tab ? "" : " and tab \(chooser.tab)"
        let line = "File chooser \(chooser.id): the page on \(place) is asking to choose \(chooserWhat(chooser.request))\(frame). Offstage shows no panel and "
            + "holds it; the page keeps running. Answer it with the upload tool (paths\(tabArgument)), or leave it: it is canceled when the page loads "
            + "a new page, its tab closes, or after \(minutes(HeldFileChooser.holdLimit))."
        return ReplyNotice(line: line, pageText: chooserPageText(chooser))
    }

    private static func dismissedChooser(_ chooser: HeldFileChooser, _ reason: FileChooserDismissal, actingOn tab: TabID?) -> ReplyNotice {
        let place = chooser.tab == tab ? "" : " on tab \(chooser.tab)"
        return ReplyNotice(line: "File chooser \(chooser.id)\(place): the page's request to choose \(chooserWhat(chooser.request)) was canceled because \(reason.rawValue); the page got no file.",
                           pageText: chooserPageText(chooser))
    }

    // MARK: Downloads (ofs-xqd.7)

    /// The most megabytes a refusal names (the limit, a number Offstage chose).
    private static func megabytes(_ bytes: Int64) -> String { "\(bytes / 1_048_576) MB" }

    /// A download still arriving. Offstage's sentence has no page word; the suggested name is in the block.
    private static func openDownload(_ progress: DownloadProgress, actingOn tab: TabID?) -> ReplyNotice {
        let place = progress.tab == tab ? "" : " on tab \(progress.tab)"
        return ReplyNotice(line: "Download \(progress.id)\(place) is still arriving (\(progress.receivedBytes) bytes so far). Offstage saves it in this session's downloads folder; "
            + "the reply after it finishes gives its path, size and type. Nothing is opened.",
                           pageText: progress.suggestedName.isEmpty ? nil : "download \(progress.id): \(limited(progress.suggestedName, to: 200))")
    }

    /// A finished download. The path (which holds the page's suggested name, made safe), size and type are in the page block:
    /// the name and the type come from the page or the server, so Offstage's own sentence names none of them.
    private static func download(_ report: DownloadReport, actingOn tab: TabID?) -> ReplyNotice {
        let place = report.tab == tab ? "" : " on tab \(report.tab)"
        let source = report.sourceURL.flatMap { url -> String? in
            guard let scheme = url.scheme, let host = url.host() else { return url.scheme.map { "\($0):" } }
            return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
        }
        let name = limited(report.suggestedName, to: 200)
        switch report.result {
        case .saved(let path, let byteCount):
            let type = report.mimeType.map { limited($0, to: 100) } ?? "unknown"
            var parts = ["download \(report.id): saved at \(path)", "\(byteCount) bytes", "type \(type)"]
            if let source { parts.append("from \(source)") }
            if !name.isEmpty { parts.append("named \(name) by the page") }
            return ReplyNotice(line: "Download \(report.id)\(place) finished and is saved in this session's downloads folder; its path, size and type are in the page block. "
                + "Nothing was opened. Read it with a file tool, or hand it to a page with the upload tool.",
                               pageText: parts.joined(separator: ", "))
        case .tooLarge(let limit):
            return ReplyNotice(line: "Download \(report.id)\(place) was not saved: it is larger than the \(megabytes(limit)) limit, and nothing was kept.",
                               pageText: name.isEmpty ? nil : "download \(report.id): \(name)" + (source.map { " from \($0)" } ?? ""))
        case .noFolder:
            return ReplyNotice(line: "Download \(report.id)\(place) was refused: this Offstage has nowhere to save downloads.",
                               pageText: name.isEmpty ? nil : "download \(report.id): \(name)")
        case .failed(let reason):
            return ReplyNotice(line: "Download \(report.id)\(place) failed (\(reason)); nothing was kept.",
                               pageText: name.isEmpty ? nil : "download \(report.id): \(name)" + (source.map { " from \($0)" } ?? ""))
        case .canceled:
            return ReplyNotice(line: "Download \(report.id)\(place) was canceled because its tab closed; nothing was kept.",
                               pageText: name.isEmpty ? nil : "download \(report.id): \(name)")
        }
    }

    // MARK: Native UI surfaces (ofs-5uz.15)

    /// The most accepted types one notice names; the rest are counted.
    static let maximumAcceptedTypes = 8

    /// Offstage's sentence for a native surface it answered by policy, and the page's words (origin, realm, host,
    /// accepted types, domains) for the untrusted block.
    static func surface(_ refusal: SurfaceRefusal, actingOn tab: TabID?) -> ReplyNotice {
        let subject = refusal.tab == tab ? "The page" : "The page on tab \(refusal.tab)"
        let server = refusal.tab == tab ? "A server this tab loaded from" : "A server tab \(refusal.tab) loaded from"
        let frame = refusal.isMainFrame == false ? " (from a frame inside the page)" : ""
        let times = refusal.count > 1 ? " (\(refusal.count) times)" : ""
        let guess = refusal.attribution == .byTiming ? " WebKit did not say which page asked; this tab's page was the only one Offstage had just acted on." : ""
        var heading: String
        var details: [String] = []
        let line: String
        switch refusal.surface {
        case .fileChooser(let request):
            let what = request.allowsDirectories ? "a folder" : request.allowsMultipleSelection ? "files (several at once)" : "a file"
            line = "\(subject) asked to choose \(what)\(frame)\(times) and Offstage canceled the chooser, as Cancel would, so the page got no file."
            heading = "file chooser"
            let shown = request.acceptedTypes.prefix(maximumAcceptedTypes).map { limited($0, to: 100) }
            if !shown.isEmpty {
                let more = request.acceptedTypes.count - shown.count
                details.append("accepts " + shown.joined(separator: ", ") + (more > 0 ? " and \(more) more" : ""))
            }
        case .picker(let kind):
            let place = refusal.tab == tab ? "" : " on tab \(refusal.tab)"
            line = "The page's \(kind.rawValue)\(place) was not shown\(frame)\(times): pages in Offstage never open native pickers. \(pickerHint(kind))"
            heading = kind.rawValue
        case .contextMenu:
            line = "\(subject) opened a context menu\(frame)\(times) and Offstage dismissed it unseen."
            heading = "context menu"
        case .validationMessage:
            line = "\(subject) showed a form validation message\(frame)\(times) that Offstage kept off the screen: a field is empty or invalid. Read the page to find it."
            heading = "validation message"
        case .httpAuthentication(let scheme, let realm, let host):
            // A challenge names no frame: it may come from the page's own load, a frame's or a resource's. The server's
            // host is in the page block.
            line = "\(server) asked for an HTTP sign-in (\(scheme.rawValue))\(times) and Offstage sent no credentials, so what asked for it (the page itself, a frame or a resource) got the server's own answer, often a 401 page. HTTP sign-in is not supported in v1."
            heading = "HTTP sign-in"
            if let host { details.append("host \(limited(host, to: 200))") }
            if let realm { details.append("realm \(limited(realm, to: maximumClosedMessageLength))") }
        case .clientCertificate(let host):
            line = "\(server) asked for a client certificate\(times) and Offstage offered none: Offstage does not use client certificates."
            heading = "client certificate request"
            if let host { details.append("host \(limited(host, to: 200))") }
        case .print:
            line = "\(subject) asked to print\(frame)\(times) and Offstage printed nothing and showed no print panel."
            heading = "print request"
        case .storageAccess(let requesting, let current):
            line = "\(subject) asked for storage access\(frame)\(times) and Offstage refused without asking, so the embedded page keeps no access to its own cookies here."
            heading = "storage access request"
            details.append("for \(limited(requesting, to: 200)) under \(limited(current, to: 200))")
        }
        if let origin = refusal.origin { heading += " from \(origin)" }
        let pageText = refusal.origin == nil && details.isEmpty ? nil : ([heading] + details).joined(separator: ", ")
        return ReplyNotice(line: line + guess, pageText: pageText)
    }

    /// What the agent can do instead of the picker.
    static func pickerHint(_ kind: PickerKind) -> String {
        switch kind {
        case .selectMenu:
            "Choose the option with fill, by its value or label."
        case .dateTime:
            "Set the value with fill in the field's own form: 2026-12-24 for a date, 13:45 for a time, 2026-12-24T13:45 for date and time, 2026-12 for a month, 2026-W52 for a week."
        case .color:
            "Set the value with fill as #rrggbb."
        case .datalist:
            "Type the value with fill; the suggestions stay hidden."
        case .unknown:
            "Set the field's value with fill instead."
        }
    }

    // MARK: Pieces

    private static func frameNote(_ dialog: PageDialog) -> String {
        dialog.isMainFrame ? "" : " from a frame inside the page"
    }

    private static func messageNote(_ dialog: PageDialog) -> String {
        dialog.message.isEmpty && dialog.defaultText == nil ? "" : " Its text is in the page block as dialog \(dialog.id)."
    }

    private static func button(_ answer: DialogAnswer) -> String {
        answer.isAccept ? "OK" : "Cancel"
    }

    /// What an accepted prompt sent the page. The agent's text is given by its length only: a page
    /// can prompt for anything, a password included (ofs-vhe.27).
    private static func sentText(_ dialog: PageDialog, _ answer: DialogAnswer) -> String {
        guard dialog.kind == .prompt, case .accept(let text) = answer else { return "" }
        if let text {
            return " with your text (\(text.count) character\(text.count == 1 ? "" : "s"))"
        }
        return dialog.defaultText?.isEmpty == false ? " with its default text" : " with empty text"
    }

    /// The dialog's page text: kind, origin, message and a prompt's default text.
    private static func quote(_ dialog: PageDialog, limit: Int) -> String {
        var heading = "dialog \(dialog.id) (\(dialog.kind.rawValue)"
        if let origin = dialog.origin { heading += ", from \(origin)" }
        heading += ")"
        var text = "\(heading): \(limited(dialog.message, to: limit))"
        if let defaultText = dialog.defaultText { text += " [default text: \(limited(defaultText, to: limit))]" }
        return text
    }

    private static func limited(_ text: String, to limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    private static func minutes(_ duration: Duration) -> String {
        let minutes = Int(duration.components.seconds / 60)
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
}
