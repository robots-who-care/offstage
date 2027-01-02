import Credentials
import Foundation
import OSLog
import OffstageEngine
import SPIGuard
import Synchronization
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
/// Every refusal answers the page with the `DOMException` a browser would give. A `NotAllowedError` carries WebKit's generic
/// message whatever the reason (ofs-wgr), so a site learns nothing of the screen lock, the person's answer or its frames'
/// policy. The reason, as a category that names no site (`PasskeyNotice.Result`), goes to the `passkeys` log at notice
/// level and, as the tab's passkey notice, to the agent's next reply: the authenticator's observer reports the refusals it
/// decides, and the bridge reports the rest (the calling frame, an unreadable request, a refusal before anybody was asked).
@MainActor
final class PasskeyBridge: NSObject, WKScriptMessageHandlerWithReply {
    let authenticator: PasskeyAuthenticator
    /// Requests still waiting (on approval, later), by the private half's token, so a page's abort can cancel its own.
    private var inFlight: [String: Task<String, Never>] = [:]
    /// One container lookup in an ancestor at most.
    static let ancestorTimeout: Duration = .seconds(5)
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "passkeys")

    init(authenticator: PasskeyAuthenticator) {
        self.authenticator = authenticator
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String, let token = body["token"] as? String else {
            // No token: no notice can name the request, so only the log hears of it.
            Self.logRefusal(nil, .unreadable)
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
        let reporter = webView.flatMap { SurfaceReports.reporter(for: $0) }
        let observer = Self.observer(token: token, reporter: reporter)
        let refused = Self.refusalReport(token: token, reporter: reporter)
        let task = Task { @MainActor [authenticator] in
            Self.json(await Self.answer(request, frame: frame, webView: webView, authenticator: authenticator, observer: observer,
                                        refused: refused))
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

    /// Reports a refusal the authenticator's observer never heard as the tab's passkey notice: the action, the site (the
    /// calling frame's host as WebKit reports it, since no relying party ID was known) and the category.
    typealias RefusalReport = @MainActor @Sendable (PasskeyNotice.Action, _ site: String, PasskeyNotice.Result) -> Void

    static func refusalReport(token: String, reporter: SurfaceReports.Reporter?) -> RefusalReport? {
        guard let reporter else { return nil }
        let tab = reporter.tab
        return { action, site, reason in
            reporter.report(PasskeyNotice(tab: tab, request: token, relyingPartyID: site, action: action, phase: .ended(reason)))
        }
    }

    static func answer(_ request: Request, frame: WKFrameInfo, webView: WKWebView?, authenticator: PasskeyAuthenticator,
                       observer: PasskeyObserver? = nil, refused: RefusalReport? = nil) async -> [String: Any] {
        let action: PasskeyNotice.Action = request.kind == "create" ? .create : .signIn
        let heard = HeardOutcome()
        let watched: PasskeyObserver = { progress in
            heard.note(progress)
            observer?(progress)
        }
        // The category of a refusal decided here, before the authenticator.
        var reason: PasskeyNotice.Result?
        do throws(PasskeyError) {
            let isCreate: Bool
            switch request.kind {
            case "create": isCreate = true
            case "get": isCreate = false
            default:
                reason = .unreadable
                throw .notAllowed("Offstage does not know the passkey request \"\(request.kind)\".")
            }
            let caller: PasskeyCaller
            do throws(Refusal) {
                caller = try await Self.caller(isCreate: isCreate, context: request.context, frame: frame, webView: webView)
            } catch {
                reason = error.reason
                throw error.error
            }
            let options = try options(request.options)
            if isCreate {
                return reply(try await authenticator.register(PasskeyCreationOptions(json: options), caller: caller, observer: watched))
            }
            return reply(try await authenticator.authenticate(PasskeyRequestOptions(json: options), caller: caller, observer: watched))
        } catch {
            if case .notAllowed = error {
                let outcome = heard.outcome
                let category = refusalReason(error, decidedHere: reason, heard: outcome)
                logRefusal(action, category)
                if outcome == nil { refused?(action, frame.securityOrigin.host, category) }
            }
            return reply(error)
        }
    }

    /// The category of a `NotAllowedError`, which names no site: the outcome the authenticator's observer heard, else the
    /// bridge's own reason, else what the authenticator refused before it asked anybody (a locked Mac at the store's
    /// first read, a security key, a store failure).
    static func refusalReason(_ error: PasskeyError, decidedHere reason: PasskeyNotice.Result?, heard outcome: PasskeyOutcome?) -> PasskeyNotice.Result {
        if let outcome { return PasskeyNotice.Result(rawValue: outcome.rawValue) ?? .failed }
        if let reason { return reason }
        switch error {
        case .notAllowed(PasskeyAuthenticator.lockedMessage): return .locked
        case .notAllowed(PasskeyAuthenticator.noSecurityKeyMessage): return .noSecurityKey
        default: return .failed
        }
    }

    /// One `passkeys` line per refused request, at notice level so the log keeps it: the action and the category, never
    /// the site, the reason's own words or anything of the request.
    static func logRefusal(_ action: PasskeyNotice.Action?, _ reason: PasskeyNotice.Result) {
        log.notice("passkey \(action?.rawValue ?? "unknown", privacy: .public) request refused: \(reason.rawValue, privacy: .public)")
    }

    /// The outcome the authenticator's observer heard for one request, if it heard one. The observer runs off the main actor.
    private final class HeardOutcome: Sendable {
        private let value = Mutex<PasskeyOutcome?>(nil)

        func note(_ progress: PasskeyProgress) {
            if case .finished(_, _, let outcome) = progress { value.withLock { $0 = outcome } }
        }

        var outcome: PasskeyOutcome? { value.withLock { $0 } }
    }

    /// A refusal the bridge decides from the calling frame, with the category the log and the agent's notice name.
    struct Refusal: Error {
        var reason: PasskeyNotice.Result
        var error: PasskeyError

        init(_ reason: PasskeyNotice.Result, _ message: String) {
            self.reason = reason
            error = .notAllowed(message)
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
    static func caller(isCreate: Bool, context: Context?, frame: WKFrameInfo, webView: WKWebView?) async throws(Refusal) -> PasskeyCaller {
        guard let origin = CredentialOrigin(frame.securityOrigin) else {
            // A sandboxed frame without allow-same-origin reaches here: WebKit reports its opaque origin with no host.
            throw Refusal(.frameOrigin, "The calling frame's origin is opaque or missing, so no passkey can be bound to it.")
        }
        guard let context else { throw Refusal(.unreadable, "Offstage could not describe the calling frame.") }
        guard context.origin == PasskeyCaller.serialized(origin) else {
            throw Refusal(.frameOrigin, "The calling frame's origin is opaque or not its address's (\(context.origin)); passkeys need a frame with its own origin.")
        }
        guard context.isSecure else { throw Refusal(.frameOrigin, "The calling frame is not a secure context.") }
        if frame.isMainFrame {
            guard context.chain.isEmpty else { throw Refusal(.frameOrigin, "The main frame reported ancestors.") }
            return PasskeyCaller(origin: origin)
        }
        guard !context.chain.isEmpty, !context.truncated, let webView else {
            throw Refusal(.frameOrigin, "The calling frame's ancestors could not be confirmed.")
        }
        var ancestors: [(info: WKFrameInfo, origin: CredentialOrigin)] = []
        for entry in context.chain {
            guard let handle = entry.frame, let info = await ReaderFrames.frameInfo(for: handle), let ancestorOrigin = CredentialOrigin(info.securityOrigin) else {
                throw Refusal(.frameOrigin, "The calling frame's ancestors could not be confirmed.")
            }
            ancestors.append((info, ancestorOrigin))
        }
        guard let top = ancestors.last, top.info.isMainFrame, !ancestors.dropLast().contains(where: { $0.info.isMainFrame }) else {
            throw Refusal(.frameOrigin, "The calling frame's ancestors could not be confirmed.")
        }
        let sameOrigin = ancestors.allSatisfy { $0.origin == origin } && context.chain.allSatisfy(\.sameOrigin)

        // Every subframe is judged by the policy: a same-origin frame has the features by default ('self'), and a
        // container's allow attribute can still take them away.
        let feature = isCreate ? PasskeyFramePolicy.createFeature : PasskeyFramePolicy.getFeature
        var links: [PasskeyFramePolicy.Link] = []
        for (position, ancestor) in ancestors.enumerated() {
            let lookup = await container(in: ancestor.info, childIndex: context.chain[position].index, webView: webView)
            guard let lookup, lookup.parentOrigin == PasskeyCaller.serialized(ancestor.origin) else {
                throw Refusal(.frameOrigin, "A frame above the calling frame has an opaque origin or did not answer.")
            }
            links.append(PasskeyFramePolicy.Link(parentOrigin: ancestor.origin, childOrigin: position == 0 ? origin : ancestors[position - 1].origin,
                                                 container: lookup.container))
        }
        guard PasskeyFramePolicy.isEnabled(feature, links: links.reversed()) else {
            if sameOrigin { throw Refusal(.framePolicy, "An iframe allow attribute above the calling frame disables \(feature) for it.") }
            throw Refusal(.framePolicy, "The calling frame is cross-origin with its ancestors and the page does not delegate \(feature) to it (an iframe allow attribute).")
        }
        guard !sameOrigin else { return PasskeyCaller(origin: origin, isCrossOrigin: false, topOrigin: top.origin) }
        if isCreate, !context.hasActivation {
            throw Refusal(.noActivation, "A cross-origin frame may create a passkey only during a user activation.")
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
            return #"{"ok":false,"name":"NotAllowedError","message":"\#(genericNotAllowedMessage)"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// What a browser's page reads for every `NotAllowedError` of a WebAuthn request (WebKit's own text), so a site
    /// learns neither that the Mac is locked nor that the person denied, paused or timed out the request. The shim's two
    /// script halves get the same text for the refusals they make themselves (`PasskeyShim`). It holds no quotation mark
    /// or backslash, so it can stand inside a JSON or JavaScript string as it is.
    static let genericNotAllowedMessage =
        "The operation either timed out or was not allowed. See: https://www.w3.org/TR/webauthn-2/#sctn-privacy-considerations-client."

    /// The message the page reads: the generic text for a refusal, the error's own for the other names.
    static func pageMessage(for error: PasskeyError) -> String {
        if case .notAllowed = error { return genericNotAllowedMessage }
        return error.message
    }

    static func reply(_ error: PasskeyError) -> [String: Any] {
        ["ok": false, "name": error.errorName, "message": pageMessage(for: error)]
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
