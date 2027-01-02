import Foundation

// Page policies (ofs-vhe.17):
// JavaScript dialogs, the answer to them, the permissions pages are refused, and what the next tool
// reply says about all of it. docs/architecture.md, "Page policies", has the state machine.

/// A JavaScript dialog a page opened: `alert`, `confirm` or `prompt`.
///
/// `message`, `defaultText` and `origin` come from the page. They are untrusted text: a tool puts
/// them inside the response contract's untrusted block, never in Offstage's own line.
public struct PageDialog: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable, CaseIterable {
        case alert, confirm, prompt
    }

    /// How long an unanswered confirm or prompt is held before it is dismissed (10 minutes).
    public static let holdLimit: Duration = .seconds(600)

    /// Unique within its session, increasing in the order the session's dialogs open. Ids count
    /// per session, so they reveal nothing about other sessions.
    public let id: Int
    /// The tab whose page opened it. A dialog from a subframe belongs to the frame's tab, and one
    /// from a page-opened popup to the popup's own tab.
    public let tab: TabID
    public let kind: Kind
    /// The text the page passed. Untrusted.
    public let message: String
    /// The prompt's prefilled text; nil for alerts and confirms. Untrusted.
    public let defaultText: String?
    /// The opening frame's origin (`scheme://host[:port]`), nil when it is opaque. Untrusted.
    public let origin: String?
    /// False when a frame inside the page opened it.
    public let isMainFrame: Bool
    public let openedAt: Date

    public init(id: Int, tab: TabID, kind: Kind, message: String, defaultText: String? = nil,
                origin: String?, isMainFrame: Bool, openedAt: Date = Date()) {
        self.id = id
        self.tab = tab
        self.kind = kind
        self.message = message
        self.defaultText = defaultText
        self.origin = origin
        self.isMainFrame = isMainFrame
        self.openedAt = openedAt
    }
}

/// How a held confirm or prompt is answered: the page sees OK or Cancel.
public enum DialogAnswer: Sendable, Equatable {
    /// OK. For a prompt, `promptText` is what the page receives; nil sends its default text (an
    /// empty string when it has none), as a person pressing OK without typing would. Ignored for a
    /// confirm.
    case accept(promptText: String? = nil)
    /// Cancel: a confirm returns false, a prompt null.
    case dismiss

    public var isAccept: Bool {
        if case .accept = self { return true }
        return false
    }
}

/// An answer given before the dialog opens, for the duration of one action
/// (`BrowserEngine.answeringDialogs`). A kind with no answer here is held as usual.
public struct DialogPreAnswer: Sendable, Equatable {
    /// The answer to every confirm the action raises; nil holds them.
    public var confirm: DialogAnswer?
    /// The answer to every prompt the action raises; nil holds them.
    public var prompt: DialogAnswer?

    public init(confirm: DialogAnswer? = nil, prompt: DialogAnswer? = nil) {
        self.confirm = confirm
        self.prompt = prompt
    }

    /// click's `acceptDialogs`: confirms are accepted, so an
    /// expected "Are you sure?" never pauses. Prompts are still held: they ask for text the flag
    /// cannot carry, so the agent answers them with the dialog tool. Alerts are always accepted.
    public static let acceptDialogs = DialogPreAnswer(confirm: .accept(), prompt: nil)

    /// The answer this gives a dialog of `kind`, or nil when the dialog is held. Alerts are
    /// accepted whatever the pre-answer says.
    public func answer(for kind: PageDialog.Kind) -> DialogAnswer? {
        switch kind {
        case .alert: .accept()
        case .confirm: confirm
        case .prompt: prompt
        }
    }
}

/// Why a held dialog was dismissed without an answer. Each one is reported in the next reply.
public enum DialogDismissal: String, Sendable, Equatable, CaseIterable {
    case tabClosed = "its tab closed"
    case sessionUnloaded = "the session's pages were released"
    case timedOut = "nobody answered it within the time limit"
    case processEnded = "the page's process ended"
    /// The hosting switch replaced the page's web view (ofs-3jg.3). A safety net only: the switch never replaces a view
    /// whose page holds a dialog, and checks that right before the swap.
    case viewReplaced = "its page moved to a new web view"
}

