import Foundation
import WebKit

/// The result of running a script in the page.
enum ScriptOutcome {
    case value(Any?)
    case failure(String)
    case timedOut

    /// A JSON-safe form for the results file.
    var jsonValue: Any {
        switch self {
        case .value(let value): return value ?? NSNull()
        case .failure(let message): return ["error": message]
        case .timedOut: return ["error": "timed out"]
        }
    }
}

/// Calls the fixture's `window.__spike` helpers from native code.
///
/// Uses `callAsyncJavaScript` in the page world. Note that WebKit runs these
/// calls with a user gesture, which matters for the `js` input route.
@MainActor
struct PageProbe {
    let webView: WKWebView

    func run(_ body: String, arguments: [String: Any] = [:], timeout: TimeInterval = 4) async -> ScriptOutcome {
        let outcome = await awaitCallback(timeout: timeout) { (done: @escaping (ScriptOutcome) -> Void) in
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                switch result {
                case .success(let value): done(.value(value))
                case .failure(let error): done(.failure(error.localizedDescription))
                }
            }
        }
        return outcome ?? .timedOut
    }

    /// Center of an element in CSS pixels, top-left origin, or nil if the page did not answer.
    func center(of elementID: String) async -> CGPoint? {
        guard case .value(let value) = await run("return __spike.center(id)", arguments: ["id": elementID]),
              let point = value as? [String: Any],
              let x = point["x"] as? Double,
              let y = point["y"] as? Double else {
            return nil
        }
        return CGPoint(x: x, y: y)
    }

    func reset() async -> ScriptOutcome {
        await run("__spike.reset(); return true")
    }

    func report() async -> ScriptOutcome {
        await run("return __spike.report()")
    }

    /// Animation frames and timer ticks over `milliseconds`, to show rendering and throttling.
    func cadence(milliseconds: Int) async -> ScriptOutcome {
        await run("return await __spike.cadence(ms)", arguments: ["ms": milliseconds], timeout: 10)
    }
}
