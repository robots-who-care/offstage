import Credentials
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

// The provider-resolved secret fill (ofs-57v.5; docs/architecture.md, "Secret fill"): the engine half of sign_in (ofs-57v.8),
// `BrowserEngine.fillSecret`, which the sign_in tool calls with the app's provider.
//
// 1. The target is resolved as an action resolves it (a ref, or a role or text locator read once), and so is its frame.
// 2. The security origin of that frame, not of the top page, is read twice and must agree: WebKit's
//    (`WKFrameInfo.securityOrigin` of the frame's own window, from a JS handle: public API that reaches cross-origin
//    frames, spike 9) and the frame's own (`self.origin`, read in Offstage's private world, where page script cannot
//    replace it). An opaque origin (`null`: a sandboxed frame, a data: document) is refused: no item is for it, and
//    WebKit then reports the URL's origin instead (spike 9).
// 3. The provider resolves the item's field for that origin (`CredentialProvider.resolve`), and refuses an item that is
//    not for it. Its error becomes a category; its text never leaves the engine.
// 4. The frame must still hold the document the origin was read from, in the same web view, before anything is sent: a
//    navigation or a hosting switch while the provider answered fails with `frameChanged`, nothing typed. Every route
//    checks the same binding again just before it hands input that can carry the value over (`SecretFillBinding`,
//    `InputAttempt.checkSecretBinding`), so a document that changes during the fill gets no further input. For a frame
//    below the main frame that check also counts the document responses WebKit lets into subframes: one in any subframe
//    (the public API does not say which) after the frame's document was confirmed stops the fill before the frame can
//    commit the document. A frame that takes a document with no response (`srcdoc`, `about:blank`) is not counted; no route
//    can type into it anyway: the script routes run pinned to the bound document, the SPI route's paste goes by node id
//    (measured: a node of the replaced document takes nothing, even with the new document's field focused, and WebKit
//    refuses the request), and per-key entry, the one input that goes to whatever has the focus, is refused for a field
//    inside a frame. A route's refusal or a stale target after the binding broke is reported as the frame changing.
// 5. The value goes in as a fill carrying a secret (`ActionSensitivity.carriesSecret`): only as a call argument into
//    the frame's private world or as the SPI route's text, never in a script's source; WebKit's summary and error text
//    are dropped; the reply is `filled` or `fill failed: <category>`. The field is registered and marked as holding a
//    secret (offstage-text-entry.js), so reads leave its value out and evaluate is refused while it holds one, and the
//    fill engages the tab's fill lock (ofs-57v.7): reads, scripts and screenshots of the page and its opener family are
//    refused until the page loads another document (as a submit does) or the field is cleared.
//
// The provider is the caller's. The app's (`AppCredentials.provider`) registers every value it resolves in the process-wide
// redaction set before it answers (ofs-57v.6), so the engine's redactor and every reply already replace it here.

