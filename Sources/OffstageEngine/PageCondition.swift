import Foundation

/// What the wait tool waits for (ofs-vhe.20; docs/architecture.md, "The wait tool"): text that appears, text that is gone,
/// and the main frame's address matching a pattern. Every part given must hold at the same moment. With no part at all the
/// wait is a fixed time (`BrowserEngine.waitForCondition` then runs to its timeout).
///
/// **Text.** A case-insensitive substring of the page's visible text with every run of white space collapsed to one space
/// (`normalized`): the main frame's `document.body.innerText` and the same for each frame the reader reaches (at most 16
/// subframes, 3 levels down, cross-origin ones included). `text` holds when one of them contains it; `textGone` when none
/// does. Not covered: form field values, text in shadow roots (innerText leaves it out), text drawn in a canvas or an image,
/// and frames past the reader's bounds. Text CSS hides (`display: none`, `visibility: hidden`) is not visible text, so it
/// does not count.
public struct PageCondition: Sendable, Equatable {
    /// Text that must be on the page, as given.
    public var text: String?
    /// Text that must not be on the page, as given.
    public var textGone: String?
    /// The pattern the main frame's address must match.
    public var url: URLPattern?

    public init(text: String? = nil, textGone: String? = nil, url: URLPattern? = nil) {
        self.text = text
        self.textGone = textGone
        self.url = url
    }

    /// No part: a fixed-time wait.
    public var isEmpty: Bool { text == nil && textGone == nil && url == nil }

    /// A text part is given, so the engine reads the page's text.
    public var readsText: Bool { text != nil || textGone != nil }

    /// `text` as the match compares it: white space runs collapsed to one space, trimmed, lower case. The engine's script
    /// does the same to the page's text.
    public static func normalized(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
    }
}

/// How `urlMatches` matches the main frame's address (`URL.absoluteString`), decided by its form:
/// - `/source/`: a regular expression (ICU, `NSRegularExpression`), searched anywhere in the address unless it anchors
///   itself with `^` and `$`. So `/checkout/` matches any address with `checkout` in it.
/// - a pattern with `*`: a glob over the whole address, `*` matching any run of characters (`/` included):
///   `http://127.0.0.1:*/done*`.
/// - anything else: a substring of the address.
/// Glob and substring matches are case-sensitive, as paths are; a regular expression can say `(?i)`.
public enum URLPattern: Sendable, Equatable, CustomStringConvertible {
    case regex(String)
    case glob(String)
    case substring(String)

    /// The pattern `text` spells. `invalidRequest` for an empty pattern or a regular expression ICU refuses.
    public static func parse(_ text: String) throws(EngineError) -> URLPattern {
        guard !text.isEmpty else { throw .invalidRequest("urlMatches must not be empty") }
        if text.count >= 3, text.hasPrefix("/"), text.hasSuffix("/") {
            let source = String(text.dropFirst().dropLast())
            guard (try? NSRegularExpression(pattern: source)) != nil else {
                throw .invalidRequest("urlMatches is not a regular expression ICU accepts (between the slashes)")
            }
            return .regex(source)
        }
        if text.contains("*") { return .glob(text) }
        return .substring(text)
    }

    /// Whether `url` (an address as text; nil for a tab with none) matches.
    public func matches(_ url: String?) -> Bool {
        let address = url ?? ""
        switch self {
        case .regex(let source):
            guard let expression = try? NSRegularExpression(pattern: source) else { return false }
            return expression.firstMatch(in: address, range: NSRange(address.startIndex..., in: address)) != nil
        case .glob(let pattern):
            return Self.globMatches(pattern, address)
        case .substring(let part):
            return address.contains(part)
        }
    }

    /// The kind, for Offstage's own lines (never the pattern: the agent knows it, and a reply need not repeat it).
    public var description: String {
        switch self {
        case .regex: "regular expression"
        case .glob: "glob"
        case .substring: "substring"
        }
    }

    /// `*` matches any run of characters; everything else matches itself. Anchored at both ends.
    private static func globMatches(_ pattern: String, _ text: String) -> Bool {
        let pieces = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        guard pieces.count > 1 else { return pattern == text }
        var rest = Substring(text)
        guard rest.hasPrefix(pieces[0]) else { return false }
        rest = rest.dropFirst(pieces[0].count)
        let last = pieces[pieces.count - 1]
        for piece in pieces.dropFirst().dropLast() where !piece.isEmpty {
            guard let range = rest.range(of: piece) else { return false }
            rest = rest[range.upperBound...]
        }
        return rest.count >= last.count && rest.hasSuffix(last)
    }
}

