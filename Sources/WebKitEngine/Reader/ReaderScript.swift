import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The first-party reader script (ofs-vhe.1): `Reader/offstage-reader.js`, compiled into this module by
/// `ReaderScriptPlugin`. It runs in Offstage's private content world (`WebViewFactory.agentWorld`), fills the names
/// WebKit's text extraction leaves out, gives widgets with no uid a script ref, finds points for refs and is the script
/// half of the uid join (`ReaderJoin`). docs/architecture.md, "Reader script", lists its API.
///
/// Installation (ofs-vhe.2): `WebViewFactory` adds `userScript()` to every configuration, a popup's included, so the
/// script is in every frame from document start. Frames the user script misses (docs/architecture.md, "Reader world
/// and frames", has the measured table) get it lazily: every `call` checks the frame's world for this version and
/// installs the script first when it is missing or another version is there.
@MainActor
enum ReaderScript {
    /// The script's `VERSION`. A test checks that the two agree.
    static let version = 13

    /// The object the script installs on its world's global object.
    static let globalName = "offstageReader"

    /// A local of every `body(returning:)`: true when this version was already installed before the call, false when
    /// the call installed it. The expression may read it.
    static let wasPresentName = "offstageReaderWasPresent"

    /// The message of the error `call` throws when `documentId` no longer matches the frame's document.
    static let staleDocumentMessage = "offstage-reader: the frame holds another document"

    /// The `scriptFailed` message for a call into a frame WebKit no longer has (`WKError.javaScriptInvalidFrameTarget`):
    /// its element left the page, or the main frame navigated away from it.
    nonisolated static let frameGoneMessage = "offstage-reader: the frame is gone"

    /// The whole script: one expression statement that installs the API once per document and evaluates to the
    /// version, so it works both as a user script and inside a `callAsyncJavaScript` body.
    static var source: String { ReaderScriptSource.text }

