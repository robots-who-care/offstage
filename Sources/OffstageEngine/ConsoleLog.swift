import Foundation

// The console tool's engine types (ofs-5uz.30; docs/architecture.md, "The console tool").

/// What `BrowserEngine.console` returns from.
public enum ConsoleRange: Sendable, Equatable {
    /// What the page logged since the last read of this tab (or since the page loaded, for the first read of a document).
    case sinceLastRead
    /// Everything the page still holds since it loaded. It moves the cursor too.
    case sinceLoad
}

/// Where a console entry came from.
public enum ConsoleKind: String, Sendable, Equatable {
    /// A call to `console.log`, `info`, `warn`, `error`, `debug` or `assert` (a failed assertion).
    case console
    /// An exception no handler caught (`window` `error` event).
    case uncaught
    /// A promise rejection no handler caught (`unhandledrejection` event).
    case unhandledRejection = "unhandled-rejection"
}

/// A console severity, ordered: a filter keeps the entries at or above its level.
public enum ConsoleLevel: String, Sendable, Equatable, CaseIterable, Comparable {
    case debug, log, info, warn, error

    public static func < (lhs: ConsoleLevel, rhs: ConsoleLevel) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// One entry of the page's console. Everything in it came from the page: untrusted.
public struct ConsoleMessage: Sendable, Equatable {
    /// Counts up from 1 in a document, over every entry, so a gap shows what the page's buffer dropped.
    public var number: Int
    public var level: ConsoleLevel
    public var kind: ConsoleKind
    /// The text as the page's own console would show it (arguments joined by spaces), cut at `maximumTextLength`.
    public var text: String
    /// The script address the call or error came from, when the page said.
    public var source: String?
    public var line: Int?
    public var column: Int?

    /// The longest text one entry keeps (UTF-16 units, cut in the page).
    public static let maximumTextLength = 2000

    public init(number: Int, level: ConsoleLevel, kind: ConsoleKind, text: String, source: String? = nil, line: Int? = nil,
                column: Int? = nil) {
        self.number = number
        self.level = level
        self.kind = kind
        self.text = text
        self.source = source
        self.line = line
        self.column = column
    }
}

/// What one read of the console gives.
public struct ConsoleRead: Sendable, Equatable {
    /// The entries after the cursor, oldest first, all levels.
    public var messages: [ConsoleMessage]
    /// Entries the page's buffer dropped (it keeps the newest `bufferSize`) before this read could see them.
    public var dropped: Int
    /// The tab holds another document than the one the last read saw (it navigated, reloaded or restored a page), so
    /// the entries of the document before are gone.
    public var documentChanged: Bool
    /// The page's address and title when it was read.
    public var url: String?
    public var title: String?

    /// How many entries a page keeps.
    public static let bufferSize = 500

    public init(messages: [ConsoleMessage], dropped: Int = 0, documentChanged: Bool = false, url: String? = nil, title: String? = nil) {
        self.messages = messages
        self.dropped = dropped
        self.documentChanged = documentChanged
        self.url = url
        self.title = title
    }
}
