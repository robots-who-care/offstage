import Foundation
import JavaScriptCore
import OffstageEngine
import WebKit

/// The agent's script as `evaluate` runs it (ofs-5uz.7).
///
/// The body runs inside a wrapper that turns an exception into data, because WebKit's public error for one says only
/// "A JavaScript exception occurred": the message and the place are in private error keys. The wrapper catches what the
/// body throws and returns its name, message and place with the status, and finds which line of the source the body
/// starts on from an error of its own made on that line, so the place it reports counts from the body's first line
/// however WebKit frames the function. A body that does not parse never runs, and WebKit says nothing more about it, so
/// JavaScriptCore (public, the same parser) is asked what is wrong with it then.
///
/// Every step works in the page world as well: it uses syntax and the engine's own errors, never a global a page can
/// replace, and reads the thrown value inside a second guard, because a page can throw an object whose getters throw.
enum AgentScript {
    /// The first line of the source: an engine error made here (a property of null) gives the source line the body
    /// starts on, the column of its own property there and the source's URL; then the end (`runner`) and the try that
    /// wraps the body. The body follows on the same line, so its first line is this line.
    static let prefix = "const __offstageEvaluateAt = (() => { try { null.__offstageEvaluateProbe } catch (probe) { "
        + "return [+probe.line || 0, +probe.column || 0, `${probe.sourceURL}`] } return [0, 0, ''] })(); "
        + runner + " try { return await __offstageRun((async () => {"

    /// Closes the body on a line of its own (a trailing `//` comment in it cannot swallow this) and turns an exception
    /// into `[1, name, message, line, column, sourceURL, probeLine, probeColumn, probeSourceURL]`. A value that is not
    /// an object has no name: `name` is empty for it.
    static let suffix = """

        })()); } catch (error) { let facts = ['', '', 0, 0, '']; try { if (error !== null && (typeof error === 'object' \
        || typeof error === 'function')) { facts = [`${error.name}`, `${error.message}`, +error.line || 0, +error.column || 0, \
        `${error.sourceURL}`]; } else { facts = ['', `${error}`, 0, 0, '']; } } catch (_) {} \
        return [1, facts[0], facts[1], facts[2], facts[3], facts[4], __offstageEvaluateAt[0], __offstageEvaluateAt[1], \
        __offstageEvaluateAt[2]]; }
        """

    // MARK: The end of an abandoned call (ofs-zrb)

    /// The parameter that names the call in the world's registry of ends, and the one that holds the key its end needs.
    /// Offstage binds both with the agent's arguments (whose names may not start `__offstage`), fresh for every call.
    /// They are parameters of the wrapped function, so the agent's own body can read them and end its own call (or hand
    /// the key to page code that then can): only ever a timeout. The key is kept from the page, not from the agent.
    static let endIdName = "__offstageEndId"
    static let endKeyName = "__offstageEndKey"
    /// The global, in the call's world, that holds each open call's end weakly, by id.
    static let registryName = "__offstageEnds"

    /// `__offstageRun(body)`: what the wrapper awaits instead of the body's promise. It settles with `[0, value]` when the
    /// body returns, rejects with what the body throws, and settles with `[2]` when the call's end is called with the
    /// call's key (`endSource`, which Offstage runs once it gave up at its timeout). WebKit keeps a call open, and the
    /// page's process in the foreground, until the promise the wrapped function returns settles, so an end lets a page
    /// whose script awaits something that never settles be suspended again; the body itself goes on.
    ///
    /// How it keeps WebKit's detection of a discarded promise working (`discardedPromiseMessage`): the end and the
    /// resolver it calls are held strongly only by the continuation that waits on the body's promise (the inner arrow
    /// names `end`, so its scope keeps it), and the registry holds the end through a `WeakRef`. When nothing in the page
    /// can settle the body's promise any more, nothing reaches the end either, so WebKit's handlers become unreachable as
    /// before. The body's own closures cannot reach the resolver: it lives in this function's scope, which is not on the
    /// body's scope chain. No timer or listener is involved.
    ///
    /// The value path uses syntax only (an object's own `then`, `await`, array literals), as the rest of the wrapper does.
    /// The registry uses globals a page can replace (`window.__offstageEnds`, `Object.defineProperty`, `WeakRef`); each
    /// step is guarded, and a page that breaks one only makes the end fail, which leaves the call as it was before ends
    /// existed. The key never leaves the call's own scope until Offstage passes it to the end: page code that captures
    /// the end, or the registry, can call it, but `===` against a key it cannot know does nothing.
    static let runner = "const __offstageRun = (body) => (async () => await { then(settle, fail) { let ends = null; "
        + "const end = (key) => { if (key === \(endKeyName)) settle([2]); }; "
        + "try { ends = window.\(registryName); if (!ends) { ends = { __proto__: null }; "
        + "Object.defineProperty(window, '\(registryName)', { value: ends, configurable: true }); } "
        + "ends[\(endIdName)] = new WeakRef(end); } catch (_) { ends = null; } "
        + "(async () => { void end; try { settle([0, await body]); } catch (error) { fail(error); } "
        + "try { if (ends) delete ends[\(endIdName)]; } catch (_) {} })(); } })();"

