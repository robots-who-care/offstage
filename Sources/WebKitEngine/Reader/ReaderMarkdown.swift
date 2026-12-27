import Foundation
import OffstageEngine
import WebKit

/// The read tool's markdown converter (`Reader/offstage-markdown.js`, embedded by ReaderScriptPlugin as `MarkdownSource`;
/// ofs-5uz.5, docs/architecture.md, "Read tool, markdown mode"). It runs in the agent world next to the reader script,
/// whose composed-tree helpers it uses, and is installed lazily by the first call into a frame's world, like the DOM
/// reader and the script input dispatcher. Public API and page script only: no SPI.
@MainActor
enum MarkdownScript {
    /// The script's `VERSION`. A test checks that the two agree.
    static let version = 1
    static let globalName = "offstageMarkdown"
    static var source: String { MarkdownSource.text }

    /// An expression for `ReaderScript.body(returning:)` (which installs the reader first): installs the converter in the
    /// frame's world unless this version is there, then evaluates `call` on it (`convert(base)`).
    static func expression(_ call: String) -> String {
        """
        (() => {
          if (!(globalThis.\(globalName) && globalThis.\(globalName).version === \(version))) {
        \(source)
          }
          return \(globalName).\(call);
        })()
        """
    }

    /// One frame's Markdown: `offstageMarkdown.convert(base, options)` in `frame` (nil: the main frame), relative link
    /// targets written against `base` (nil: every target absolute). `options` are the script's size trade-offs, which
    /// only the corpus measurement sets; the read tool leaves them at their defaults.
    static func convert(in webView: WKWebView, frame: WKFrameInfo?, base: String?, options: [String: Any] = [:],
                        timeout: Duration) async throws(EngineError) -> String {
        let value = try await ReaderScript.call(expression("convert(base, options)"), arguments: ["base": base ?? NSNull(), "options": options],
                                                in: webView, frame: frame, timeout: timeout)
        guard let reply = value as? [String: Any], let markdown = reply["markdown"] as? String else {
            throw .scriptFailed("the markdown converter returned no text")
        }
        return markdown
    }
}

extension FrameTextReader {
    /// The page as Markdown: the main frame's, then one section per iframe with text, labeled and ordered as `readText`
    /// labels and orders them (`--- frame <url> ---`). Links in the main frame are written against `base` (the page's URL,
    /// which the reply gives); a frame's against the URL its label names, when that is one a relative target can resolve
    /// against, else in full.
    func readMarkdown(base: URL?, options: [String: Any] = [:], timeout: Duration) async throws(EngineError) -> String {
        let main = try await MarkdownScript.convert(in: webView, frame: nil, base: base?.absoluteString, options: options, timeout: timeout)
        var sections = [main]
        let frames = (try? await ReaderFrames(webView: webView).enumerate(timeout: timeout))?.frames ?? []
        for frame in frames.compactMap(\.info) {
            let label = frame.request.url?.absoluteString ?? "about:blank"
            guard let markdown = try? await MarkdownScript.convert(in: webView, frame: frame, base: label, options: options, timeout: timeout),
                  !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            sections.append("\(Self.frameHeader(label))\n\(markdown)")
        }
        return sections.joined(separator: "\n\n")
    }
}
