import Credentials
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// Agent-owned passkeys in a page (ofs-0y0.18; docs/architecture.md, "Agent-owned passkeys"): Offstage answers the page's
/// `navigator.credentials.create` and `get` calls with a `publicKey` member itself, from a `PasskeyAuthenticator`, so
/// WebKit's own WebAuthn (which an app without Apple's browser entitlement cannot use) never sees them.
///
/// Three parts, installed on a web view's user content controller before its first load:
/// - the page-world half (`Passkeys/offstage-passkey-page.js`), in every frame from document start: it replaces the two
///   calls (and `PublicKeyCredential`'s availability checks) with Proxies that hand the request on and build the answer;
/// - the private half (`Passkeys/offstage-passkey-world.js`), in every frame of `world`: it takes the request through a
///   DOM event, describes the frame, and posts both to
/// - `PasskeyBridge`, the message handler, visible in `world` only. It takes the origin from the `WKFrameInfo` WebKit
///   gives with the message, never from the page, checks the frame and its ancestors, and asks the authenticator.
@MainActor
enum PasskeyShim {
    /// The content world of the private half and the message handler. Page scripts cannot see it, and neither can the
    /// agent's `evaluate` world or the reader's. It may create JS handles, for the ancestors' windows, and a page element
    /// named like a `document` member does not shadow it there.
    static let world: WKContentWorld = {
        let configuration = WKContentWorld.Configuration()
        configuration.jsHandleCreationEnabled = true
        configuration.legacyBuiltinOverridesEnabled = false
        return WKContentWorld(configuration: configuration)
    }()

    /// The message handler's name in `world`.
    static let handlerName = "offstagePasskeys"
    /// Ancestors a calling frame may have; a deeper frame is refused.
    static let maximumDepth = 8
    /// The largest request the private half forwards, in UTF-16 code units of its JSON.
    static let maximumRequestLength = 256 * 1024

    /// The DOM events the two halves share, random for the process so a page does not stumble on them.
    static let eventNames: (request: String, response: String, cancel: String) = {
        var generator = SystemRandomNumberGenerator()
        let stem = "offstage-passkey-" + String(format: "%016llx", generator.next() as UInt64)
        return (stem + "-request", stem + "-response", stem + "-cancel")
    }()

    /// WebKit's generic `NotAllowedError` message as a JSON string, for the refusals the two halves make themselves.
    static let notAllowedLiteral: String = {
        let data = (try? JSONSerialization.data(withJSONObject: PasskeyBridge.genericNotAllowedMessage, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }()

    static let pageSource: String = PasskeyPageScriptSource.text
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_REQUEST__", with: eventNames.request)
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_RESPONSE__", with: eventNames.response)
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_CANCEL__", with: eventNames.cancel)
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_NOT_ALLOWED__", with: notAllowedLiteral)

    static let worldSource: String = PasskeyWorldScriptSource.text
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_REQUEST__", with: eventNames.request)
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_RESPONSE__", with: eventNames.response)
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_CANCEL__", with: eventNames.cancel)
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_HANDLER__", with: handlerName)
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_MAX_DEPTH__", with: String(maximumDepth))
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_MAX_REQUEST__", with: String(maximumRequestLength))
        .replacingOccurrences(of: "__OFFSTAGE_PASSKEY_NOT_ALLOWED__", with: notAllowedLiteral)

    /// Installs the shim on `webView` for documents loaded from now on, answering from `authenticator`. A controller that
    /// has it already (a hosting switch's replacement view shares its predecessor's) is left as it is.
    static func install(on webView: WKWebView, authenticator: PasskeyAuthenticator) {
        let controller = webView.configuration.userContentController
        guard !isInstalled(on: controller) else { return }
        controller.addUserScript(WKUserScript(source: ScriptSourceTap.sent(worldSource), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
        controller.addUserScript(WKUserScript(source: ScriptSourceTap.sent(pageSource), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        controller.addScriptMessageHandler(PasskeyBridge(authenticator: authenticator), contentWorld: world, name: handlerName)
    }

    /// Whether `controller` carries the shim.
    static func isInstalled(on controller: WKUserContentController) -> Bool {
        controller.userScripts.contains { $0.source == worldSource }
    }
}
