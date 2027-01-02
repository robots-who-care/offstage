import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The console tool's capture (ofs-5uz.30; docs/architecture.md, "The console tool").
///
/// A page's `console.log` runs in the page's own JavaScript world, which Offstage's private worlds cannot reach, and the
/// public WebKit API has no console delegate (the private one is not declared in `OffstageSPI.h`), so the capture is a
/// user script in the page world, added at document start to the main frame of every tab, popups included. It:
/// - wraps `console.log`, `info`, `warn`, `error`, `debug` and `assert` in a `Proxy` over the original, so the page's
///   own `console` still prints as before, the function keeps its name, its length and its native `toString`, and the
///   call is passed through untouched (same `this`, same arguments, same return value);
/// - listens, without canceling anything, for the window's `error` and `unhandledrejection` events;
/// - keeps the newest `ConsoleRead.bufferSize` entries in a closure, each with its level, text (cut at
///   `ConsoleMessage.maximumTextLength`), and the script address, line and column of the call, taken from an error made
///   in the call's own stack (the capture's own frames, which WebKit names `user-script:<id>`, are skipped).
///
/// Reading is a pull: Offstage calls a function the script defines on the window as a non-writable, non-configurable,
/// non-enumerable property whose name is random for the process, so a page does not stumble on it, and it only returns
/// what the page itself logged since a number the caller gives. Nothing is pushed out of the page, so no message handler
/// exists (`window.webkit` stays as WebKit leaves it) and the page can observe no traffic. The cursor is on the Swift
/// side (`WebKitTab.consoleCursor`): the document's id and the last entry number returned. A document the script has not
/// seen (another id) is read from its first entry and reported as changed.
///
/// What it does not capture: messages of subframes; `console.table`, `dir`, `trace` and the others; resource load
/// failures (the 404 of an image), which the page's console shows but no script can see; messages from before the
/// script ran (none: it runs at document start); and a document that was replaced before it was read (its buffer goes
/// with it).
enum ConsoleCapture {
    /// A console read that ended with a JavaScript exception. The message is left out: the page's own code can set it.
    static let readFailedMessage = "the console read ended with a JavaScript exception in the page; its message is left out, "
        + "since the page's own code can set it"
    /// The window property the read function is on, random per process.
    static let propertyName: String = {
        var generator = SystemRandomNumberGenerator()
        return "__offstageConsole" + String(format: "%016llx", generator.next() as UInt64)
    }()

