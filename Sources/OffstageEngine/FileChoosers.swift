import Foundation

// Held file choosers (ofs-xqd.6): a page's file chooser is kept for the agent, which answers it with files. Nothing is ever
// shown. docs/architecture.md, "File choosers", has the state machine.

/// A file chooser a page opened and Offstage is holding: the page waits for files or for Cancel. Unlike a JavaScript
/// dialog it does not pause the page; other calls run while it is held.
///
/// `request`, `origin` come from the page: untrusted text.
public struct HeldFileChooser: Sendable, Equatable, Identifiable {
    /// How long an unanswered chooser is held before it is canceled: 5 minutes.
    public static let holdLimit: Duration = .seconds(300)

    /// Unique within its session (it shares the dialogs' counter).
    public let id: Int
    /// The tab whose page opened it.
    public let tab: TabID
    /// Several files, folders and the accepted types the input asked for.
    public let request: FileChooserRequest
    /// The opening frame's origin (`scheme://host[:port]`), nil when it is opaque. Untrusted.
    public let origin: String?
    /// False when a frame inside the page opened it.
    public let isMainFrame: Bool
    public let openedAt: Date

    public init(id: Int, tab: TabID, request: FileChooserRequest, origin: String?, isMainFrame: Bool, openedAt: Date = Date()) {
        self.id = id
        self.tab = tab
        self.request = request
        self.origin = origin
        self.isMainFrame = isMainFrame
        self.openedAt = openedAt
    }
}

/// Why a held file chooser was canceled without the agent's files. Each one is reported in the next reply.
public enum FileChooserDismissal: String, Sendable, Equatable, CaseIterable {
    case tabClosed = "its tab closed"
    case sessionUnloaded = "the session's pages were released"
    case timedOut = "nobody answered it within the time limit"
    case processEnded = "the page's process ended"
    case viewReplaced = "its page moved to a new web view"
    /// The page committed a new document, so the input the chooser belonged to is gone.
    case navigated = "the page loaded a new page"
    /// The page opened another chooser while one was held (WebKit normally ignores that second request itself).
    case replaced = "the page opened another file chooser"
}

/// The files a call answers a held file chooser with. No files cancels the chooser: the page sees Cancel.
public struct FileChooserAnswer: Sendable, Equatable {
    public var files: [URL]

    public init(files: [URL]) {
        self.files = files
    }
}
