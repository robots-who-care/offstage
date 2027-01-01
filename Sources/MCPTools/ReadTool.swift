import Foundation
import OffstageEngine

/// The `read` tool. Text mode returns the page's visible
/// text, read by the engine from an isolated world, across frames where the engine supports it.
/// The response contract decides what is inline: a short page comes back whole, a long one as a
/// capped summary with the full text in the session's spill folder.
///
/// Markdown mode (ofs-5uz.5) is text mode's text and frame sections as Markdown, with link targets
/// written relative to the page's URL where that is shorter; the reply says so in one line, and
/// the same spill rule applies.
///
/// Snapshot mode (ofs-vhe.6, `SnapshotReply`) returns the title, the URL and the interactive
/// elements in view with their refs inline, and saves the full snapshot to the session's spill
/// folder on every call. The read is the one the engine resolves refs against from then on.
///
/// In every mode, a read during which the page loads another document is read again, once, in the new one, and the reply
/// says so first among its details (`readAgainLine`); a page that loads yet another during the second read fails the call
/// as one that kept navigating (`EngineError.pageKeptNavigating`, ofs-5uz.4).
///
/// On a hidden tab whose page waits on rendering a hidden tab never does (animation frames it asked for, animations held at
/// their start), the engine makes the tab live in place and reads it again when going live on demand is on (ofs-57v.15),
/// and the session's notices say so. Otherwise, or when the switch could not be made, the reply's last detail says so
/// (`RenderingWaitReply`, ofs-od0): what the page adds after them is not in the read.
public struct ReadTool: ToolRunning {
    /// How long a read may take when the call gives no `timeoutMs`.
    public static let defaultTimeout: Duration = .seconds(15)

    private let engine: any BrowserEngine
    private let tabs: any TabResolving

    public init(engine: any BrowserEngine, tabs: any TabResolving) {
        self.engine = engine
        self.tabs = tabs
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let arguments = ToolArguments(call.arguments)
        let mode = try Self.mode(from: arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: arguments.string("tab"))
        let reply: ToolReply
        do throws(EngineError) {
            switch mode {
            case .snapshot:
                let content = try await engine.read(tab.tab, as: .snapshot, timeout: Self.defaultTimeout)
                guard let snapshot = content.snapshot else { throw EngineError.capabilityUnavailable("this engine returned no snapshot") }
                reply = SnapshotReply.make(content, snapshot: snapshot).readAgain(content.readAgainAfterNavigation)
                    .withRenderingWait(content.renderingWait)
            case .markdown:
                let content = try await engine.read(tab.tab, as: .markdown, timeout: Self.defaultTimeout)
                var markdown = ToolReply.content(Self.sentence(for: content.body, as: "markdown"), url: content.url?.absoluteString,
                                                 title: content.title, body: content.body)
                if !content.body.isEmpty { markdown.details = [Self.linkTargetsLine] }
                reply = markdown.readAgain(content.readAgainAfterNavigation).withRenderingWait(content.renderingWait)
            case .text:
                let content = try await engine.read(tab.tab, as: .text, timeout: Self.defaultTimeout)
                reply = ToolReply.content(Self.sentence(for: content.body), url: content.url?.absoluteString,
                                          title: content.title, body: content.body).readAgain(content.readAgainAfterNavigation)
                    .withRenderingWait(content.renderingWait)
            }
        } catch {
            reply = .failure(EngineToolCall.message(for: error))
        }
        // Dialogs the page opened, alerts it showed and permissions it was refused (ofs-vhe.17).
        return await reply.withPageNotices(from: engine, for: tab)
    }

    static func mode(from arguments: ToolArguments) throws(EngineError) -> Mode {
        switch try arguments.string("mode") {
        case nil, "text": .text
        case "markdown": .markdown
        case "snapshot": .snapshot
        case let other?: throw .invalidRequest("mode must be text, markdown or snapshot, not \"\(other)\"")
        }
    }

    enum Mode { case text, markdown, snapshot }

    /// Offstage's own words; the page's text goes in the untrusted block.
    private static func sentence(for text: String, as mode: String = "text") -> String {
        text.isEmpty ? "Read the page as \(mode). The page has no visible text." : "Read the page as \(mode)."
    }

    /// The markdown reply's line about its link targets: relative ones resolve against the page's URL (the block's url
    /// line), or in a frame's section against the address after `--- frame`.
    public static let linkTargetsLine = "links: a relative target resolves against the url below; in a \"--- frame <url> ---\" section, against that frame's url"

    /// The line every mode's reply puts first among its details when the engine read the page a second time, because the
    /// page loaded another document during the first read (`PageContent.readAgainAfterNavigation`, ofs-5uz.4).
    public static let readAgainLine = "retried: the page loaded another document during the read, so it was read again in the new one"
}

private extension ToolReply {
    /// The reply with `ReadTool.readAgainLine` first among its details when `readAgain` is true.
    func readAgain(_ readAgain: Bool) -> ToolReply {
        guard readAgain else { return self }
        var reply = self
        reply.details.insert(ReadTool.readAgainLine, at: 0)
        return reply
    }
}
