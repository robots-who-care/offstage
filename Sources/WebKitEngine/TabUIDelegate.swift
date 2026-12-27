import OffstageEngine
import SPIGuard
import WebKit

/// What a tab asks of its session for the two things only the session can do: make a tab for a
/// page-opened popup, and forget a tab whose page closed its own window. The session also takes the
/// tab's page-policy reports (`TabPolicyReporting`).
@MainActor
protocol TabLifecycleHandling: TabPolicyReporting {
    /// The web view for a popup opened by `opener`'s page, built from WebKit's `configuration`;
    /// nil refuses the popup (`window.open` returns null).
    func tab(_ opener: TabID, wantsPopupWith configuration: WKWebViewConfiguration) -> WKWebView?

    /// The page called `window.close()` (an OAuth popup finishing, say).
    func tabWindowDidClose(_ tab: TabID)
}

/// The UI delegate of every tab. Nothing it handles ever shows a window, panel or sound
/// (docs/feature-priorities.md section 5; docs/architecture.md, "Page policies"):
///
/// - Popups: `window.open`, `target=_blank` and OAuth windows become hidden tabs of the same session.
/// - JavaScript dialogs go to the tab's `TabDialogs`: alerts are accepted at once, confirms and
///   prompts are answered in advance or held for the agent.
/// - Camera, microphone and location requests are denied, never prompted, and reported.
/// - File choosers (a file input's click or `showPicker()`) are cancelled at once, counted and reported.
/// - `beforeunload` is answered "leave" at once (the base class), and reported with the page's message.
/// - `window.print()` prints nothing and shows no panel; storage access requests are refused without WebKit's prompt.
///   Both are reported (the base class answers, ofs-5uz.15).
@MainActor
final class TabUIDelegate: HiddenUIDelegate {
    private let tab: TabID
    private weak var lifecycle: (any TabLifecycleHandling)?
    let dialogs: TabDialogs
    private let emit: EventSink
    /// Where native surfaces are reported (ofs-5uz.15).
    let surfaces: SurfaceReports.Reporter

    /// File choosers this tab's pages asked for and Offstage cancelled.
    private(set) var refusedFileChoosers = 0

    /// File choosers asked for and not yet completed. Each is cancelled at once today, so this is 0 between calls; the
    /// hosting switch checks it (ofs-3jg.3) for when upload or a revealed session holds one open.
    private(set) var openFileChoosers = 0

    init(tab: TabID, lifecycle: (any TabLifecycleHandling)?, dialogs: TabDialogs, surfaces: SurfaceReports.Reporter? = nil,
         emit: @escaping EventSink) {
        self.tab = tab
        self.lifecycle = lifecycle
        self.dialogs = dialogs
        self.surfaces = surfaces ?? SurfaceReports.Reporter(tab: tab, policies: lifecycle)
        self.emit = emit
        super.init()
    }

    // MARK: Popups

