import Credentials
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The shim's message handler (ofs-0y0.18), in `PasskeyShim.world` only: answers each request the private half posts.
///
/// The caller is decided here, from WebKit's account of the message and never from the page:
/// 1. **Origin**: the posting frame's `WKFrameInfo.securityOrigin`. The private half's own reading of `self.origin` must
///    match it, so a sandboxed frame with an opaque origin is refused, as browsers refuse WebAuthn there, whether WebKit
///    reports it with no host or with its URL's origin (as `windowProxyFrame` does, spike 9). The frame must be a secure
///    context.
/// 2. **Ancestors**: for a subframe, each ancestor's frame comes from a JS handle to its window, resolved by WebKit
///    (`WKJSHandle.windowProxyFrame`); the last must be the main frame. The frame is same-origin with its ancestors when
///    every ancestor's `securityOrigin` equals its own and the private half could read every ancestor's origin.
/// 3. **Subframes** need the feature by Permissions Policy (`PasskeyFramePolicy`), read from each container's attributes
///    by a script of `PasskeyShim.world` in each ancestor: a same-origin frame has it unless an `allow` attribute takes it
///    away, a cross-origin frame only when every container delegates it. A cross-origin `create` also needs a user
///    activation, as WebAuthn requires. The client data then says `crossOrigin` and names the top-level origin.
/// 4. **The request**, page data, goes to the authenticator, which checks the relying party ID against the origin.
///
/// Every refusal answers the page with the `DOMException` a browser would give, and a message saying why.
@MainActor
final class PasskeyBridge: NSObject, WKScriptMessageHandlerWithReply {
    let authenticator: PasskeyAuthenticator
    /// Requests still waiting (on approval, later), by the private half's token, so a page's abort can cancel its own.
    private var inFlight: [String: Task<String, Never>] = [:]
    /// One container lookup in an ancestor at most.
    static let ancestorTimeout: Duration = .seconds(5)

    init(authenticator: PasskeyAuthenticator) {
        self.authenticator = authenticator
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String, let token = body["token"] as? String else {
            replyHandler(Self.json(Self.reply(.notAllowed("Offstage could not read the passkey request."))), nil)
            return
        }
        if kind == "cancel" {
            inFlight.removeValue(forKey: token)?.cancel()
            replyHandler(nil, nil)
            return
        }
        let frame = message.frameInfo
        let webView = message.webView
        let request = Request(kind: kind, options: body["options"] as? String, context: Context(body["context"]))
        let observer = Self.observer(token: token, reporter: webView.flatMap { SurfaceReports.reporter(for: $0) })
        let task = Task { @MainActor [authenticator] in
            Self.json(await Self.answer(request, frame: frame, webView: webView, authenticator: authenticator, observer: observer))
        }
        inFlight[token] = task
        Task { @MainActor in
            let reply = await task.value
            self.inFlight[token] = nil
            replyHandler(reply, nil)
        }
    }

    // MARK: The request

    /// What the private half posted, apart from the token.
    struct Request {
        var kind: String
        var options: String?
        var context: Context?
    }

    /// The private half's description of the calling frame.
    struct Context {
        struct Ancestor {
            var frame: WKJSHandle?
            var index: Int
            var sameOrigin: Bool
        }

        var origin: String
        var isSecure: Bool
        var hasActivation: Bool
        /// Parent first, the top last.
        var chain: [Ancestor]
        var truncated: Bool

        init?(_ value: Any?) {
            guard let fields = value as? [String: Any], let origin = fields["origin"] as? String else { return nil }
            self.origin = origin
            isSecure = fields["secure"] as? Bool ?? false
            hasActivation = fields["activation"] as? Bool ?? false
            truncated = fields["truncated"] as? Bool ?? true
            chain = (fields["chain"] as? [Any] ?? []).map { entry in
                let entry = entry as? [String: Any] ?? [:]
                return Ancestor(frame: entry["frame"] as? WKJSHandle, index: (entry["index"] as? NSNumber)?.intValue ?? -1,
                                sameOrigin: entry["same"] as? Bool ?? false)
            }
        }
    }

    /// The authenticator's progress as notices on the tab's session (ofs-5uz.34). The authenticator runs off the main actor,
    /// so each step goes to the main queue, which keeps their order.
    static func observer(token: String, reporter: SurfaceReports.Reporter?) -> PasskeyObserver? {
        guard let reporter else { return nil }
        let tab = reporter.tab
        return { progress in
            let step: PasskeyNotice
            switch progress {
            case .waiting(let kind, let site):
                step = PasskeyNotice(tab: tab, request: token, relyingPartyID: site, action: .init(kind), phase: .waiting)
            case .finished(let kind, let site, let outcome):
                step = PasskeyNotice(tab: tab, request: token, relyingPartyID: site, action: .init(kind),
                                     phase: .ended(PasskeyNotice.Result(rawValue: outcome.rawValue) ?? .failed))
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { reporter.report(step) } }
        }
    }

