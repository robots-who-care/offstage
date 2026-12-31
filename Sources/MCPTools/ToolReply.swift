import Foundation
import OffstageEngine

/// How an action reached the page: which input route delivered it.
///
/// The router (ofs-vhe.10; `nsevent` joins in M5) tries `spi`, then `nsevent`, then `js`. The route is part of every
/// action response so the agent, and the harness behind `--route`, can see which one ran, and the routes that failed
/// before it (`ToolReply.failedInputRoutes`) say why it was not the first.
public enum InputRoute: String, Sendable, CaseIterable {
    /// Trusted input through WebKit's interaction SPI.
    case spi
    /// Trusted input through an `NSEvent` sent to the page's own view.
    case nsevent
    /// Synthetic events from script. Pages can tell them from real input (`isTrusted` is false).
    case js
    /// A paste-style fill on the script route (ofs-vhe.11): WebKit's editing command run from Offstage's script. The page
    /// sees trusted `beforeinput` and `input` events, but no key or pointer event, and the focus moved by script.
    case jsEdit = "js-edit"

    /// What the response says, including a warning when the page can see the input is synthetic.
    var responseText: String {
        switch self {
        case .spi, .nsevent: rawValue
        case .js: "js (script events; the page sees them as untrusted input)"
        case .jsEdit: "js-edit (WebKit's editing command from script; the page sees trusted input events but no key or pointer events)"
        }
    }
}

/// What a page said, as opposed to what Offstage says about it. Everything here comes from the
/// web, so the response contract wraps it in the untrusted marker.
public struct PageContent: Sendable, Equatable {
    /// The page's final URL, after redirects.
    public var url: String?
    public var title: String?
    /// Text read or returned from the page (`read`, `evaluate`, `fetch`). Long bodies are spilled.
    public var body: String?

    public init(url: String? = nil, title: String? = nil, body: String? = nil) {
        self.url = url
        self.title = title
        self.body = body
    }
}

/// A text the response contract always saves to a file (`ToolReply.attachment`). It is page content:
/// the contract redacts it before writing, and the reply names the file and its size.
public struct ReplyAttachment: Sendable, Equatable {
    /// The whole text, as the file holds it.
    public var text: String
    /// Names the file: `<label>-<milliseconds>-<random>.txt` in the session's spill folder.
    public var label: String
    /// What the file holds, for the reply's lines ("the full snapshot").
    public var contents: String
    /// What one line of the inline body is, plural, for the line that says the body was cut
    /// ("interactive elements in view").
    public var inlineItems: String
    /// When set, the contract ends the inline body with the attachment's first this many characters (Unicode scalars), cut
    /// from the text after redaction, so a secret cut in two by the preview's end is still replaced (the fetch tool's body
    /// preview, ofs-5uz.9). Nil: no preview.
    public var previewLength: Int?

    public init(text: String, label: String, contents: String, inlineItems: String, previewLength: Int? = nil) {
        self.text = text
        self.label = label
        self.contents = contents
        self.inlineItems = inlineItems
        self.previewLength = previewLength
    }
}

/// An image the response contract always saves to a file and never puts in the reply (`ToolReply.image`, the screenshot
/// tool, ofs-5uz.11): no base64, no image content block. The reply names the file, its size in pixels and its size in bytes.
/// Its bytes are never logged and never redacted (there is no text in them to redact); the fill lock is what keeps a
/// secret's page out of a screenshot.
public struct ReplyImage: Sendable, Equatable {
    /// The encoded image, as the file holds it.
    public var data: Data
    /// Names the file: `<label>-<milliseconds>-<random>.<fileExtension>` in the session's spill folder.
    public var label: String
    /// What the file holds, for the reply's lines ("the screenshot").
    public var contents: String
    public var fileExtension: String
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// What the reply's `size:` line says before the byte count, for a file whose size is not in pixels (the PDF: "1280x3400
    /// points, 1 page"). Nil: `<width>x<height> pixels`.
    public var sizeText: String?

