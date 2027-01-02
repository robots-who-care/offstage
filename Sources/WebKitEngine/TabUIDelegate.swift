import AppKit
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
/// (docs/architecture.md, "Page policies"):
///
/// - Popups: `window.open`, `target=_blank` and OAuth windows become hidden tabs of the same session.
/// - JavaScript dialogs go to the tab's `TabDialogs`: alerts are accepted at once, confirms and
///   prompts are answered in advance or held for the agent.
/// - Camera, microphone and location requests are denied, never prompted, and reported.
/// - File choosers (a file input's click or `showPicker()`) are held for the agent, which answers with files (the upload
///   tool, ofs-xqd.6, `TabFileChoosers`); no panel is ever created for a hidden page. Only a page the person sees in a
///   reveal window shows them an open panel (ofs-ml8.3, `FileChooserPolicy`).
/// - `beforeunload` is answered "leave" at once (the base class), and reported with the page's message.
/// - `window.print()` prints nothing and shows no panel; storage access requests are refused without WebKit's prompt.
///   Both are reported (the base class answers, ofs-5uz.15).
@MainActor
final class TabUIDelegate: HiddenUIDelegate {
    private let tab: TabID
    private weak var lifecycle: (any TabLifecycleHandling)?
    /// The session's read-only switch (ofs-5uz.32).
    weak var readOnly: ReadOnlyMode?
    /// The tab's navigation delegate, whose local network fence (ofs-1r4) judges a new window's request here too.
    weak var navigationTracker: NavigationTracker?
    let dialogs: TabDialogs
    /// The file chooser held for the agent (ofs-xqd.6).
    let fileChoosers: TabFileChoosers
    private let emit: EventSink
    /// Where native surfaces are reported (ofs-5uz.15).
    let surfaces: SurfaceReports.Reporter

    /// File choosers this tab's pages asked for that ended without files: canceled by a navigation, a timeout, a newer
    /// chooser or the tab closing (ofs-xqd.6). One the agent answered is not counted.
    var refusedFileChoosers: Int { fileChoosers.canceledCount }

    /// Open panels shown to the person and not yet answered (ofs-ml8.3). The hosting switch checks it (ofs-3jg.3). A chooser
    /// held for the agent is not counted: it holds no panel, and the switch cancels it when it replaces the view.
    private(set) var openFileChoosers = 0

    /// Open panels shown to the person for a revealed page (ofs-ml8.3).
    private(set) var shownFileChoosers = 0

    /// What shows the person an open panel (ofs-ml8.3); tests put a stand-in here, so no panel appears.
    static var fileChooserPresenter: any FileChooserPresenting = OpenPanelPresenter()

    /// The SPI view of the tab's web view.
    private let features: SPIFeatures

    /// `features` is the SPI view of the tab's web view (`SPIFeatures.of`): which private callbacks WebKit is offered, and
    /// whether a file chooser's accepted types can be read.
    init(tab: TabID, features: SPIFeatures = .processWide, lifecycle: (any TabLifecycleHandling)?, dialogs: TabDialogs,
         fileChoosers: TabFileChoosers? = nil, surfaces: SurfaceReports.Reporter? = nil, emit: @escaping EventSink) {
        self.features = features
        self.tab = tab
        self.lifecycle = lifecycle
        self.dialogs = dialogs
        self.fileChoosers = fileChoosers ?? TabFileChoosers(tab: tab, reporter: lifecycle)
        self.surfaces = surfaces ?? SurfaceReports.Reporter(tab: tab, policies: lifecycle)
        self.emit = emit
        super.init(features: features)
    }

    // MARK: Popups