    static func answer(_ request: Request, frame: WKFrameInfo, webView: WKWebView?,
                       authenticator: PasskeyAuthenticator, observer: PasskeyObserver? = nil) async -> [String: Any] {
        do throws(PasskeyError) {
            let isCreate: Bool
            switch request.kind {
            case "create": isCreate = true
            case "get": isCreate = false
            default: throw .notAllowed("Offstage does not know the passkey request \"\(request.kind)\".")
            }
            let caller = try await caller(isCreate: isCreate, context: request.context, frame: frame, webView: webView)
            let options = try options(request.options)
            if isCreate {
                return reply(try await authenticator.register(PasskeyCreationOptions(json: options), caller: caller, observer: observer))
            }
            return reply(try await authenticator.authenticate(PasskeyRequestOptions(json: options), caller: caller, observer: observer))
        } catch {
            return reply(error)
        }
    }

    private static func options(_ text: String?) throws(PasskeyError) -> [String: Any] {
        guard let text, text.utf16.count <= PasskeyShim.maximumRequestLength,
              let options = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            throw .invalidOptions("The publicKey options could not be read.")
        }
        return options
    }

    // MARK: The caller

    /// The caller as WebKit names it: the frame's origin, whether it is cross-origin with an ancestor, the top's origin.
    static func caller(isCreate: Bool, context: Context?, frame: WKFrameInfo, webView: WKWebView?) async throws(PasskeyError) -> PasskeyCaller {
        guard let origin = CredentialOrigin(frame.securityOrigin) else {
            // A sandboxed frame without allow-same-origin reaches here: WebKit reports its opaque origin with no host.
            throw .notAllowed("The calling frame's origin is opaque or missing, so no passkey can be bound to it.")
        }
        guard let context else { throw .notAllowed("Offstage could not describe the calling frame.") }
        guard context.origin == PasskeyCaller.serialized(origin) else {
            throw .notAllowed("The calling frame's origin is opaque or not its address's (\(context.origin)); passkeys need a frame with its own origin.")
        }
        guard context.isSecure else { throw .notAllowed("The calling frame is not a secure context.") }
        if frame.isMainFrame {
            guard context.chain.isEmpty else { throw .notAllowed("The main frame reported ancestors.") }
            return PasskeyCaller(origin: origin)
        }
        guard !context.chain.isEmpty, !context.truncated, let webView else {
            throw .notAllowed("The calling frame's ancestors could not be confirmed.")
        }
        var ancestors: [(info: WKFrameInfo, origin: CredentialOrigin)] = []
        for entry in context.chain {
            guard let handle = entry.frame, let info = await ReaderFrames.frameInfo(for: handle), let ancestorOrigin = CredentialOrigin(info.securityOrigin) else {
                throw .notAllowed("The calling frame's ancestors could not be confirmed.")
            }
            ancestors.append((info, ancestorOrigin))
        }
        guard let top = ancestors.last, top.info.isMainFrame, !ancestors.dropLast().contains(where: { $0.info.isMainFrame }) else {
            throw .notAllowed("The calling frame's ancestors could not be confirmed.")
        }
        let sameOrigin = ancestors.allSatisfy { $0.origin == origin } && context.chain.allSatisfy(\.sameOrigin)

        // Every subframe is judged by the policy: a same-origin frame has the features by default ('self'), and a
        // container's allow attribute can still take them away.
        let feature = isCreate ? PasskeyFramePolicy.createFeature : PasskeyFramePolicy.getFeature
        var links: [PasskeyFramePolicy.Link] = []
        for (position, ancestor) in ancestors.enumerated() {
            let lookup = await container(in: ancestor.info, childIndex: context.chain[position].index, webView: webView)
            guard let lookup, lookup.parentOrigin == PasskeyCaller.serialized(ancestor.origin) else {
                throw .notAllowed("A frame above the calling frame has an opaque origin or did not answer.")
            }
            links.append(PasskeyFramePolicy.Link(parentOrigin: ancestor.origin, childOrigin: position == 0 ? origin : ancestors[position - 1].origin,
                                                 container: lookup.container))
        }
        guard PasskeyFramePolicy.isEnabled(feature, links: links.reversed()) else {
            if sameOrigin { throw .notAllowed("An iframe allow attribute above the calling frame disables \(feature) for it.") }
            throw .notAllowed("The calling frame is cross-origin with its ancestors and the page does not delegate \(feature) to it (an iframe allow attribute).")
        }
        guard !sameOrigin else { return PasskeyCaller(origin: origin, isCrossOrigin: false, topOrigin: top.origin) }
        if isCreate, !context.hasActivation {
            throw .notAllowed("A cross-origin frame may create a passkey only during a user activation.")
        }
        return PasskeyCaller(origin: origin, isCrossOrigin: true, topOrigin: top.origin)
    }

    /// The container of the parent's child frame number `childIndex` (in the parent's `frames`), and the parent's origin as
    /// its own document reads it; nil when the parent did not answer.
    private static func container(in parent: WKFrameInfo, childIndex: Int,
                                  webView: WKWebView) async -> (parentOrigin: String, container: PasskeyFramePolicy.Container?)? {
        let outcome: ContainerOutcome? = try? await awaitCallback("passkey frame container", timeout: ancestorTimeout) { done in
            webView.callAsyncJavaScript(ScriptSourceTap.sent(containerScript), arguments: ["index": childIndex], in: parent,
                                        in: PasskeyShim.world) { result in
                MainActor.assumeIsolated { done(ContainerOutcome(result)) }
            }
        }
        guard let fields = outcome?.fields, let parentOrigin = fields["own"] as? String else { return nil }
        guard fields["found"] as? Bool == true, let tag = fields["tag"] as? String else { return (parentOrigin, nil) }
        return (parentOrigin, PasskeyFramePolicy.Container(tag: tag, allow: fields["allow"] as? String, source: fields["src"] as? String ?? "",
                                                           hasSrcdoc: fields["srcdoc"] as? Bool ?? false, sandbox: fields["sandbox"] as? String))
    }

    /// Run in a parent frame, in `PasskeyShim.world`: finds the element whose window is the parent's frame number `index`.
    static let containerScript = """
        const own = String(self.origin);
        const child = Number.isInteger(index) && index >= 0 ? window[index] : undefined;
        if (!child) return { own, found: false };
        for (const element of document.querySelectorAll('iframe, frame, object')) {
          let content = null;
          try { content = element.contentWindow; } catch (_) {}
          if (content !== child) continue;
          const tag = element.localName;
          return {
            own, found: true, tag,
            allow: tag === 'iframe' ? element.getAttribute('allow') : null,
            src: String((tag === 'object' ? element.data : element.src) || ''),
            srcdoc: tag === 'iframe' && element.hasAttribute('srcdoc'),
            sandbox: tag === 'iframe' ? element.getAttribute('sandbox') : null,
          };
        }
        return { own, found: false };
        """

    // MARK: Replies

    /// A reply as the JSON text the private half reads: a reply crosses tasks, and text is `Sendable`.
    static func json(_ reply: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else {
            return #"{"ok":false,"name":"NotAllowedError","message":"Offstage could not write the passkey answer."}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func reply(_ error: PasskeyError) -> [String: Any] {
        ["ok": false, "name": error.errorName, "message": error.message]
    }

    static func reply(_ registration: PasskeyRegistration) -> [String: Any] {
        var extensions: [String: Any] = [:]
        if let residentKey = registration.credentialProperties { extensions["credProps"] = ["rk": residentKey] }
        return ["ok": true, "credential": [
            "kind": "create",
            "id": WebAuthnEncoding.base64URL(registration.credentialID),
            "clientDataJSON": WebAuthnEncoding.base64URL(registration.clientDataJSON),
            "attestationObject": WebAuthnEncoding.base64URL(registration.attestationObject),
            "authenticatorData": WebAuthnEncoding.base64URL(registration.authenticatorData),
            "publicKey": WebAuthnEncoding.base64URL(registration.publicKeyDER),
            "publicKeyAlgorithm": registration.publicKeyAlgorithm,
            "transports": ["internal"],
            "clientExtensionResults": extensions,
        ] as [String: Any]]
    }

    static func reply(_ assertion: PasskeyAssertion) -> [String: Any] {
        ["ok": true, "credential": [
            "kind": "get",
            "id": WebAuthnEncoding.base64URL(assertion.credentialID),
            "clientDataJSON": WebAuthnEncoding.base64URL(assertion.clientDataJSON),
            "authenticatorData": WebAuthnEncoding.base64URL(assertion.authenticatorData),
            "signature": WebAuthnEncoding.base64URL(assertion.signature),
            "userHandle": WebAuthnEncoding.base64URL(assertion.userHandle),
            "clientExtensionResults": [String: Any](),
        ] as [String: Any]]
    }
}

extension CredentialOrigin {
    /// A frame's security origin as WebKit reports it (port 0 is the scheme's default).
    @MainActor
    init?(_ securityOrigin: WKSecurityOrigin) {
        self.init(scheme: securityOrigin.protocol, host: securityOrigin.host, port: securityOrigin.port)
    }
}

/// A container lookup's result carried across the completion-handler boundary; only touched on the main actor.
private struct ContainerOutcome: @unchecked Sendable {
    let fields: [String: Any]?

    init(_ result: Result<Any, any Error>) {
        fields = (try? result.get()) as? [String: Any]
    }
}

private extension PasskeyNotice.Action {
    init(_ kind: PasskeyProgress.Kind) {
        self = kind == .create ? .create : .signIn
    }
}