    public init(data: Data, label: String, contents: String, fileExtension: String, pixelWidth: Int, pixelHeight: Int,
                sizeText: String? = nil) {
        self.sizeText = sizeText
        self.data = data
        self.label = label
        self.contents = contents
        self.fileExtension = fileExtension
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// What one tool wants to say. Tools return this, never a raw `CallTool.Result`, so every
/// response goes through `ResponseContract`: redaction, the untrusted marker and the spill rule.
public struct ToolReply: Sendable, Equatable {
    /// One line in Offstage's own voice: what happened, or why it did not.
    public var outcome: String
    public var isError: Bool
    /// Whether the page's content changed because of the action. Nil for tools that are not actions.
    public var pageChanged: Bool?
    /// The route that delivered the input. Nil when the tool sent no input.
    public var inputRoute: InputRoute?
    /// The routes that could not do the action before `inputRoute` did, with why (ofs-vhe.10): the input line names them,
    /// so the agent knows its click arrived as untrusted script events because the trusted route failed. Set both with
    /// `withInput(from:)`.
    public var failedInputRoutes: [RouteFailure]
    public var page: PageContent?
    /// What the session's pages did that the agent must hear (open dialogs, accepted alerts,
    /// refused permissions; ofs-vhe.17), after the outcome. Their page text goes in the untrusted block.
    public var notices: [ReplyNotice]
    /// Offstage's own lines about the result, after the outcome and before the notices (counts, what
    /// was left out). Never page text.
    public var details: [String]
    /// A full text saved to the session's spill folder on every call, whatever its size (the read
    /// snapshot's full snapshot, ofs-vhe.6). With it the inline body is never spilled: it is cut at
    /// whole lines so the whole reply stays within the limit.
    public var attachment: ReplyAttachment?
    /// What the session's pages wrote to the clipboard, kept off the system clipboard (ofs-vhe.32). The contract says
    /// so in Offstage's lines, puts the text in the untrusted block (redacted, spilled when long) and other types by name
    /// and size only.
    public var clipboard: ReplyClipboard
    /// An image saved to the session's spill folder, named in the reply and never inside it (the screenshot, ofs-5uz.11).
    /// When it cannot be saved the reply becomes an error that says so.
    public var image: ReplyImage?

    public init(
        outcome: String, isError: Bool = false, pageChanged: Bool? = nil,
        inputRoute: InputRoute? = nil, failedInputRoutes: [RouteFailure] = [], page: PageContent? = nil, notices: [ReplyNotice] = [],
        details: [String] = [], attachment: ReplyAttachment? = nil, clipboard: ReplyClipboard = ReplyClipboard(),
        image: ReplyImage? = nil
    ) {
        self.outcome = outcome
        self.isError = isError
        self.pageChanged = pageChanged
        self.inputRoute = inputRoute
        self.failedInputRoutes = failedInputRoutes
        self.page = page
        self.notices = notices
        self.details = details
        self.attachment = attachment
        self.clipboard = clipboard
        self.image = image
    }

    /// An action (click, fill, press, navigate, wait): outcome line, final URL, title, whether the
    /// page changed, and the input route used.
    public static func action(
        _ outcome: String, url: String?, title: String?, pageChanged: Bool, input: InputRoute? = nil
    ) -> ToolReply {
        ToolReply(
            outcome: outcome, pageChanged: pageChanged, inputRoute: input,
            page: PageContent(url: url, title: title))
    }

    /// A read: the outcome line, where the page is, and its text.
    public static func content(_ outcome: String, url: String?, title: String?, body: String) -> ToolReply {
        ToolReply(outcome: outcome, page: PageContent(url: url, title: title, body: body))
    }

    /// A plain statement from Offstage with nothing from the web in it.
    public static func note(_ outcome: String) -> ToolReply {
        ToolReply(outcome: outcome)
    }

    /// A failure the agent can act on.
    public static func failure(_ message: String) -> ToolReply {
        ToolReply(outcome: message, isError: true)
    }
}

/// The clipboard writes one reply reports (ofs-vhe.32): those of the action, then those held for the session's next
/// reply (`PageNotices.clipboardWrites`), and the counts of writes withheld or dropped.
public struct ReplyClipboard: Sendable, Equatable {
    public var writes: [ClipboardWrite]
    /// Writes another session could also have made, so their content is not given.
    public var withheld: Int
    /// Writes past what one reply lists.
    public var dropped: Int

    public init(writes: [ClipboardWrite] = [], withheld: Int = 0, dropped: Int = 0) {
        self.writes = writes
        self.withheld = withheld
        self.dropped = dropped
    }

    public var isEmpty: Bool { writes.isEmpty && withheld == 0 && dropped == 0 }
}

extension ToolReply {
    /// The reply with the route an action outcome names and the routes that failed before it (ofs-vhe.9, ofs-vhe.10).
    /// Every action tool calls this with its outcome, a secret fill's included (its fixed summary says nothing of the
    /// route): the input line is the only place the reply says the page saw untrusted script events.
    public func withInput(from outcome: ActionOutcome) -> ToolReply {
        var reply = self
        reply.inputRoute = InputRoute(of: outcome)
        reply.failedInputRoutes = outcome.failedRoutes
        return reply
    }

    /// The input line's text after the route (ofs-vhe.10): `; spi failed first: <why>`, then `; then nsevent failed: <why>`
    /// for each later one. Empty when the first route did it.
    var failedInputRoutesText: String {
        failedInputRoutes.enumerated().map { index, failure in
            let route = InputRoute(failure.route).rawValue
            return index == 0 ? "; \(route) failed first: \(failure.reasonText)" : "; then \(route) failed: \(failure.reasonText)"
        }.joined()
    }

    /// The reply with the clipboard writes an action made (`ActionOutcome.clipboardWrites`). Every action tool calls this
    /// with its outcome before `withPageNotices` (the click tool, ofs-vhe.18, and ofs-vhe.19-20): nothing else reports
    /// them, and the page believes its write succeeded.
    public func withClipboardWrites(from outcome: ActionOutcome) -> ToolReply {
        guard !outcome.clipboardWrites.isEmpty else { return self }
        var reply = self
        reply.clipboard.writes += outcome.clipboardWrites
        return reply
    }
}