extension WebKitEngine {
    /// Fills `request.field` of `request.item`, resolved by `provider` for the security origin of the frame that holds the
    /// target, into the target, replacing its value (see the notes at the top of this file). Runs like every action that
    /// needs the page: a held dialog fails it at once, and a dialog it raises ends it. The outcome's summary is
    /// `ActionOutcome.filledSummary` (or `unverifiedFillSummary` when the field could not be read back); every failure is
    /// `actionFailed("fill failed: <category>")` (`SecretActionFailure`), whatever the provider, WebKit or the page said.
    /// What the page wrote to the clipboard meanwhile comes back as `perform` returns it, the value replaced as well.
    ///
    /// A hidden tab whose page waits on rendering goes live in place before anything is resolved or bound (ofs-24d,
    /// `WebKitSession.goLiveForCredential`): a sign-in or code page whose fields take input only while animation frames run
    /// gets them, and the fill runs once, on the page as it renders, in what is left of `timeout`. sign_in and fill_totp have
    /// usually done so already, in the form search (`signInForm`).
    public func fillSecret(_ request: SecretFillRequest, from provider: any CredentialProvider, in tab: TabID,
                           timeout: Duration) async throws(EngineError) -> ActionOutcome {
        // Read-only (ofs-5uz.32): a password manager fill is for a form to submit, which read-only refuses.
        if (try? lookup(tab))?.session.readOnly.isOn == true { throw .readOnly(.secretFill) }
        do {
            let (session, page) = try lookup(tab)
            let began = ContinuousClock.now
            await session.goLiveForCredential(page)
            let timeout = max(timeout - began.duration(to: .now), .zero)
            let redactor = redactor
            let attempt = InputAttempt(firstRoute: page.firstInputRoute(for: .fill(request.target, text: "", replacing: true, entry: request.entry)))
            let started = ContinuousClock.now
            let (outcome, redact) = try await session.whileUnblocked(page, failsAs: .action) { () async throws(EngineError) in
                try await page.fillSecret(request, from: provider, redact: redactor, timeout: timeout, attempt: attempt)
            }
            let delivery = await ClipboardCapture.shared.deliver(to: session.clipboard, since: started)
            guard !delivery.writes.isEmpty else { return outcome }
            return outcome.withClipboardWrites(delivery.writes.map { $0.redacted(by: redact) })
        } catch {
            throw SecretActionFailure.reduced(error)
        }
    }
}