    @objc(webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:)
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // `window.open` with an address WebKit cannot load (another app's link, `offstage:`) opens nothing: WebKit asks for
        // the window before it asks the policy, and the new tab could only stay empty (ofs-ml8.28).
        guard NavigationSchemePolicy.decide(navigationAction, in: webView) != .refuse else { return nil }
        // Read-only (ofs-5uz.32): WebKit asks the opener's navigation policy first, which refuses a window opened with a
        // write; this is the backstop.
        guard readOnly?.refusesWrite(navigationAction, in: tab) != true else { return nil }
        // The local network fence (ofs-1r4): a public page's new window to a local address opens nothing.
        guard navigationTracker?.refusesLocalNetwork(navigationAction) != true else { return nil }
        return lifecycle?.tab(tab, wantsPopupWith: configuration)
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
    /// gesture) or its `showPicker()`. On a hidden page it is held for the agent (`TabFileChoosers`): no open panel can
    /// appear, the next reply names it, and the upload tool answers it with files. On a page the person sees in a reveal
    /// window (ofs-ml8.3) the person gets an open panel, attached to that window (`fileChooserPresenter`), and the page gets
    /// the files they choose; nothing is reported to the agent. The request's multiple, folder and accepted-type flags come
    /// from WebKit's public `WKOpenPanelParameters`.
    @objc(webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:)
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let request = FileChooserRequest(allowsMultipleSelection: parameters.allowsMultipleSelection,
                                         allowsDirectories: parameters.allowsDirectories,
                                         acceptedTypes: SPIOpenPanel.acceptedTypes(of: parameters, features: features))
        answerFileChooser(request, for: webView, frame: Self.facts(of: frame), complete: completionHandler)
    }

    /// The file chooser's handling, apart from WebKit's types (`WKOpenPanelParameters` has no public initializer) so tests
    /// can drive it without a real file input. Completes exactly once, now (a panel for the person's answer) or when the
    /// chooser ends.
    func answerFileChooser(_ request: FileChooserRequest, for webView: WKWebView, frame: TabDialogs.Frame?,
                           complete: @escaping @MainActor ([URL]?) -> Void) {
        let policy = FileChooserPolicy.decide(isRevealed: FileChooserPolicy.isShownToPerson(webView))
        switch policy {
        case .hold:
            fileChoosers.receive(request, frame: frame, reply: TabFileChoosers.Reply(complete))
        case .showPanel:
            openFileChoosers += 1
            shownFileChoosers += 1
            var completed = false
            Self.fileChooserPresenter.present(request, for: webView) { [weak self] urls in
                guard !completed else { return }
                completed = true
                self?.openFileChoosers -= 1
                complete(urls)
            }
        }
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

/// What a page's file chooser gets (ofs-5uz.15, ofs-xqd.6). A hidden page's is held for the agent, which answers it with
/// files (the upload tool). A page the person sees in a reveal window (ofs-ml8.3) shows them a real open panel: the person
/// chooses, as in any browser.
enum FileChooserPolicy: Equatable {
    /// Kept for the agent's files; nothing shown.
    case hold
    /// An open panel for the person, attached to the window they see the page in.
    case showPanel

    static func decide(isRevealed: Bool) -> FileChooserPolicy {
        isRevealed ? .showPanel : .hold
    }

    /// Whether the person sees `webView`: it is marked revealed (`NativePopupSuppression.isRevealed`, false for a view that
    /// was never installed, so the default is no panel) and it is in a window other than a parked host window.
    @MainActor
    static func isShownToPerson(_ webView: WKWebView) -> Bool {
        guard NativePopupSuppression.isRevealed(webView), let window = webView.window else { return false }
        return !(window is NativePopupSuppression.HostWindow)
    }
}

/// Shows the person an open panel for a revealed page's file chooser (ofs-ml8.3). `complete` gets the chosen files, or nil
/// for Cancel, exactly once.
@MainActor
protocol FileChooserPresenting {
    func present(_ request: FileChooserRequest, for webView: WKWebView, complete: @escaping @MainActor ([URL]?) -> Void)
}

/// The product's presenter: a standard open panel as a sheet on the page's window, choosing files (and folders when the
/// input allows them), several when the input allows it, with no type filter (a page's `accept` is a hint the person can
/// see on the page). A page with no window gets Cancel.
@MainActor
struct OpenPanelPresenter: FileChooserPresenting {
    func present(_ request: FileChooserRequest, for webView: WKWebView, complete: @escaping @MainActor ([URL]?) -> Void) {
        guard let window = webView.window else {
            complete(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = request.allowsDirectories
        panel.allowsMultipleSelection = request.allowsMultipleSelection
        panel.resolvesAliases = true
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { complete(response == .OK ? panel.urls : nil) }
        }
    }
}

/// Pages never get the camera, the microphone or the location (a policy, not a tool).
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