/// How a dialog ended.
public enum DialogResolution: Sendable, Equatable {
    /// An alert, accepted the moment it opened.
    case acceptedAlert
    /// Answered through `BrowserEngine.answerDialog`.
    case answered(DialogAnswer)
    /// Answered at once by the pre-answer of the action that raised it.
    case answeredInAdvance(DialogAnswer)
    /// Dismissed without an answer: the page saw Cancel.
    case dismissed(DialogDismissal)
}

/// What a page asked for and was refused. Pages in Offstage never get these.
public enum PermissionKind: String, Sendable, Equatable, CaseIterable {
    case camera
    case microphone
    case cameraAndMicrophone = "camera and microphone"
    case geolocation = "location"
}

/// One refused permission request.
public struct PermissionRefusal: Sendable, Equatable {
    public let tab: TabID
    public let kind: PermissionKind
    /// The requesting origin (`scheme://host[:port]`). Untrusted.
    public let origin: String?
    public let isMainFrame: Bool

    public init(tab: TabID, kind: PermissionKind, origin: String?, isMainFrame: Bool) {
        self.tab = tab
        self.kind = kind
        self.origin = origin
        self.isMainFrame = isMainFrame
    }
}

// MARK: Native UI surfaces (ofs-5uz.15)

/// A form control's native picker. WebKit shows each one in the app process, and Offstage keeps every one of them off
/// the screen while a session is hidden (docs/architecture.md, "Native UI surfaces").
public enum PickerKind: String, Sendable, Equatable, CaseIterable {
    /// A `<select>` menu.
    case selectMenu = "select menu"
    /// The date and time picker of a `date`, `time`, `datetime-local`, `month` or `week` input.
    case dateTime = "date or time picker"
    /// The color picker of a `color` input (WebKit's popover, and the color panel behind it).
    case color = "color picker"
    /// A text field's `<datalist>` suggestions.
    case datalist = "suggestion list"
    /// A picker the layer that stopped it cannot name (a child window of a live session's host window, seen without
    /// WebKit's picker request).
    case unknown = "picker"
}

/// An HTTP authentication scheme a server asked for. Offstage gives none of them credentials in v1.
public enum HTTPAuthenticationScheme: String, Sendable, Equatable, CaseIterable {
    case basic = "Basic"
    case digest = "Digest"
    case ntlm = "NTLM"
    case negotiate = "Negotiate"
    /// A scheme WebKit names in a way Offstage does not know.
    case other = "another HTTP scheme"
}

/// A file chooser a page asked for (`<input type=file>`: its click or `showPicker()`).
public struct FileChooserRequest: Sendable, Equatable {
    /// The input takes several files (`multiple`).
    public let allowsMultipleSelection: Bool
    /// The input picks a folder (`webkitdirectory`).
    public let allowsDirectories: Bool
    /// The MIME types and file extensions the input's `accept` names, as WebKit hands them over; empty when it names
    /// none or WebKit's list is unavailable. Untrusted page text.
    public let acceptedTypes: [String]

    public init(allowsMultipleSelection: Bool = false, allowsDirectories: Bool = false, acceptedTypes: [String] = []) {
        self.allowsMultipleSelection = allowsMultipleSelection
        self.allowsDirectories = allowsDirectories
        self.acceptedTypes = acceptedTypes
    }
}

/// A native surface a page asked for that Offstage kept off the screen and answered by policy (ofs-5uz.15).
public enum NativeSurface: Sendable, Equatable {
    /// A file chooser shown to the person on a revealed page (ofs-ml8.3). A hidden page's is held for the agent instead
    /// (`HeldFileChooser`), so nothing reports this for it.
    case fileChooser(FileChooserRequest)
    /// Not shown: the page sees the picker closed again, its value unchanged.
    case picker(PickerKind)
    /// A native context menu, refused as if dismissed (the DOM paste backstop).
    case contextMenu
    /// A form validation bubble (`reportValidity()`, or submitting a form with an invalid field): a popover, not shown.
    case validationMessage
    /// An HTTP authentication challenge, continued without credentials, so the page shows the server's own response.
    /// `realm` and `host` come from the server: untrusted.
    case httpAuthentication(scheme: HTTPAuthenticationScheme, realm: String?, host: String?)
    /// A TLS client-certificate request, continued without a certificate. `host` is untrusted.
    case clientCertificate(host: String?)
    /// `window.print()`: nothing is printed and no print panel is shown.
    case print
    /// `document.requestStorageAccess()`, refused without WebKit's panel. Both domains come from the page: untrusted.
    case storageAccess(requestingDomain: String, currentDomain: String)
}