    /// The script as a document-start user script for every frame of `world` (the agent world by default).
    static func userScript(in world: WKContentWorld = WebViewFactory.agentWorld) -> WKUserScript {
        WKUserScript(source: ScriptSourceTap.sent(source), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }

    /// A `callAsyncJavaScript` body that installs the script in the frame's world unless this version is already
    /// there, then returns `expression`, which may use `offstageReader`, `offstageReaderWasPresent` and the call's
    /// arguments. With `documentId`, the body first throws `staleDocumentMessage` unless the frame's document is that
    /// one (a frame that navigated, or was restored from the back-forward cache, has a new id).
    static func body(returning expression: String, documentId: String? = nil) -> String {
        var lines = [
            "const \(wasPresentName) = !!globalThis.\(globalName) && globalThis.\(globalName).version === \(version);",
            "if (!\(wasPresentName)) {",
            source,
            "}",
        ]
        if let documentId {
            // Document ids are [0-9a-z]+; anything else can match no document.
            let literal = documentId.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? documentId : "-"
            lines.append("if (\(globalName).documentId !== '\(literal)') throw new Error('\(staleDocumentMessage)');")
        }
        // Parenthesized, so a comma expression is one value, as it was after `return`.
        lines.append("const \(replyName) = (\(expression));")
        lines.append(pageHideRace)
        return lines.joined(separator: "\n")
    }

    /// The local that holds the expression's value in `body(returning:)`.
    static let replyName = "offstageReaderReply"

    /// The key of the reply a call gets when its frame's document went away while the expression's promise was pending.
    nonisolated static let pageHiddenKey = "offstageReaderPageHidden"

    /// The argument that holds the call's page-hidden token: the value `pageHiddenKey` carries in that reply, 128 random
    /// bits made per call (`call`), so no value an expression returns can be taken for it.
    static let pageHiddenTokenName = "offstageReaderPageHiddenToken"

    /// The end of every body (ofs-zrb): a value is returned as it is; a promise (the stable check's samples, text entry's
    /// two turns: each settled by the frame's own timers) is raced against the frame's `pagehide`, which settles it with
    /// `{offstageReaderPageHidden: <the call's token>}`. A page that loads another document stops the old one's timers,
    /// and WebKit kept such a call open, and the page's process in the foreground, past the 26 s watched
    /// (`EvaluateMeasureTests` (o)), so it would not end by itself. `pagehide` fires as the document leaves, into the
    /// back-forward cache too. The page cannot remove these listeners (it has no reference to them) and a `pagehide` it
    /// dispatches is not trusted, so it is ignored.
    ///
    /// Only a promise of the frame's world is raced (`instanceof Promise`: reader calls run in Offstage's world, whose
    /// `Promise` the page cannot replace). Any other value, a thenable included, is returned as before the race existed:
    /// the async function's return adopts a thenable as `return expression` did.
    static let pageHideRace = """
        if (!(\(replyName) instanceof Promise)) return \(replyName);
        return await new Promise((resolve, reject) => {
          const hidden = event => {
            if (!event.isTrusted) return;
            removeEventListener('pagehide', hidden);
            resolve({ \(pageHiddenKey): \(pageHiddenTokenName) });
          };
          addEventListener('pagehide', hidden);
          \(replyName).then(value => { removeEventListener('pagehide', hidden); resolve(value); },
                            error => { removeEventListener('pagehide', hidden); reject(error); });
        });
        """

    /// Runs `expression` (see `body(returning:)`) in `frame` (nil: the main frame) of `world`.
    static func call(_ expression: String, arguments: [String: Any] = [:], in webView: WKWebView,
                     frame: WKFrameInfo? = nil, world: WKContentWorld = WebViewFactory.agentWorld, documentId: String? = nil,
                     timeout: Duration = .seconds(10)) async throws(EngineError) -> Any? {
        let outcome: ScriptOutcome
        let pageHiddenToken = newPageHiddenToken()
        var arguments = arguments
        arguments[pageHiddenTokenName] = pageHiddenToken
        do {
            outcome = try await awaitCallback("reader script", timeout: timeout) { [arguments] done in
                webView.callAsyncJavaScript(ScriptSourceTap.sent(body(returning: expression, documentId: documentId)), arguments: arguments,
                                            in: frame, in: world) { result in
                    MainActor.assumeIsolated { done(ScriptOutcome(result)) }
                }
            }
        } catch {
            throw EngineError(error)
        }
        return try outcome.value(pageHiddenToken: pageHiddenToken, features: SPIFeatures.of(webView))
    }

    /// A fresh page-hidden token for one call: 128 random bits, as hex.
    private static func newPageHiddenToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<2).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
    }
}

/// A script result carried across the completion-handler boundary; only touched on the main actor.
private struct ScriptOutcome: @unchecked Sendable {
    let result: Result<Any, any Error>

    init(_ result: Result<Any, any Error>) { self.result = result }

    @MainActor
    func value(pageHiddenToken: String, features: SPIFeatures) throws(EngineError) -> Any? {
        switch result {
        case .success(let value):
            // The frame's document went away while a promise was pending (`ReaderScript.pageHideRace`): another document.
            // Only this call's token counts, so no value the expression returns is read as one.
            if let object = value as? [String: Any], object.count == 1, object[ReaderScript.pageHiddenKey] as? String == pageHiddenToken {
                throw .scriptFailed(ReaderScript.staleDocumentMessage)
            }
            return value is NSNull ? nil : value
        case .failure(let error):
            if PageCrashLog.isTermination(error) { throw .scriptFailed(PageCrashLog.inFlightMessage) }
            let nsError = error as NSError
            if nsError.domain == WKErrorDomain, nsError.code == WKError.Code.javaScriptInvalidFrameTarget.rawValue {
                throw .scriptFailed(ReaderScript.frameGoneMessage)
            }
            let message = SPIScriptErrors.exceptionMessage(of: error, features: features) ?? error.localizedDescription
            throw .scriptFailed(message)
        }
    }
}