extension WebKitTab {
    /// The tab's half of `WebKitEngine.fillSecret`: steps 1 to 5 of this file's notes. Returns the outcome and the redactor
    /// for what the page wrote to the clipboard meanwhile (the engine's, with the value replaced too).
    func fillSecret(_ request: SecretFillRequest, from provider: any CredentialProvider, redact: @escaping @Sendable (String) -> String,
                    timeout: Duration, attempt: InputAttempt) async throws(EngineError) -> (ActionOutcome, @Sendable (String) -> String) {
        let deadline = ContinuousClock.now + timeout
        func left() throws(EngineError) -> Duration {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw .timedOut(operation: "secret fill") }
            return remaining
        }
        let ref: String
        var resolved: ResolvedTarget?
        switch request.target {
        case .ref(let given): ref = given
        case .node, .point: throw .invalidRequest("a secret fill needs a ref from a read, or a role or text target")
        case .role, .text:
            guard let locator = request.target.locator else { throw .invalidRequest("a secret fill needs a ref, or a role or text target") }
            let found = try await locate(locator, timeout: try left())
            attempt.resolved = found
            resolved = found
            ref = found.ref
        }
        let binding = try await bindSecret(to: ref, timeout: try left())
        let value: SecretValue
        if request.oneTimeCode {
            value = try await Self.resolveOneTimeCode(item: request.item, origin: binding.origin, from: provider, timeout: try left())
        } else {
            value = try await Self.resolveSecret(SecretRequest(item: request.item, field: request.field, origin: binding.origin),
                                                 from: provider, timeout: try left())
        }
        guard !value.isEmpty else { throw .actionFailed(SecretActionFailure.itemNotFound.message) }
        // The provider may have taken a while (an approval): the page must not have moved on meanwhile.
        try await binding.confirm(timeout: try left())
        attempt.secretBinding = binding
        let text = value.revealedString()
        let redactValue: @Sendable (String) -> String = { redact($0.replacingOccurrences(of: text, with: SecretFillBinding.replacement)) }
        do {
            let outcome = try await perform(.fill(.ref(ref), text: text, replacing: true, entry: request.entry), sensitivity: .carriesSecret,
                                            redact: redactValue, timeout: try left(), attempt: attempt, oneTimeCode: request.oneTimeCode)
            return (outcome.resolved(to: resolved), redactValue)
        } catch {
            // A ref that went stale, or a paste WebKit refused, because the frame loaded another document is the binding's
            // failure, said as such.
            if [SecretActionFailure.targetNotFound, .rejected].contains(where: { error == .actionFailed($0.message) }),
               !(await binding.isIntact()) { throw SecretFillBinding.changed }
            throw error
        }
    }

    /// The binding for a secret fill at `ref`: the element's frame, read now, and that frame's security origin, read twice
    /// (step 2 of this file's notes).
    func bindSecret(to ref: String, timeout: Duration) async throws(EngineError) -> SecretFillBinding {
        let target = try await reader.resolve(ref, timeout: timeout)
        guard let frame = target.frame else {
            throw .capabilityUnavailable("the read could not tell which frame holds this element, so its origin is unknown")
        }
        let generation = reader.commitGeneration
        let responses = subframeResponses
        let origin = try await reader.securityOrigin(of: frame, ref: ref, timeout: timeout)
        let binding = SecretFillBinding(tab: self, frame: frame, ref: ref, origin: origin, generation: generation,
                                        subframeResponses: responses)
        try binding.check()
        return binding
    }

    /// The provider's answer within `timeout`, its error as a category. A provider call the timeout or the caller's
    /// cancellation gives up on is canceled, and its late answer dropped.
    static func resolveSecret(_ request: SecretRequest, from provider: any CredentialProvider,
                              timeout: Duration) async throws(EngineError) -> SecretValue {
        try await resolveSecret(timeout: timeout) { () async throws(CredentialError) -> SecretValue in try await provider.resolve(request) }
    }

    /// The item's current one-time code for `origin` (the same bounds as `resolveSecret`; the period is the caller's business).
    static func resolveOneTimeCode(item: CredentialItemID, origin: CredentialOrigin, from provider: any CredentialProvider,
                                   timeout: Duration) async throws(EngineError) -> SecretValue {
        try await resolveSecret(timeout: timeout) { () async throws(CredentialError) -> SecretValue in
            try await provider.oneTimeCode(for: item, boundTo: origin).code
        }
    }

    private static func resolveSecret(timeout: Duration,
                                      _ ask: @escaping @Sendable () async throws(CredentialError) -> SecretValue) async throws(EngineError) -> SecretValue {
        let call = Task { () async -> Result<SecretValue, CredentialError> in
            do throws(CredentialError) {
                return .success(try await ask())
            } catch {
                return .failure(error)
            }
        }
        let answer: Result<SecretValue, CredentialError>?
        answer = await withTaskCancellationHandler {
            try? await awaitCallback("credential provider", timeout: timeout) { done in
                Task { done(await call.value) }
            }
        } onCancel: {
            call.cancel()
        }
        guard let answer else {
            call.cancel()
            throw .timedOut(operation: "credential provider")
        }
        switch answer {
        case .success(let value): return value
        case .failure(let error): throw .actionFailed(SecretActionFailure.category(of: error).message)
        }
    }
}

extension SecretActionFailure {
    /// The category of a credential provider's refusal (ofs-57v.5): only its kind leaves the engine, never its text.
    static func category(of error: CredentialError) -> SecretActionFailure {
        switch error {
        case .originMismatch: .originMismatch
        case .notFound: .itemNotFound
        case .invalidRequest: .invalidRequest
        case .timedOut: .timedOut
        case .notConfigured, .locked, .approvalRequired, .unavailable, .rateLimited, .canceled, .failed: .credentialUnavailable
        }
    }
}