/// One request for a native surface and the tab whose page made it. A request repeated before the next reply is counted
/// on the queued notice instead of filling the reply (`count`).
public struct SurfaceRefusal: Sendable, Equatable {
    /// How the request was tied to its tab.
    public enum Attribution: String, Sendable, Equatable {
        /// WebKit named the web view (a delegate call, a gate's anchor view, a picker request, the page guard).
        case exact
        /// WebKit named no view (a windowless context menu): the only tab with a page call open or ended moments before.
        case byTiming
    }

    public let tab: TabID
    public let surface: NativeSurface
    /// The requesting frame's origin (`scheme://host[:port]`) when WebKit names the frame. Untrusted.
    public let origin: String?
    /// False when a frame inside the page asked; nil when WebKit does not say.
    public let isMainFrame: Bool?
    public let attribution: Attribution
    /// How many times the same request came before the reply that reports it.
    public var count: Int

    public init(tab: TabID, surface: NativeSurface, origin: String? = nil, isMainFrame: Bool? = nil,
                attribution: Attribution = .exact, count: Int = 1) {
        self.tab = tab
        self.surface = surface
        self.origin = origin
        self.isMainFrame = isMainFrame
        self.attribution = attribution
        self.count = count
    }

    /// True when `other` is the same request again: same tab, surface and frame.
    public func isRepeat(of other: SurfaceRefusal) -> Bool {
        tab == other.tab && surface == other.surface && origin == other.origin && isMainFrame == other.isMainFrame
    }
}

/// Something a page did that the next tool reply on its session reports.
public enum PageNotice: Sendable, Equatable {
    /// A dialog closed without the agent's answer: an alert accepted, a confirm answered in advance,
    /// or a held dialog dismissed. Dialogs the agent answered are not repeated here.
    case dialogClosed(PageDialog, DialogResolution)
    case permissionRefused(PermissionRefusal)
    /// The page asked to confirm leaving it (`beforeunload`) and Offstage left at once, as a person
    /// pressing Leave would. `beforeunload` never blocks a navigation or a close. `message` is the text the page set
    /// (its `returnValue`), often empty: untrusted.
    case leftDespiteWarning(tab: TabID, origin: String?, message: String = "")
    /// The page asked for a native surface (a file chooser, a picker, a context menu, HTTP sign-in, a client
    /// certificate, printing, storage access, a validation bubble) and Offstage answered by policy without showing anything
    /// (ofs-5uz.15).
    case surfaceRefused(SurfaceRefusal)
    /// A held file chooser was canceled without the agent's files (its tab closed, the page navigated, the time limit,
    /// ...). A chooser the agent answered is not repeated here (ofs-xqd.6).
    case fileChooserDismissed(HeldFileChooser, FileChooserDismissal)
    /// A download ended: saved in the session's downloads folder, or refused or failed (ofs-xqd.7).
    case download(DownloadReport)
    /// Offstage replaced the tab's web view and loaded its page again from its history, as the hosting switch does (the
    /// same store and address, refs from before stale, what the page held only in memory gone), for `cause` (ofs-zrb).
    case pageReloaded(tab: TabID, cause: PageReloadCause)
    /// The session is read-only and a page's write was refused, or went out despite it (ofs-5uz.32). A refusal repeated
    /// before the next reply is counted on the queued notice (`WriteRefusal.count`).
    case writeRefused(WriteRefusal)
    /// A page's passkey request waits for the person's approval, or ended (ofs-5uz.34). A request that ends before the
    /// reply replaces its own waiting notice, so each request and each outcome is said once.
    case passkey(PasskeyNotice)
    /// Offstage made a hidden tab live on its own, in place, because its page needs rendering a hidden tab never does
    /// (ofs-57v.15).
    case wentLive(LiveOnDemand)
    /// The local network fence refused a public page's navigation to a local address (ofs-4h1). Says only the kind of address
    /// and how the page asked; the address is the page's choice and never appears.
    case localNavigationRefused(LocalNavigationRefusal)
    /// What became of the person's question about such a refusal (ofs-e3o): opened, denied, or ended unanswered.
    case localNavigationAnswered(LocalNavigationAnswer)
}