    static let source: String = """
        (() => {
          'use strict';
          const NAME = '\(propertyName)';
          try { if (Object.getOwnPropertyDescriptor(window, NAME)) return; } catch (_) { return; }
          const MAX = \(ConsoleRead.bufferSize), MAX_TEXT = \(ConsoleMessage.maximumTextLength);
          const stringify = JSON.stringify, objectToString = Object.prototype.toString, ErrorType = Error;
          const strSlice = String.prototype.slice, strIndexOf = String.prototype.indexOf, strReplace = String.prototype.replace;
          const arrSlice = Array.prototype.slice, mathMax = Math.max, mathRandom = Math.random, dateNow = Date.now;
          const buffer = new Array(MAX);
          let count = 0;
          const doc = strSlice.call(mathRandom().toString(36), 2) + dateNow().toString(36);
          const clip = (text) => (text.length > MAX_TEXT ? strSlice.call(text, 0, MAX_TEXT) + '\\u2026' : text);
          const errorText = (error) => `${error.name}: ${error.message}`;
          const show = (value) => {
            try {
              switch (typeof value) {
                case 'string': return value;
                case 'undefined': return 'undefined';
                case 'function': return 'function ' + (value.name || '(anonymous)');
                case 'object': {
                  if (value === null) return 'null';
                  if (value instanceof ErrorType) return errorText(value);
                  const json = stringify(value);
                  return json === undefined ? objectToString.call(value) : json;
                }
                default: return String(value);
              }
            } catch (_) {
              try { return objectToString.call(value); } catch (__) { return '[unprintable]'; }
            }
          };
          const format = (args) => {
            let out = '';
            let next = 0;
            if (typeof args[0] === 'string' && args.length > 1 && strIndexOf.call(args[0], '%') >= 0) {
              next = 1;
              out = strReplace.call(args[0], /%([sdifoOjc%])/g, (match, code) => {
                if (code === '%') return '%';
                if (next >= args.length) return match;
                const value = args[next++];
                if (code === 'c') return '';
                if (code === 'd') return typeof value === 'object' || typeof value === 'symbol' ? 'NaN' : String(+value);
                if (code === 'i') return typeof value === 'object' || typeof value === 'symbol' ? 'NaN' : String(parseInt(value, 10));
                if (code === 'f') return typeof value === 'object' || typeof value === 'symbol' ? 'NaN' : String(parseFloat(value));
                return show(value);
              });
            } else if (args.length > 0) {
              out = show(args[0]);
              next = 1;
            }
            for (; next < args.length; next++) out += ' ' + show(args[next]);
            return out;
          };
          const where = (stack) => {
            try {
              if (typeof stack !== 'string') return null;
              const lines = stack.split('\\n');
              for (let i = 0; i < lines.length; i++) {
                const match = /^(?:[^@]*@)?(.*?):(\\d+):(\\d+)$/.exec(lines[i]);
                if (match && match[1] && strIndexOf.call(match[1], 'user-script:') !== 0) return [match[1], +match[2], +match[3]];
              }
            } catch (_) {}
            return null;
          };
          const record = (level, kind, text, place) => {
            count += 1;
            buffer[count % MAX] = { n: count, level, kind, text: clip(text), url: place ? place[0] : null,
              line: place ? place[1] : null, column: place ? place[2] : null };
          };
          const wrap = (name, level) => {
            try {
              const original = console[name];
              if (typeof original !== 'function') return;
              console[name] = new Proxy(original, {
                apply(target, self, args) {
                  try { record(level, 'console', format(args), where(new ErrorType().stack)); } catch (_) {}
                  return Reflect.apply(target, self, args);
                },
              });
            } catch (_) {}
          };
          wrap('log', 'log');
          wrap('info', 'info');
          wrap('warn', 'warn');
          wrap('error', 'error');
          wrap('debug', 'debug');
          try {
            const original = console.assert;
            if (typeof original === 'function') {
              console.assert = new Proxy(original, {
                apply(target, self, args) {
                  try {
                    if (!args[0]) {
                      const rest = format(arrSlice.call(args, 1));
                      record('error', 'console', rest ? 'Assertion failed: ' + rest : 'Assertion failed', where(new ErrorType().stack));
                    }
                  } catch (_) {}
                  return Reflect.apply(target, self, args);
                },
              });
            }
          } catch (_) {}
          window.addEventListener('error', (event) => {
            try {
              if (event.target && event.target !== window) return;
              const error = event.error;
              const text = error instanceof ErrorType ? errorText(error) : (event.message ? String(event.message) : 'Script error.');
              record('error', 'uncaught', text, [event.filename || null, event.lineno || null, event.colno || null]);
            } catch (_) {}
          });
          window.addEventListener('unhandledrejection', (event) => {
            try {
              const reason = event.reason;
              const place = reason instanceof ErrorType ? where(reason.stack) : null;
              record('error', 'unhandled-rejection', show(reason), place);
            } catch (_) {}
          });
          const read = (after, seen) => {
            if (seen !== doc) after = 0;
            const first = mathMax(after + 1, count - MAX + 1, 1);
            const entries = [];
            for (let n = first; n <= count; n++) entries[entries.length] = buffer[n % MAX];
            return stringify({ doc, seen: seen === doc, dropped: mathMax(0, first - (after + 1)), entries });
          };
          Object.defineProperty(window, NAME, { value: read });
        })();
        """

