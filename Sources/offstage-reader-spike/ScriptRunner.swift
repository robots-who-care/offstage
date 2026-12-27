import Foundation
import SPIGuard
import WebKit

/// A failure the spike records in its results instead of crashing.
enum SpikeError: Error, CustomStringConvertible {
    case script(String)
    case timedOut(String)
    case invalid(String)

    var description: String {
        switch self {
        case .script(let message): "script failed: \(message)"
        case .timedOut(let operation): "timed out: \(operation)"
        case .invalid(let message): message
        }
    }
}

/// What a script call returned. Every spike script returns either `JSON.stringify(...)` or a
/// `WKJSHandle`, so the reply crosses the completion handler as a Sendable value.
private enum ScriptReply: Sendable {
    case text(String)
    case handle(WKJSHandle)
    case other(String)
    case failure(String)
}

/// Runs function bodies through `callAsyncJavaScript` in one content world, under a timeout:
/// a suspended page or a navigated frame can leave the completion handler pending forever.
@MainActor
struct ScriptRunner {
    let webView: WKWebView

    /// Runs `body`, which must return `JSON.stringify(...)`, and decodes the JSON.
    func json(_ body: String, _ arguments: [String: Any] = [:], in world: WKContentWorld,
              timeout: Duration = .seconds(30)) async throws -> Any {
        let text = try await string(body, arguments, in: world, timeout: timeout)
        return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }

    /// Runs `body`, which must return a string.
    func string(_ body: String, _ arguments: [String: Any] = [:], in world: WKContentWorld,
                timeout: Duration = .seconds(30)) async throws -> String {
        switch try await run(body, arguments, world, timeout) {
        case .text(let text): return text
        case .handle: throw SpikeError.script("expected a string, got a WKJSHandle")
        case .other(let kind): throw SpikeError.script("expected a string, got \(kind)")
        case .failure(let message): throw SpikeError.script(message)
        }
    }

    /// Runs `body`, which returns `window.webkit.createJSHandle(...)` or null.
    func handle(_ body: String, _ arguments: [String: Any] = [:], in world: WKContentWorld,
                timeout: Duration = .seconds(30)) async throws -> WKJSHandle? {
        switch try await run(body, arguments, world, timeout) {
        case .handle(let handle): return handle
        case .text, .other: return nil
        case .failure(let message): throw SpikeError.script(message)
        }
    }

    private func run(_ body: String, _ arguments: [String: Any], _ world: WKContentWorld,
                     _ timeout: Duration) async throws -> ScriptReply {
        do {
            return try await awaitCallback("script", timeout: timeout) { done in
                webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: world) { result in
                    switch result {
                    case .success(let value as String): done(.text(value))
                    case .success(let value as WKJSHandle): done(.handle(value))
                    case .success(let value): done(.other(String(describing: type(of: value))))
                    case .failure(let error): done(.failure(Self.message(of: error)))
                    }
                }
            }
        } catch {
            throw SpikeError.timedOut("script, \(timeout)")
        }
    }

    /// The JavaScript exception message when WebKit gives one.
    private static func message(of error: Error) -> String {
        SPIScriptErrors.exceptionMessage(of: error) ?? error.localizedDescription
    }
}