/// Navigations the local network fence refused in one tab since the last reply (ofs-4h1): one notice for the tab, with a
/// count, however many came; refusals on a page the person was shown are a notice of their own (`whileRevealed`).
public struct LocalNavigationRefusal: Sendable, Equatable {
    /// How the page asked to open the local address.
    public enum Kind: String, Sendable, Equatable {
        case link
        case script
        case form
        case newWindow = "new window"
        case frame
    }

    public var tab: TabID
    /// The ways the page asked, in the order they first came, each once.
    public var kinds: [Kind]
    public var count: Int
    /// The tab's page was in the person's session window: the agent's actions wait while the person holds the page, so the
    /// click may have been the person's own.
    public var whileRevealed: Bool
    /// Offstage asked the person whether to open it (ofs-e3o), or folded the refusal into a question already waiting: the
    /// navigation waits on their answer, and a later reply carries it (`PageNotice.localNavigationAnswered`).
    public var waitsOnPerson: Bool
    /// The question is in the session window's sidebar: the person had the session's window open, whether or not it showed
    /// this tab (a tab the window does not show is still the session's). Always so for a refusal `whileRevealed` that
    /// waits on the person.
    public var askedInSessionWindow: Bool

    public init(tab: TabID, kinds: [Kind], count: Int = 1, whileRevealed: Bool = false, waitsOnPerson: Bool = false,
                askedInSessionWindow: Bool = false) {
        self.tab = tab
        self.kinds = kinds
        self.count = count
        self.whileRevealed = whileRevealed
        self.waitsOnPerson = waitsOnPerson
        self.askedInSessionWindow = askedInSessionWindow
    }

    /// Whether `other` joins this notice: the same tab, both shown to the person or neither.
    public func joins(_ other: LocalNavigationRefusal) -> Bool {
        tab == other.tab && whileRevealed == other.whileRevealed
    }

    /// Adds `other`'s refusals (one that `joins` this notice) to it.
    public mutating func absorb(_ other: LocalNavigationRefusal) {
        for kind in other.kinds where !kinds.contains(kind) { kinds.append(kind) }
        count += other.count
        waitsOnPerson = waitsOnPerson || other.waitsOnPerson
        askedInSessionWindow = askedInSessionWindow || other.askedInSessionWindow
    }
}

// MARK: The person's question about a refused local navigation (ofs-e3o)

/// What became of the person's question about a navigation the local network fence refused (ofs-e3o), for the session's
/// next reply. The local host is the page's choice: it goes in the reply's page block, never in Offstage's sentence.
public struct LocalNavigationAnswer: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        /// The person allowed it, and Offstage opened the local host's root address in the tab as its own navigation (the
        /// page's scheme, host and port at the path `/`: never the path or query the page chose, which the question does
        /// not show). `forSession`: they chose Allow for This Session, so the session's later navigations to that host go
        /// through without asking.
        case opened(forSession: Bool)
        /// The person chose Deny: the navigation stays refused.
        case denied
        /// Nobody answered within the question's time limit.
        case timedOut
        /// The person paused every session, which ends every question waiting.
        case paused
        /// Offstage took the question back before it opened anything. `forSession`: the person had answered Allow for This
        /// Session before it did, so that host is allowed for the rest of the session all the same.
        case withdrawn(Withdrawal, forSession: Bool = false)
    }

    /// Why Offstage took a question back.
    public enum Withdrawal: String, Sendable, Equatable {
        /// The tab loaded another page before the answer came (or before an allowed address could open).
        case leftPage = "left page"
        /// The tab closed, or the session's pages were unloaded.
        case tabClosed = "tab closed"
        /// A secret fill was still typing into the page that asked, and the address would have taken its keys.
        case secretFill = "secret fill"
        /// A confirm or prompt still held the page that asked (its own, or one of a page sharing its process), which a
        /// load would have dismissed unanswered.
        case dialog
    }

    public var tab: TabID
    /// The local host the page asked to open (the host only: no scheme, port, path or query). Untrusted.
    public var host: String
    public var outcome: Outcome
    /// The question was asked in the person's session window (the session's window was open, whichever tab it showed),
    /// not in the menu and a notification.
    public var inSessionWindow: Bool

    public init(tab: TabID, host: String, outcome: Outcome, inSessionWindow: Bool = false) {
        self.tab = tab
        self.host = host
        self.outcome = outcome
        self.inSessionWindow = inSessionWindow
    }
}

