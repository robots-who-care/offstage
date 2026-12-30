import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// Reads a page's visible text (`innerText`) from the main frame and from every iframe, in the agent's private
/// content world, which the page's scripts cannot see (ofs-faf.17). `readMarkdown` (Reader/ReaderMarkdown.swift,
/// ofs-5uz.5) reads the same frames as Markdown, labeled the same way.
///
/// Frames come from `ReaderFrames` (ofs-vhe.2): JS handles of each frame's window resolved to a `WKFrameInfo`, the
/// public route spike 9 found, which reaches cross-origin frames and frames in shadow roots. When that route yields
/// nothing for a frame, the frame is left out and the main text still returns: a frame is an extra, never a failure.
/// The bounds are `ReaderFrames`' (16 frames below the main one, 3 levels), so a page full of ads cannot stall a read.
@MainActor
struct FrameTextReader {
    /// A frame's innerText, less the text of editable content a secret was filled into (ofs-57v.5, the reader script's
    /// `offstageSecretFields.scrub`); an input's or text area's value is never in innerText.
    private static let textScript = """
        const text = document.body ? document.body.innerText : '';
        const held = globalThis.offstageSecretFields;
        return held && typeof held.scrub === 'function' ? held.scrub(text) : text;
        """

    let webView: WKWebView

    /// The main frame's text, then one labeled section per iframe that has text.
    func readText(timeout: Duration) async throws(EngineError) -> String {
        guard let mainText = try await run(Self.textScript, [:], in: nil, timeout: timeout) as? String else {
            throw .scriptFailed("innerText was not a string")
        }
        var sections = [mainText]
        let frames = (try? await ReaderFrames(webView: webView).enumerate(timeout: timeout))?.frames ?? []
        for frame in frames.compactMap(\.info) {
            guard let text = (try? await run(Self.textScript, [:], in: frame, timeout: timeout)) as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            sections.append("\(Self.frameHeader(frame.request.url?.absoluteString ?? "about:blank"))\n\(text)")
        }
        return sections.joined(separator: "\n\n")
    }

    /// The line that opens a frame's section, in text and markdown mode alike.
    static func frameHeader(_ url: String) -> String { "--- frame \(url) ---" }

    // MARK: Script

    private func run(_ body: String, _ arguments: [String: Any], in frame: WKFrameInfo?,
                     timeout: Duration) async throws(EngineError) -> Any? {
        let outcome: Boxed<Result<Any?, any Error>>
        do {
            outcome = try await awaitCallback("read script", timeout: timeout) { done in
                webView.callAsyncJavaScript(ScriptSourceTap.sent(body), arguments: arguments, in: frame, in: WebViewFactory.agentWorld) { result in
                    done(Boxed(result.map { Optional($0) }))
                }
            }
        } catch {
            throw EngineError(error)
        }
        do {
            return try outcome.value.get()
        } catch {
            throw .scriptFailed(error.localizedDescription)
        }
    }
}

/// Carries a value that is only touched on the main actor across a `Sendable` callback boundary.
private struct Boxed<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