extension ReaderBridge {
    /// The security origin of `frame`'s document, as WebKit and the frame's own script both report it (step 2 of
    /// SecretFill.swift's notes); throws `originMismatch` for an opaque origin or when the two disagree, and `staleRef`
    /// when the frame no longer holds the read's document.
    func securityOrigin(of frame: ReaderReadFrame, ref: String, timeout: Duration) async throws(EngineError) -> CredentialOrigin {
        let reply = try await callInFrame("({ origin: String(self.origin), window: window.webkit.createJSHandle(window) })", [:],
                                          frame: frame, ref: ref, timeout: timeout)
        let refused = EngineError.actionFailed(SecretActionFailure.originMismatch.message)
        guard let object = reply as? [String: Any], let own = object["origin"] as? String else {
            throw .scriptFailed("the frame's origin could not be read")
        }
        guard own != "null", let url = URL(string: own), let fromPage = CredentialOrigin(url: url) else { throw refused }
        guard let handle = object["window"] as? WKJSHandle, let info = await ReaderFrames.frameInfo(for: handle) else {
            throw .capabilityUnavailable("WebKit did not say which frame holds the element, so its origin is unknown")
        }
        guard info.isMainFrame == frame.isMainFrame else { throw SecretFillBinding.changed }
        let security = info.securityOrigin
        guard let fromWebKit = CredentialOrigin(scheme: security.`protocol`, host: security.host, port: security.port),
              fromWebKit == fromPage else { throw refused }
        return fromWebKit
    }
}

/// The frame document a provider-resolved secret was resolved for (ofs-57v.5): the tab, its web view and main-frame commit
/// generation, the element's frame and its document id, the tab's count of subframe document responses, and the origin the
/// provider was asked about. `check()` runs just before every hand-over of input on every route
/// (`InputAttempt.checkSecretBinding`); `confirm` and `isIntact` also ask the frame which document it holds.
@MainActor
final class SecretFillBinding {
    /// What replaces the value in text the page produced during the fill (a clipboard write).
    nonisolated static let replacement = "[redacted]"
    /// The failure when the page moved on: nothing more is typed.
    nonisolated static let changed = EngineError.actionFailed(SecretActionFailure.frameChanged.message)

    let origin: CredentialOrigin
    let frame: ReaderReadFrame
    let ref: String
    private weak var tab: WebKitTab?
    private weak var webView: WKWebView?
    private let generation: Int
    /// The tab's `subframeResponses` when the binding was made, and again when `confirm` began.
    private var subframeResponses: Int

    init(tab: WebKitTab, frame: ReaderReadFrame, ref: String, origin: CredentialOrigin, generation: Int, subframeResponses: Int) {
        self.tab = tab
        self.webView = tab.webView
        self.frame = frame
        self.ref = ref
        self.origin = origin
        self.generation = generation
        self.subframeResponses = subframeResponses
    }

    /// Throws `changed` unless the tab still shows its page in the same web view, its main frame has committed no other
    /// document since the binding was made, and, for a frame below the main frame, WebKit has let no document response into
    /// any subframe since the binding was made or, once `confirm` has begun, since then (`WebKitTab.subframeResponses`,
    /// counted before the frame can commit the document). Synchronous, so a route can call it in the same turn as it sends.
    func check() throws(EngineError) {
        guard let tab, let webView, tab.webView === webView, tab.reader.commitGeneration == generation,
              frame.isMainFrame || tab.subframeResponses == subframeResponses else { throw Self.changed }
    }

    /// Run once the provider has answered: `check()`, then the frame itself asked which document it holds, which must be the
    /// bound one. The subframe responses are counted from here on: one while the provider answered (an approval can take a
    /// while, and a page's other frames load meanwhile) is judged by the frame's document id instead.
    func confirm(timeout: Duration) async throws(EngineError) {
        guard let tab else { throw Self.changed }
        subframeResponses = tab.subframeResponses
        try await verifyDocument(timeout: timeout)
    }

    /// Whether the binding holds now, the frame's document asked within 2 s; the subframe responses are counted from
    /// `confirm` on.
    func isIntact() async -> Bool {
        do {
            try await verifyDocument(timeout: .seconds(2))
            return true
        } catch {
            return false
        }
    }

    /// `check()`, then the frame asked which document it holds (`changed` unless the bound one), then `check()` again.
    private func verifyDocument(timeout: Duration) async throws(EngineError) {
        try check()
        guard let tab else { throw Self.changed }
        do {
            _ = try await tab.reader.callInFrame("offstageReader.documentId", [:], frame: frame, ref: ref, timeout: timeout)
        } catch {
            if case .staleRef = error { throw Self.changed }
            throw error
        }
        try check()
    }
}