/// One question to the person about a public page's navigation to a local address that the local network fence refused
/// (ofs-e3o). It names the page's site and the local host, never the address's path or query, which the page chose.
public struct LocalNavigationQuestion: Sendable, Equatable {
    public var tab: TabID
    /// The host of the page that asked (the tab's page, or for a new tab with no page yet, the page that opened it); nil when
    /// neither has one. The question names it by its registrable domain.
    public var pageHost: String?
    /// The local host the page asked to open: the host only, in brackets for an IPv6 address.
    public var host: String
    /// The session's window was open in front of the person (whichever tab it showed): the window's sidebar asks, and no
    /// notification is posted.
    public var inSessionWindow: Bool

    public init(tab: TabID, pageHost: String?, host: String, inSessionWindow: Bool = false) {
        self.tab = tab
        self.pageHost = pageHost
        self.host = host
        self.inSessionWindow = inSessionWindow
    }
}

/// The person's answer to a `LocalNavigationQuestion`, or how it ended without one.
public enum LocalNavigationDecision: Sendable, Equatable {
    case allowOnce
    /// Allowed, and the host allowed for the rest of the Claude session: `LocalNavigationAsking.allowsForSession` answers
    /// true for it from now on.
    case allowForSession
    case deny
    case timedOut
    case paused
    /// The Claude session ended, or the question was withdrawn (its asking task canceled).
    case ended
}

/// Asks the person about a public page's refused navigation to a local address (ofs-e3o). The app's answers through its
/// person approvals (the status menu's card, the notification, the session window's sidebar); an engine without one asks
/// nobody, and the fence refuses as before.
public protocol LocalNavigationAsking: Sendable {
    /// Whether a question can be asked now: false while the person has every session paused, or when the browser belongs
    /// to no Claude session.
    func canAsk() -> Bool
    /// Whether the person allowed `host` for the rest of the Claude session (Allow for This Session), without asking: the
    /// fence then lets the session's navigations to it through. False while every session is paused.
    func allowsForSession(_ host: String) -> Bool
    /// Asks the person and waits for the answer, the time limit, a pause or the session's end. Canceling the calling task
    /// withdraws the question (its card and notification go).
    func ask(_ question: LocalNavigationQuestion) async -> LocalNavigationDecision
}

/// One step of a page's passkey request, for the agent's next reply (ofs-5uz.34). Names the site (the relying party ID, or
/// for a request refused before one was known the calling frame's host, empty for an opaque origin) and never a
/// credential ID, a user handle or a key.
public struct PasskeyNotice: Sendable, Equatable {
    public enum Action: String, Sendable, Equatable { case create, signIn = "sign-in" }
    public enum Phase: Sendable, Equatable {
        /// Waiting for the person's answer in the menu bar menu.
        case waiting
        case ended(Result)
    }
    public enum Result: String, Sendable, Equatable {
        case created
        case signedIn = "signed-in"
        case denied
        case timedOut = "timed-out"
        case paused
        case noPasskey = "no-passkey"
        case noSession = "no-session"
        case canceled
        /// The Mac was locked, so the passkey could not be made or used (ofs-ub8).
        case locked
        case failed
        /// Refused before anybody was asked (ofs-wgr), so the page's generic `NotAllowedError` says nothing of why: the
        /// calling frame's origin is opaque or not secure, or the frames above it could not be confirmed.
        case frameOrigin = "frame-origin"
        /// An iframe `allow` attribute withholds the passkey feature from the calling frame, or a cross-origin frame's page
        /// does not delegate it.
        case framePolicy = "frame-policy"
        /// A cross-origin frame asked to create a passkey without a user activation.
        case noActivation = "no-activation"
        /// The page asked for a security key; Offstage makes platform passkeys only.
        case noSecurityKey = "no-security-key"
        /// Offstage could not read the request.
        case unreadable
    }