    @objc(webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:)
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        lifecycle?.tab(tab, wantsPopupWith: configuration)
    }

    @objc(webViewDidClose:)
    func webViewDidClose(_ webView: WKWebView) {
        lifecycle?.tabWindowDidClose(tab)
    }

    // MARK: JavaScript dialogs

    @objc(webView:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:)
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        dialogs.receive(.alert, message: message, frame: Self.facts(of: frame), reply: .alert(completionHandler))
    }

    @objc(webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        dialogs.receive(.confirm, message: message, frame: Self.facts(of: frame), reply: .confirm(completionHandler))
    }

    @objc(webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:)
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        dialogs.receive(.prompt, message: prompt, defaultText: defaultText, frame: Self.facts(of: frame),
                        reply: .prompt(defaultText: defaultText, completionHandler))
    }

    // MARK: Permissions

    /// Camera and microphone. Denied without asking anyone: WebKit's default for an unimplemented
    /// method is `.prompt`, which on macOS is a panel. See docs/architecture.md, "Page policies", for
    /// what WebKit does before it gets here (the system check runs first).
    @objc(webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:)
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        refuse(PermissionPolicy.kind(of: type), origin: Self.text(of: origin), isMainFrame: frame.isMainFrame,
               decide: decisionHandler)
    }

    /// Location (public on macOS 27). Denied before WebKit starts any location service; without this
    /// method WebKit also denies, but silently.
    @objc(webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        refuse(.geolocation, origin: Self.text(of: origin), isMainFrame: frame.isMainFrame, decide: decisionHandler)
    }

    /// The permission decision and its report, apart from WebKit's types so tests can drive it.
    func refuse(_ kind: PermissionKind, origin: String?, isMainFrame: Bool,
                decide: @MainActor (WKPermissionDecision) -> Void) {
        decide(PermissionPolicy.decision(for: kind))
        let refusal = PermissionRefusal(tab: tab, kind: kind, origin: origin, isMainFrame: isMainFrame)
        emit(.permissionRefused(tab, refusal))
        lifecycle?.record(.permissionRefused(refusal))
    }

    // MARK: File choosers

    /// A page's file chooser: an `<input type=file>` clicked (on any input route; every Offstage click carries a user
    /// gesture) or its `showPicker()`. Cancelled at once, as a person pressing Cancel would, so no open panel can
    /// appear. The SDK says an unimplemented method behaves the same on macOS (WKUIDelegate.h); answering explicitly
    /// keeps that true whatever a later WebKit's default is, counts the request and reports it (ofs-5uz.15), naming
    /// multiple or folder selection and, in the untrusted block, the types the input accepts.
    @objc(webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:)
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let request = FileChooserRequest(allowsMultipleSelection: parameters.allowsMultipleSelection,
                                         allowsDirectories: parameters.allowsDirectories,
                                         acceptedTypes: SPIOpenPanel.acceptedTypes(of: parameters))
        let policy = FileChooserPolicy.decide(isRevealed: !NativePopupSuppression.isHiddenSessionView(webView))
        openFileChoosers += 1
        defer { openFileChoosers -= 1 }
        switch policy {
        case .cancel:
            refuseFileChooser(request, frame: Self.facts(of: frame), complete: completionHandler)
        }
    }

    /// The file chooser's refusal, apart from WebKit's types (`WKOpenPanelParameters` has no public initializer) so
    /// tests can drive it without a real file input.
    func refuseFileChooser(_ request: FileChooserRequest = FileChooserRequest(), frame: TabDialogs.Frame? = nil,
                           complete: @MainActor ([URL]?) -> Void) {
        refusedFileChoosers += 1
        complete(nil)
        surfaces.report(.fileChooser(request), origin: frame?.origin, isMainFrame: frame?.isMainFrame)
    }

    // MARK: beforeunload

    /// Leave at once, so an agent navigation or close is never held by the page, and say so, with the page's message.
    override func shouldLeavePage(message: String, frame: WKFrameInfo) -> Bool {
        lifecycle?.record(.leftDespiteWarning(tab: tab, origin: Self.text(of: frame.securityOrigin), message: message))
        return true
    }

    // MARK: Print and storage access (ofs-5uz.15)

    override func didRefusePrint(in webView: WKWebView) {
        surfaces.report(.print)
    }

    override func didRefuseStorageAccess(in webView: WKWebView, requestingDomain: String, currentDomain: String, quirkDomains: Int) {
        surfaces.report(.storageAccess(requestingDomain: requestingDomain, currentDomain: currentDomain))
    }

    // MARK: Frames

    static func facts(of frame: WKFrameInfo) -> TabDialogs.Frame {
        TabDialogs.Frame(origin: text(of: frame.securityOrigin), isMainFrame: frame.isMainFrame)
    }

    /// `scheme://host[:port]`, or nil for an opaque origin.
    static func text(of origin: WKSecurityOrigin) -> String? {
        originText(scheme: origin.protocol, host: origin.host, port: origin.port)
    }

    static func originText(scheme: String, host: String, port: Int) -> String? {
        guard !scheme.isEmpty else { return nil }
        let base = host.isEmpty ? "\(scheme)://" : "\(scheme)://\(host)"
        return port > 0 ? "\(base):\(port)" : base
    }
}

/// What a page's file chooser gets (ofs-5uz.15). v1 cancels every one: uploading is not supported yet. The seam for
/// what comes next: upload (ofs-xqd.6) adds holding the chooser for the agent's files, and a session a person has taken
/// over (ofs-ml8.3, `isRevealed`) may show the person a real open panel. Neither exists yet, so no panel is ever shown.
enum FileChooserPolicy: Equatable {
    /// Completed with no files at once, as Cancel would; reported to the agent.
    case cancel

    static func decide(isRevealed: Bool) -> FileChooserPolicy {
        .cancel
    }
}

/// Pages never get the camera, the microphone or the location (docs/feature-priorities.md §5,
/// "Permissions and geolocation": a policy, not a tool).
enum PermissionPolicy {
    /// Always `.deny`: never `.prompt`, which shows a panel, and never `.grant`.
    static func decision(for kind: PermissionKind) -> WKPermissionDecision { .deny }

    static func kind(of type: WKMediaCaptureType) -> PermissionKind {
        switch type {
        case .camera: .camera
        case .microphone: .microphone
        case .cameraAndMicrophone: .cameraAndMicrophone
        @unknown default: .cameraAndMicrophone
        }
    }
}