/// How a condition wait ended (`BrowserEngine.waitForCondition`).
public struct ConditionOutcome: Sendable, Equatable {
    public enum End: Sendable, Equatable {
        /// Every part held at once.
        case met
        /// The timeout passed first. For a fixed-time wait (an empty condition) this is the ordinary end.
        case timedOut
        /// The tab closed during the wait.
        case tabClosed
        /// A confirm or prompt paused the page (its own, or one sharing its process); the wait stopped at once, as every
        /// call that needs the page does.
        case heldDialog(PageDialog)
        /// The caller's task was canceled (an MCP cancellation): the wait stopped and released what it held.
        case canceled
    }

    public var end: End
    public var elapsed: Duration
    /// Whether each part held at the last reading; nil for a part not asked for, or a text part never read.
    public var textFound: Bool?
    public var textGoneAbsent: Bool?
    public var urlMatched: Bool?
    /// The main frame's address and title at the end: page text. Nil once the tab closed.
    public var url: String?
    public var title: String?
    /// Frames whose text the last reading covered, the main frame included (0 when no text part was read), and frames
    /// with a window it did not reach (past the reader's bounds, or not answering): a lower bound.
    public var framesRead: Int
    public var framesOmitted: Int
    /// Why the page's text could not be read at the end, in Offstage's words; nil when it could, or no text part was asked.
    public var textReadFailure: String?
    /// For a condition that timed out on a hidden tab: the rendering the page is waiting on, which a hidden tab never does
    /// (ofs-od0); nil otherwise.
    public var renderingWait: RenderingWait?

    public init(end: End, elapsed: Duration, textFound: Bool? = nil, textGoneAbsent: Bool? = nil, urlMatched: Bool? = nil,
                url: String? = nil, title: String? = nil, framesRead: Int = 0, framesOmitted: Int = 0, textReadFailure: String? = nil,
                renderingWait: RenderingWait? = nil) {
        self.end = end
        self.elapsed = elapsed
        self.textFound = textFound
        self.textGoneAbsent = textGoneAbsent
        self.urlMatched = urlMatched
        self.url = url
        self.title = title
        self.framesRead = framesRead
        self.framesOmitted = framesOmitted
        self.textReadFailure = textReadFailure
        self.renderingWait = renderingWait
    }
}

/// The element that has the focus, as a press reply shows it (ofs-vhe.20). Every field is page text: a reply puts it in the
/// untrusted block only. Cleaned here to one line each: `role` a role token, `name` at most 80 characters, `tag` a tag name.
public struct FocusedElement: Sendable, Equatable {
    public let role: String
    public let name: String
    public let tag: String
    /// Where the element is when the focus went into a frame.
    public let frame: Frame

    /// Where a focused element is, as far as the reading followed the focus into frames (ofs-285.1).
    public enum Frame: Sendable, Equatable {
        /// In the main frame's own document.
        case mainFrame
        /// Inside a frame: the reading followed the focus through each focused frame element down to it.
        case inside
        /// A frame element whose own document has the focus on its page itself (its body), on no element.
        case framePage
        /// A frame element whose own document's focus could not be read (WebKit gave no handle to the frame, or the frame
        /// did not answer).
        case notFollowed
    }

    public init(role: String, name: String, tag: String, frame: Frame = .mainFrame) {
        self.role = Self.token(role, allowing: "-")
        self.name = Self.oneLine(name, limit: 80)
        self.tag = Self.token(tag, allowing: "-")
        self.frame = frame
    }

    /// The same element, placed `frame`.
    public func placed(_ frame: Frame) -> FocusedElement {
        FocusedElement(role: role, name: name, tag: tag, frame: frame)
    }

    private static func token(_ text: String, allowing extra: Character) -> String {
        let kept = text.lowercased().filter { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == extra }
        return kept.isEmpty ? "generic" : String(kept.prefix(40))
    }

    private static func oneLine(_ text: String, limit: Int) -> String {
        let cleaned = text.unicodeScalars.map { scalar -> String in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: " "
            default: String(scalar)
            }
        }.joined()
        let collapsed = cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return collapsed.count > limit ? String(collapsed.prefix(limit - 1)) + "…" : collapsed
    }
}