    public var tab: TabID
    /// The page's own token for the request, unique within the tab's page: pairs an outcome with its waiting notice.
    public var request: String
    public var relyingPartyID: String
    public var action: Action
    public var phase: Phase

    public init(tab: TabID, request: String, relyingPartyID: String, action: Action, phase: Phase) {
        self.tab = tab
        self.request = request
        self.relyingPartyID = relyingPartyID
        self.action = action
        self.phase = phase
    }

    /// True when `other` is this request's earlier step.
    public func isStep(of other: PasskeyNotice) -> Bool {
        tab == other.tab && request == other.request
    }
}

/// Why Offstage loaded a tab's page again on its own (`PageNotice.pageReloaded`).
public enum PageReloadCause: Sendable, Equatable {
    /// A script call (`evaluate`) that timed out was still open in the hidden page this many seconds after its timeout,
    /// keeping the page's process awake, and the page did not run the end Offstage sent it.
    case abandonedScriptCall(secondsAfterTimeout: Int)
    /// A repeatable script's first run was cut off by the page loading another document (the second run went on in the
    /// new one), and its call was still open in the old document, in a hidden page, this many seconds after the evaluate
    /// ended, keeping the page's process awake (ofs-fm3). A navigation left it open; no time limit was involved.
    case scriptCallLeftByNavigation(secondsAfterEnd: Int)
    /// Idle tier 1 (ofs-3jg.5): the session had no call and nothing from the person for this many seconds, so its pages went
    /// back to hidden hosting, and this page's view, which had been live, was replaced so its process can suspend.
    case idleTierOne(idleSeconds: Int)
}

/// A session's dialogs still open and its notices since the last `takePageNotices`.
public struct PageNotices: Sendable, Equatable {
    /// Confirms and prompts held now, oldest first. Each pauses its page until answered.
    public var openDialogs: [PageDialog]
    /// File choosers held now, oldest first (ofs-xqd.6). Each waits for the agent's files; the page keeps running.
    public var openFileChoosers: [HeldFileChooser]
    /// Downloads still arriving, oldest first (ofs-xqd.7).
    public var openDownloads: [DownloadProgress]
    /// What happened since the last take, oldest first.
    public var events: [PageNotice]
    /// Notices dropped because more arrived than a reply can carry.
    public var droppedEvents: Int
    /// Clipboard writes of the session's pages since the last take that no action outcome carried (ofs-vhe.32): made
    /// outside any action (a timer after a click, a script's own write), oldest first, text redacted by the engine.
    public var clipboardWrites: [ClipboardWrite]
    /// Writes kept off the system clipboard whose content is withheld: another session could have made them too, so
    /// the engine cannot tell whose they are.
    public var withheldClipboardWrites: Int
    /// Writes kept off the system clipboard and not listed: more arrived than a reply can carry.
    public var droppedClipboardWrites: Int

    public init(openDialogs: [PageDialog] = [], openFileChoosers: [HeldFileChooser] = [], openDownloads: [DownloadProgress] = [],
                events: [PageNotice] = [], droppedEvents: Int = 0,
                clipboardWrites: [ClipboardWrite] = [], withheldClipboardWrites: Int = 0, droppedClipboardWrites: Int = 0) {
        self.openDialogs = openDialogs
        self.openFileChoosers = openFileChoosers
        self.openDownloads = openDownloads
        self.events = events
        self.droppedEvents = droppedEvents
        self.clipboardWrites = clipboardWrites
        self.withheldClipboardWrites = withheldClipboardWrites
        self.droppedClipboardWrites = droppedClipboardWrites
    }

    public var isEmpty: Bool {
        openDialogs.isEmpty && openFileChoosers.isEmpty && openDownloads.isEmpty && events.isEmpty && droppedEvents == 0
            && clipboardWrites.isEmpty && withheldClipboardWrites == 0 && droppedClipboardWrites == 0
    }
}
