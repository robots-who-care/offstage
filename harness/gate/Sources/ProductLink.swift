import AppKit
import Foundation

/// The app's product link, as the dylib receives it (`offstage_gate_run_with_product`, BundleEntry.swift): an
/// Objective-C block that takes one JSON request and answers with one JSON reply, both on the main thread. The app side
/// is `Sources/Offstage/DevGateProduct.swift`, which runs each request on the app's own `WebKitEngine` (a run-owned
/// instance, pinned to the SPI input route). The standalone binary never has one, so product cells run only inside the
/// app (`harness/gate.zsh --target app`).
typealias ProductCall = @convention(block) (NSString, @escaping @convention(block) (NSString) -> Void) -> Void

@MainActor
final class ProductLink {
    private let call: ProductCall
    /// Every exchange of the run, op and milliseconds, for the raw results.
    private(set) var exchanges = 0

    init(call: @escaping ProductCall) {
        self.call = call
    }

    /// Sends one request and returns the reply object. A request the product did not answer within `timeout`
    /// comes back as `{"error": ..., "errorKind": "gateTimeout"}`; so does a reply that is not a JSON object.
    func send(_ request: [String: Any], timeout: TimeInterval = 30) async -> [String: Any] {
        exchanges += 1
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let text = String(data: data, encoding: .utf8) else {
            return ["error": "the gate could not encode the request", "errorKind": "gateRequest"]
        }
        let call = self.call
        let reply: String? = await awaitCallback(timeout: timeout) { (done: @escaping (String) -> Void) in
            call(text as NSString) { answer in done(answer as String) }
        }
        guard let reply else {
            return ["error": "the product did not answer \(request["op"] ?? "?") within \(Int(timeout)) s", "errorKind": "gateTimeout"]
        }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any] else {
            return ["error": "the product's reply is not a JSON object", "errorKind": "gateReply"]
        }
        return object
    }
}