    /// What Offstage runs in the call's world, in the main frame, once it gave up on the call at its timeout: finds the
    /// call's end by `id` and calls it with `key`. Returns whether it found an end to call (in the page's world the page
    /// can make that answer anything; it is only reported). Page code that captured the end earlier learns the key here
    /// at the earliest, when the call is being ended anyway.
    static let endSource = "try { const ends = window.\(registryName); if (!ends) return false; const ref = ends[id]; "
        + "delete ends[id]; const end = ref ? ref.deref() : undefined; if (typeof end !== 'function') return false; "
        + "end(key); return true; } catch (_) { return false; }"

    /// A fresh id and key for one call's end: 128 random bits each, as hex.
    static func newEndToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<2).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
    }

    /// Where JavaScriptCore puts the probe's column: at its property, as it does for every property of null or
    /// undefined (`b.missing` reports the column of `missing`). The probe's reported column minus this is what comes
    /// before the prefix on the line: WebKit's own framing of the function.
    static let probeColumnInPrefix: Int = {
        let probe = "null.__offstageEvaluateProbe"
        guard let range = prefix.range(of: probe) else { return 0 }
        return prefix[..<range.lowerBound].utf16.count + "null.".utf16.count
    }()

    /// What `callAsyncJavaScript` runs for `body`.
    static func wrapped(_ body: String) -> String {
        prefix + body + suffix
    }

    // MARK: Arguments

    /// Argument names must be plain JavaScript identifiers (ASCII here): WebKit binds them as the function's
    /// parameters. Reserved words and the wrapper's own `__offstage` names are refused.
    static func validate(argumentNames names: some Sequence<String>) throws(EngineError) {
        for name in names {
            guard isIdentifier(name) else {
                throw .invalidRequest("argument name \"\(String(name.prefix(40)))\" is not a plain JavaScript identifier (ASCII letters, digits, _ and $, not starting with a digit)")
            }
            guard !reservedWords.contains(name) else { throw .invalidRequest("argument name \"\(name)\" is a reserved word in JavaScript") }
            guard !name.hasPrefix("__offstage") else { throw .invalidRequest("argument names starting with __offstage are Offstage's own") }
        }
    }

    static func isIdentifier(_ name: String) -> Bool {
        guard (1...64).contains(name.count), let first = name.unicodeScalars.first, !("0"..."9").contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "$" }
    }

    static let reservedWords: Set<String> = [
        "arguments", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do",
        "else", "enum", "eval", "export", "extends", "false", "finally", "for", "function", "if", "implements", "import", "in",
        "instanceof", "interface", "let", "new", "null", "package", "private", "protected", "public", "return", "static",
        "super", "switch", "this", "throw", "true", "try", "typeof", "undefined", "var", "void", "while", "with", "yield",
    ]

    // MARK: Results

    /// The wrapper's reply as the script's value, or the exception it reports.
    static func outcome(of reply: Any?, body: String) -> Result<ScriptValue, EngineError> {
        guard let parts = reply as? [Any], let status = (parts.first as? NSNumber)?.intValue else {
            return .failure(.scriptFailed("the script ended outside its function, so its result could not be read; check its braces"))
        }
        switch status {
        case 0:
            return .success(ScriptValue(javaScriptResult: parts.count > 1 ? parts[1] : nil))
        case 2:
            // The call's end ran (ofs-zrb): Offstage runs it only after its own timeout, so this is a timeout whenever it
            // arrives, also when a stalled main thread lets it reach the caller before the timeout's own task.
            return .failure(.timedOut(operation: "script"))
        case 1 where parts.count >= 9:
            return .failure(.scriptException(exception(from: parts, body: body)))
        default:
            return .failure(.scriptFailed("the script ended outside its function, so its result could not be read; check its braces"))
        }
    }

    /// The thrown value's facts, with its place counted from the body's first line when the error came from the body.
    private static func exception(from parts: [Any], body: String) -> ScriptException {
        let name = parts[1] as? String ?? ""
        let message = parts[2] as? String ?? ""
        let line = (parts[3] as? NSNumber)?.intValue ?? 0
        let column = (parts[4] as? NSNumber)?.intValue ?? 0
        let source = parts[5] as? String ?? ""
        let probeLine = (parts[6] as? NSNumber)?.intValue ?? 0
        let probeColumn = (parts[7] as? NSNumber)?.intValue ?? 0
        let probeSource = parts[8] as? String ?? ""
        let framing = probeColumn > 0 ? probeColumn - probeColumnInPrefix : nil
        let place = bodyPlace(line: line, column: column, bodyLine: probeLine, framing: framing, fromBody: source == probeSource, body: body)
        // An object with no name property reads as "undefined" through the wrapper's template string.
        let named = !name.isEmpty && name != "undefined" && name != "null"
        return ScriptException(name: named ? name : nil, message: message, line: place?.line, column: place?.column, didRun: true)
    }

    /// A source position as a position in the body, or nil when it falls outside it (an error made in a page's own
    /// script, or a position the engine did not give). On the body's first line, WebKit's framing (`framing` columns,
    /// nil when unknown: no column then) and the wrapper's prefix come first.
    static func bodyPlace(line: Int, column: Int, bodyLine: Int, framing: Int?, fromBody: Bool, body: String) -> (line: Int, column: Int?)? {
        guard fromBody, line > 0, bodyLine > 0 else { return nil }
        let inBody = line - bodyLine + 1
        guard inBody >= 1, inBody <= lineCount(of: body) else { return nil }
        guard column > 0 else { return (inBody, nil) }
        if inBody > 1 { return (inBody, column) }
        guard let framing, framing >= 0 else { return (inBody, nil) }
        let shifted = column - framing - prefix.utf16.count
        return (inBody, shifted >= 1 ? shifted : nil)
    }

    private static func lineCount(of body: String) -> Int {
        body.reduce(into: 1) { count, character in if character.isNewline { count += 1 } }
    }

    // MARK: Failures

    /// The answer when WebKit ends the call because the promise the script awaited was garbage collected (ofs-5uz.23).
    ///
    /// WebKit waits on the promise the wrapped function returns through handlers of its own; once the page's collector
    /// has discarded them (nothing can settle the promise any more), WebKit completes the call with
    /// `javaScriptExceptionOccurred` and the private message "Completion handler for function call is no longer
    /// reachable", line 0, column 0, no source URL (the message is measured; how WebKit holds the handlers is from its
    /// source, not checked here). Measured on macOS 27.3 (`EvaluateMeasureTests`, hidden tabs, 30 s timeout):
    /// `await new Promise(() => {})` ended that way in every run, in both worlds, at the page process's next
    /// collection, 0.6 to 5.2 s into the call: the collections came about 1.1 s and 6.6 to 6.8 s after the load, 2.5 to
    /// 2.6 s after a wake from suspension, and during or up to 80 ms after the page allocated 4 million objects. The same promise held in a
    /// global stayed pending until the 30 s timeout, allocation or not, and promises a timer, a fetch or a global
    /// settled at 8 s returned at 8.0 s, from a suspended page too: a call in flight keeps the page's process in the
    /// foreground, so it is not suspended meanwhile. Such a call can never finish, so keeping it open until the timeout
    /// would only turn this answer into a timeout.
    static let discardedPromiseMessage = "the script was awaiting a promise that nothing can settle any more (nothing in the "
        + "page kept a way to resolve or reject it, as with await new Promise(() => {})), so it could never finish: the page's "
        + "garbage collector discarded the promise and WebKit ended the call, often seconds before the timeout. What the script did "
        + "before that await stays done. Await something that settles, such as a fetch, a timer (await new Promise(r => "
        + "setTimeout(r, 500))) or an event that resolves the promise, or return without waiting"

    /// Added in the page's world: WebKit attaches its handlers through the result's `then`, which there is the page's, and
    /// a page that replaced `Promise.prototype.then` with one that drops them ended even `return 1` this way (measured,
    /// 5.5 s, at the next collection); the isolated world returned 1.
    static let pageWorldThenNote = " (in the page's world, a page that replaced Promise.prototype.then makes every call end this "
        + "way; the isolated world is not affected)"

    /// The answer when the same end comes while the main frame is replacing its document: its commit count moved during
    /// the call, or a main-frame load it began has not committed yet (a collection can land between a navigation's start
    /// and its commit). Measured: a script that started a navigation and then awaited an unreferenced promise ended 0.26
    /// to 0.58 s in, after the new document's commit, in every run; one that navigated from a timer 300 ms in ended at
    /// 0.32 s. A promise held in the old document's global stayed pending until the timeout instead. A load that failed
    /// before the call ended left the document in place, and the call gets the discarded-promise answer.
    static let documentReplacedMessage = "the page started loading another document while the script was awaiting "
        + "something, and WebKit ended the call without a result: what the script was waiting for cannot settle any more. "
        + "What the script did before that stays done. Read the page to see where it is now"

    /// WebKit's private message (`SPIScriptErrors.exceptionMessage`) when it ends a call because its handlers on the
    /// result were collected, as measured in every such end: unreferenced promises in both worlds, the navigation cases
    /// and the page that replaced `then` (17 of 17, `EvaluateMeasureTests`).
    static let collectedHandlerMessage = "Completion handler for function call is no longer reachable"

    /// The answer for any other exception WebKit reports for a body that parses, with WebKit's message: one from outside
    /// the body, such as from the wrapper's own catch (out of memory there). Never seen. In the page's world the page's own
    /// code can throw it with any message, and an engine error is Offstage's words, never page text, so the message is
    /// quoted only for the isolated world (ofs-285.7).
    static func outsideExceptionMessage(_ webKitMessage: String, world: ScriptWorld) -> String {
        "the call ended with a JavaScript exception from outside the script's own code"
            + (world == .page ? "" : " (WebKit: \"\(webKitMessage.prefix(300))\")") + ", "
            + "so it returned no result, and the script may have run in part"
            + (world == .page ? "; in the page's world the page's own changes to built-in objects can cause this, and the isolated "
                + "world is not affected" : "")
    }

    /// What a WebKit failure of the wrapped script means. A body that does not parse comes back as an exception that
    /// the wrapper never saw: JavaScriptCore names it. A body that parses runs inside the wrapper, which returns
    /// everything it throws as data, so an exception WebKit reports for it came from outside the body. WebKit ending the
    /// call when its handlers on the result were collected says so in its private message (`webKitMessage`, read through
    /// `SPIScriptErrors.exceptionMessage`): that end gets `discardedPromiseMessage`, or `documentReplacedMessage` when
    /// the main frame was replacing its document (`documentChanged`). Any other message gets
    /// `outsideExceptionMessage`, never seen. Without the message (the feature unavailable, or WebKit gave none) the
    /// public signs (the error code and a body that parses) still give the discarded-promise answer, which is then also
    /// what an exception from the wrapper's own catch would get. A result WebKit cannot pass back means the script did
    /// finish.
    static func failure(_ error: any Error, body: String, argumentNames: [String], world: ScriptWorld,
                        documentChanged: Bool, webKitMessage: String?) -> EngineError {
        let nsError = error as NSError
        if PageCrashLog.isTermination(error) { return .scriptFailed(PageCrashLog.inFlightMessage) }
        if nsError.domain == WKError.errorDomain {
            switch WKError.Code(rawValue: nsError.code) {
            case .javaScriptExceptionOccurred?:
                if let syntax = syntaxError(in: body, argumentNames: argumentNames) { return .scriptException(syntax) }
                if let webKitMessage, webKitMessage != collectedHandlerMessage {
                    return .scriptFailed(outsideExceptionMessage(webKitMessage, world: world))
                }
                if documentChanged { return .scriptFailed(documentReplacedMessage) }
                return .scriptFailed(discardedPromiseMessage + (world == .page ? pageWorldThenNote : ""))
            case .javaScriptResultTypeIsUnsupported?:
                return .scriptFailed(unsupportedResultMessage)
            default:
                break
            }
        }
        return .scriptFailed(couldNotRunPrefix + "\(nsError.localizedDescription))")
    }

    /// The answer when the script finished but WebKit cannot pass its result back.
    static let unsupportedResultMessage = "the script finished, but its result cannot be passed back: return JSON values only "
        + "(strings, numbers, booleans, null, arrays and plain objects), such as an element's text rather than the element"

    /// Whether `failure`, what `failure(_:body:argumentNames:world:documentChanged:webKitMessage:)` made of WebKit's
    /// failure of a call, left the call without the script's own answer because the main frame was replacing its document
    /// (`documentChanged`), so a repeatable script may run again in the new one (ofs-5uz.4): `documentReplacedMessage`, and
    /// a call WebKit could not run in the page while the document changed, except a body that does not parse (it never ran,
    /// and would not parse again), a result WebKit cannot pass back (the script finished) and `outsideExceptionMessage`
    /// (a real exception that ended the call, and the script may have run in part). An exception the script threw comes
    /// back as the wrapper's answer, never as a failure, so it is never one.
    static func lostItsDocument(_ failure: EngineError, documentChanged: Bool) -> Bool {
        guard documentChanged, case .scriptFailed(let message) = failure else { return false }
        return message == documentReplacedMessage || message.hasPrefix(couldNotRunPrefix)
    }

    /// The opening of the answer for a call WebKit could not run in the page at all.
    private static let couldNotRunPrefix = "the script could not run in the page ("

    /// The syntax error in `body`, as WebKit would compile it (an async function with the arguments as parameters,
    /// around the wrapper), with its place counted from the body's first line; nil when it parses.
    static func syntaxError(in body: String, argumentNames: [String]) -> ScriptException? {
        let header = "(async function(\((argumentNames + [endIdName, endKeyName]).sorted().joined(separator: ", "))) {\n"
        let source = header + wrapped(body) + "\n})"
        guard let context = JSContext() else { return nil }
        let script = JSStringCreateWithCFString(source as CFString)
        defer { JSStringRelease(script) }
        var exception: JSValueRef?
        // Line numbers start at 1 on the header, so the body's first line is line 2.
        guard !JSCheckScriptSyntax(context.jsGlobalContextRef, script, nil, 1, &exception), let exception,
              let value = JSValue(jsValueRef: exception, in: context) else { return nil }
        let name = value.objectForKeyedSubscript("name")?.toString() ?? "SyntaxError"
        let message = value.objectForKeyedSubscript("message")?.toString() ?? ""
        let line = Int(value.objectForKeyedSubscript("line")?.toInt32() ?? 0)
        let column = Int(value.objectForKeyedSubscript("column")?.toInt32() ?? 0)
        // The header ends its line, so nothing of WebKit's comes before the prefix here.
        let place = bodyPlace(line: line, column: column, bodyLine: 2, framing: 0, fromBody: true, body: body)
        return ScriptException(name: name, message: message, line: place?.line, column: place?.column, didRun: false)
    }
}

extension ScriptWorld {
    /// The content world WebKit runs the agent's script in: never `WebViewFactory.agentWorld`.
    @MainActor
    var contentWorld: WKContentWorld {
        switch self {
        case .page: .page
        case .isolated: WebViewFactory.evaluateWorld
        }
    }
}