    /// The script as a document-start user script for the main frame, in the page's own world.
    static func userScript() -> WKUserScript {
        WKUserScript(source: ScriptSourceTap.sent(source), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }

    /// What the read function returns, decoded.
    struct Reply: Decodable {
        struct Entry: Decodable {
            var n: Int
            var level: String
            var kind: String
            var text: String
            var url: String?
            var line: Int?
            var column: Int?
        }

        var doc: String
        var seen: Bool
        var dropped: Int
        var entries: [Entry]
    }
}

extension WebKitTab {
    /// The console entries after the cursor, or all of them (`ConsoleRange`), and the cursor moved to the last. Runs
    /// inside `WebKitSession.whileUnblocked`, like every call that needs the page.
    func readConsole(_ range: ConsoleRange, timeout: Duration) async throws(EngineError) -> ConsoleRead {
        let after: Int
        let seen: String
        switch (range, consoleCursor) {
        case (.sinceLastRead, let cursor?): (after, seen) = (cursor.last, cursor.document)
        default: (after, seen) = (0, consoleCursor?.document ?? "")
        }
        let outcome: ConsoleOutcome
        do {
            outcome = try await awaitCallback("console read", timeout: timeout) { [webView] (done: @escaping @Sendable (ConsoleOutcome) -> Void) in
                webView.callAsyncJavaScript(ScriptSourceTap.sent("return window[name](after, seen)"),
                                            arguments: ["name": ConsoleCapture.propertyName, "after": after, "seen": seen], in: nil,
                                            in: .page) { result in
                    MainActor.assumeIsolated { done(ConsoleOutcome(result)) }
                }
            }
        } catch {
            throw EngineError(error)
        }
        guard let text = try outcome.value() as? String else {
            throw .capabilityUnavailable("this page's console is not captured (its script is not installed in this document)")
        }
        guard let data = text.data(using: .utf8), let reply = try? JSONDecoder().decode(ConsoleCapture.Reply.self, from: data) else {
            throw .scriptFailed("the console capture returned something Offstage could not read")
        }
        let changed = consoleCursor != nil && consoleCursor?.document != reply.doc
        let messages = reply.entries.compactMap { entry -> ConsoleMessage? in
            guard let level = ConsoleLevel(rawValue: entry.level), let kind = ConsoleKind(rawValue: entry.kind) else { return nil }
            return ConsoleMessage(number: entry.n, level: level, kind: kind, text: LoneSurrogates.repaired(entry.text),
                                  source: entry.url.map(LoneSurrogates.repaired), line: entry.line, column: entry.column)
        }
        consoleCursor = (document: reply.doc, last: messages.last?.number ?? (reply.seen && range == .sinceLastRead ? after : 0))
        return ConsoleRead(messages: messages, dropped: reply.dropped, documentChanged: changed,
                           url: webView.url?.absoluteString, title: webView.title.map(LoneSurrogates.repaired))
    }
}

/// A script result across the completion-handler boundary; only touched on the main actor.
private struct ConsoleOutcome: @unchecked Sendable {
    let result: Result<Any, any Error>

    init(_ result: Result<Any, any Error>) { self.result = result }

    @MainActor
    func value() throws(EngineError) -> Any? {
        switch result {
        case .success(let value): return value is NSNull ? nil : value
        case .failure(let error):
            // The capture runs in the page's world, where the page's own code can throw with any message; an engine error is
            // Offstage's words, never page text, so an exception's message is not quoted (ofs-285.7). WebKit's own failures
            // keep the system's description.
            let nsError = error as NSError
            if nsError.domain == WKError.errorDomain, nsError.code == WKError.Code.javaScriptExceptionOccurred.rawValue {
                throw .scriptFailed(ConsoleCapture.readFailedMessage)
            }
            throw .scriptFailed(error.localizedDescription)
        }
    }
}
