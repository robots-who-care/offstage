/// A capability built on private API. Callers ask for features, never for selectors.
///
/// Each feature names the header symbols it needs (by `SPIDeclaration.identifier`), and the
/// input routes also name the launch-probe step that must pass. A test checks that every
/// header symbol belongs to at least one feature and that every name here is in the header.
public enum SPIFeature: String, CaseIterable, Sendable, Codable {
    case interactionClick = "input.interaction.click"
    case interactionKeyPress = "input.interaction.key-press"
    case interactionByNode = "input.interaction.by-node"
    case simulatedMouseMove = "input.simulated-mouse-move"
    case textExtraction = "read.text-extraction"
    case nodeHandle = "read.node-handle"
    case clientAttributes = "read.client-attributes"
    case selectorPath = "read.selector-path"
    case targetNode = "read.target-node"
    case extractionClippedContent = "read.clipped-content"
    case extractionTransparentContent = "read.nearly-transparent-content"
    case extractionAccessibilityAttributes = "read.accessibility-attributes"
    case extractionTagNames = "read.tag-names"
    case extractionURLs = "read.urls"
    case frameExtraction = "frames.additional-frames"
    case frameRectConversion = "frames.convert-rect"
    case occlusionControl = "hosting.occlusion-detection"
    case backgroundTextExtraction = "hosting.background-text-extraction"
    case hiddenPageThrottling = "hosting.hidden-page-throttling"
    case processInfo = "process.info"
    case responsibility = "process.responsibility"
    case hardUnload = "unload.hard"
    case cookieFlush = "persistence.cookie-flush"
    case resourceLoads = "network.resource-loads"
    case resourceLoadDocuments = "network.resource-load-documents"
    case resourceLoadRedirects = "network.resource-load-redirects"
    case historyRedirects = "history.redirects"
    case beforeUnloadPanel = "dialogs.beforeunload"
    case popupTracking = "popups.active-popup-button-cell"
    case pageAudioMute = "audio.page-mute"
    case popupMenuGate = "popups.menu-gate"
    case mediaDevicesOff = "permissions.media-devices-off"
    case domPasteRequestsOff = "permissions.dom-paste-requests-off"
    case printRequests = "dialogs.print"
    case storageAccessPanel = "permissions.storage-access-panel"
    case storageAccessQuirks = "permissions.storage-access-quirks"
    case fileChooserTypes = "files.accept-types"
    case pickerRequests = "popups.picker-requests"
    case scriptExceptionMessage = "script.exception-message"
    case writeAPIsOff = "network.write-apis-off"
    case contentRuleListReports = "network.content-rule-list-reports"
    case menuHighlight = "menus.highlight-item"

    /// One line on what the feature gives Offstage.
    public var summary: String {
        switch self {
        case .interactionClick: "Trusted clicks and hover inside WebContent, no window needed (spike 1)"
        case .interactionKeyPress: "Trusted per-key presses into the focused element (one-time codes)"
        case .interactionByNode: "Paste-style text input, menu selection and scrolling by extraction node id"
        case .simulatedMouseMove: "Hover through _simulateMouseMove: for the NSEvent route"
        case .textExtraction: "Native page snapshot with node ids, roles and rects"
        case .nodeHandle: "Maps an extraction node id to a public WKJSHandle"
        case .clientAttributes: "Tags extraction nodes with private-world handles: the uid join that writes nothing into the page (ofs-vhe.1)"
        case .selectorPath: "WebKit's selector path for a node: the uid join's main-frame fallback (ofs-vhe.1)"
        case .targetNode: "Extracts one element's subtree from a private-world handle: WebKit's check that a ref's element is the uid's node before input at a point (ofs-vhe.8)"
        case .extractionClippedContent: "Leaves clipped-away content out of the reader's extraction; without it WebKit's default keeps it and the reader drops only empty-rect nodes (ofs-vhe.3)"
        case .extractionTransparentContent: "Keeps nearly transparent content (opacity under 0.05) in the reader's extraction (ofs-vhe.3)"
        case .extractionAccessibilityAttributes: "aria-* keys, label, alt, title, placeholder and role in the reader's extraction (ofs-vhe.3)"
        case .extractionTagNames: "Tag names in the reader's extraction, for headings, summaries and roles (ofs-vhe.3)"
        case .extractionURLs: "Link targets in the reader's extraction (ofs-vhe.3)"
        case .frameExtraction: "Includes cross-origin frames in the snapshot read, so their elements get refs for clicks, fills and sign_in (spike 9, ofs-285.1); without it a snapshot leaves them out and says \"cross-origin frame not reachable\", and sign_in cannot find a form inside one (text and markdown reads still include them)"
        case .frameRectConversion: "Places a frame in the page, for a click, hover or element screenshot inside a frame (spike 9, ofs-285.1); without it those fail \"cross-origin frame not reachable\" (\"frame not reachable\" for a same-origin frame) with nothing sent, while a fill, select or key press at the element still goes by its node id"
        case .occlusionControl: "Turns window occlusion detection off, so an offscreen page renders"
        case .backgroundTextExtraction: "Allows text extraction in a background page"
        case .hiddenPageThrottling: "Controls DOM timer throttling and process suppression of hidden pages"
        case .processInfo: "Per-process pid, state, CPU and footprint for WebContent, networking and GPU; the networking pid lets the cookie change flush see its network process end and observe the store again (ofs-9q7)"
        case .responsibility: "Which process macOS holds responsible for a pid"
        case .hardUnload: "Ends a closed page's WebContent process at once and a store's network process; without it WebKit ends the process when the page is released (ofs-vhe.28)"
        case .cookieFlush: "Writes a store's cookies to disk at unload and quit (ofs-1t4.22) and within about 0.1 s of each change while a page is open (ofs-9q7); without it a quit waits up to 2.5 s and a change waits for WebKit's own write, 2 s after it, or 10 s within 10 s of the store's previous write"
        case .resourceLoads: "Every subresource request, for settle and the request log"
        case .resourceLoadDocuments: "Which document and frame issued each load, so a main-frame commit ends only the old page's requests (ofs-vhe.14); without it a commit ends every open request"
        case .resourceLoadRedirects: "A load's server redirects and the method each sends next, so a page a form POST reached through a 301, 302 or 303 redirect (post, redirect, get) is not taken for a form submission and the hosting switch can replace its view (ofs-3jg.21); without it such a page counts as a POST when the redirect stays on the same site, and keeps its view, never suspended"
        case .historyRedirects: "Client and server redirects and title updates for history"
        case .beforeUnloadPanel: "Answers beforeunload without UI; without it the event never fires"
        case .popupTracking: "WebKit's handle on an open <select> popup (presence only)"
        case .pageAudioMute: "Mutes a page's audio at the page, so hidden sessions play nothing"
        case .popupMenuGate: "Keeps a hidden session's <select> menu off screen at the AppKit menu call"
        case .mediaDevicesOff: "Pins navigator.mediaDevices off, so no page can start a camera or microphone request, which asks the system (TCC) before the UI delegate (ofs-vhe.17); without it WebKit's default, off outside Safari, stands"
        case .domPasteRequestsOff: "Turns WebKit's DOM paste requests off, so navigator.clipboard.read and readText reject at once instead of asking the app, which on macOS pops a native Paste menu at the pointer (ofs-vhe.34); without it the DOM paste gate's menu backstop refuses that menu"
        case .printRequests: "Answers window.print() without printing and reports it (ofs-5uz.15); without it WebKit prints nothing either, silently"
        case .storageAccessPanel: "Refuses document.requestStorageAccess() without WebKit's own prompt, and reports it (ofs-5uz.15)"
        case .storageAccessQuirks: "Refuses WebKit's several-domain storage access requests (its organization quirks) without its prompt (ofs-5uz.15)"
        case .fileChooserTypes: "The MIME types and extensions a file input accepts, for the chooser's refusal notice (ofs-5uz.15)"
        case .scriptExceptionMessage: "WebKit's message for the JavaScript exception that ended a script call, so evaluate tells WebKit ending a call whose awaited promise was collected from any other exception, and the reader reports its own script's exceptions (ofs-5uz.23); without it the public error says only \"A JavaScript exception occurred\": evaluate gives every such end of a body that parses the collected-promise answer, and the reader reports that sentence"
        case .writeAPIsOff: "Turns off service workers, sendBeacon, WebSocket, WebTransport, RTCPeerConnection and SharedWorker before a read-only session's view loads its first page (ofs-5uz.32); without it read-only refuses those writes with its rule list and page wrapper only, and a page can still open them"
        case .contentRuleListReports: "Hears of each load the read-only rule list blocked, so the agent is told about a write refused in a worker, a ping or a beacon (ofs-5uz.32); without it those loads are still blocked, and only the page wrapper and navigation refusals are reported"
        case .menuHighlight: "Highlights the question's Allow for This Session item when a click on its notification opens the status menu, so Return answers it (ofs-4hx); without it the menu opens with the session's rows first and nothing highlighted"
        case .pickerRequests: "Sees a page's color, date and time, and datalist picker requests in WebKit's app process, so each is told to its tab, windowless views included, and refuses a hidden session's color picker before WebKit makes the shared color panel (ofs-5uz.15); without it only the gates that refuse a picker can tell, and the color panel is made but never shown"
        }
    }

    /// The header symbols this feature needs, by identifier.
    public var requiredSymbols: [String] {
        switch self {
        case .interactionClick: Self.interactionCore + ["-[_WKTextExtractionInteraction location]"]
        case .interactionKeyPress: Self.interactionCore + ["-[_WKTextExtractionInteraction text]"]
        case .interactionByNode: Self.interactionCore + [
            "-[_WKTextExtractionInteraction nodeIdentifier]",
            "-[_WKTextExtractionInteraction text]",
            "-[_WKTextExtractionInteraction replaceAll]",
            "-[_WKTextExtractionInteraction scrollDelta]",
            "-[_WKTextExtractionInteractionResult interactedElementBounds]",
        ]
        case .simulatedMouseMove: ["-[WKWebView _simulateMouseMove:]"]
        case .textExtraction: Self.extractionCore
        case .nodeHandle: Self.extractionCore + [
            "-[_WKTextExtractionResult requestHandleForNodeIdentifier:searchText:completionHandler:]",
        ]
        case .clientAttributes: Self.extractionCore + ["-[_WKTextExtractionConfiguration addClientAttribute:value:forNode:]"]
        case .selectorPath: ["-[WKWebView _getSelectorPathData:completionHandler:]"]
        case .targetNode: Self.extractionCore + ["-[_WKTextExtractionConfiguration targetNodeHandle]"]
        case .extractionClippedContent: Self.extractionCore + ["-[_WKTextExtractionConfiguration includeClippedContent]"]
        case .extractionTransparentContent: Self.extractionCore + ["-[_WKTextExtractionConfiguration skipNearlyTransparentContent]"]
        case .extractionAccessibilityAttributes: Self.extractionCore + ["-[_WKTextExtractionConfiguration includeAccessibilityAttributes]"]
        case .extractionTagNames: Self.extractionCore + ["-[_WKTextExtractionConfiguration includeTagName]"]
        case .extractionURLs: Self.extractionCore + ["-[_WKTextExtractionConfiguration includeURLs]"]
        case .frameExtraction: Self.extractionCore + ["-[_WKTextExtractionConfiguration additionalFrames]"]
        case .frameRectConversion: ["-[WKWebView _convertRect:fromFrame:toMainFrameCoordinates:]"]
        case .occlusionControl: ["-[WKWebView _windowOcclusionDetectionEnabled]"]
        case .backgroundTextExtraction: ["-[WKWebViewConfiguration _backgroundTextExtractionEnabled]"]
        case .hiddenPageThrottling: [
            "-[WKPreferences _hiddenPageDOMTimerThrottlingEnabled]",
            "-[WKPreferences _pageVisibilityBasedProcessSuppressionEnabled]",
        ]
        case .processInfo: [
            "-[WKWebView _webProcessIdentifier]",
            "+[WKProcessPool _webContentProcessInfo]",
            "+[WKProcessPool _networkingProcessInfo]",
            "+[WKProcessPool _gpuProcessInfo]",
            "@class _WKProcessInfo",
            "-[_WKProcessInfo pid]",
            "-[_WKProcessInfo state]",
            "-[_WKProcessInfo totalUserCPUTime]",
            "-[_WKProcessInfo totalSystemCPUTime]",
            "-[_WKProcessInfo physicalFootprint]",
            "@class _WKWebContentProcessInfo",
            "-[_WKWebContentProcessInfo webContentState]",
            "-[_WKWebContentProcessInfo webViews]",
            "-[_WKWebContentProcessInfo totalSuspendedTime]",
        ]
        case .responsibility: ["responsibility_get_pid_responsible_for_pid()"]
        case .hardUnload: [
            "-[WKWebView _killWebContentProcessAndResetState]",
            "-[WKWebView _provisionalWebProcessIdentifier]",
            "-[WKWebsiteDataStore _terminateNetworkProcess]",
        ]
        case .cookieFlush: ["-[WKHTTPCookieStore _flushCookiesToDiskWithCompletionHandler:]"]
        case .resourceLoads: [
            "-[WKWebView _resourceLoadDelegate]",
            "@class _WKResourceLoadInfo",
            "-[_WKResourceLoadInfo resourceLoadID]",
            "-[_WKResourceLoadInfo originalURL]",
            "-[_WKResourceLoadInfo originalHTTPMethod]",
            "-[_WKResourceLoadInfo loadedFromCache]",
            "-[_WKResourceLoadInfo resourceType]",
            "-[<_WKResourceLoadDelegate> webView:resourceLoad:didSendRequest:]",
            "-[<_WKResourceLoadDelegate> webView:resourceLoad:didCompleteWithError:response:]",
        ]
        case .resourceLoadDocuments: ["-[_WKResourceLoadInfo documentID]", "-[_WKResourceLoadInfo parentFrame]"]
        case .resourceLoadRedirects: ["-[<_WKResourceLoadDelegate> webView:resourceLoad:didPerformHTTPRedirection:newRequest:]"]
        case .historyRedirects: [
            "-[WKWebView _historyDelegate]",
            "-[<WKHistoryDelegatePrivate> _webView:didPerformClientRedirectFromURL:toURL:]",
            "-[<WKHistoryDelegatePrivate> _webView:didPerformServerRedirectFromURL:toURL:]",
            "-[<WKHistoryDelegatePrivate> _webView:didUpdateHistoryTitle:forURL:]",
        ]
        case .beforeUnloadPanel: [
            "-[<WKUIDelegatePrivate> _webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:]",
        ]
        case .popupTracking: ["-[WKWebView _activePopupButtonCell]"]
        case .pageAudioMute: ["-[WKWebView _setPageMuted:]", "-[WKWebView _mediaMutedState]"]
        case .popupMenuGate: [
            "-[NSMenu _menuImpl]",
            "@class NSCocoaMenuImpl",
            "-[NSCocoaMenuImpl popUpMenu:atLocation:width:forView:withSelectedItem:withFont:withFlags:withOptions:]",
        ]
        case .mediaDevicesOff: ["-[WKPreferences _mediaDevicesEnabled]"]
        case .printRequests: [
            "-[<WKUIDelegatePrivate> _webView:printFrame:pdfFirstPageSize:completionHandler:]",
        ]
        case .storageAccessPanel: [
            "-[<WKUIDelegatePrivate> _webView:requestStorageAccessPanelForDomain:underCurrentDomain:completionHandler:]",
        ]
        case .storageAccessQuirks: [
            "-[<WKUIDelegatePrivate> _webView:requestStorageAccessPanelForDomain:underCurrentDomain:forQuirkDomains:completionHandler:]",
        ]
        case .fileChooserTypes: ["-[WKOpenPanelParameters _acceptedMIMETypes]", "-[WKOpenPanelParameters _acceptedFileExtensions]"]
        case .pickerRequests: [
            "@class WKColorPopoverMac",
            "-[WKColorPopoverMac initWithFrame:inView:]",
            "@class WKDateTimePicker",
            "-[WKDateTimePicker initWithParams:inView:]",
            "@class WKDataListSuggestionsController",
            "-[WKDataListSuggestionsController initWithInformation:inView:]",
        ]
        case .scriptExceptionMessage: ["extern _WKJavaScriptExceptionMessageErrorKey"]
        case .domPasteRequestsOff, .writeAPIsOff: [
            "@class _WKFeature",
            "-[_WKFeature key]",
            "+[WKPreferences _features]",
            "-[WKPreferences _isEnabledForFeature:]",
            "-[WKPreferences _setEnabled:forFeature:]",
        ]
        case .menuHighlight: ["-[NSMenu highlightItem:]"]
        case .contentRuleListReports: [
            "@class _WKContentRuleListAction",
            "-[_WKContentRuleListAction blockedLoad]",
            "-[<WKNavigationDelegatePrivate> _webView:contentRuleListWithIdentifier:performedAction:forURL:]",
        ]
        }
    }

    /// The launch-probe step that must pass before the feature counts as available, if any.
    public var probeStep: LaunchProbeStep? {
        switch self {
        case .interactionClick: .click
        case .interactionKeyPress: .keyPress
        default: nil
        }
    }

    private static let interactionCore = [
        "@class _WKTextExtractionInteraction",
        "-[_WKTextExtractionInteraction initWithAction:]",
        "-[_WKTextExtractionInteraction action]",
        "@class _WKTextExtractionInteractionResult",
        "-[_WKTextExtractionInteractionResult error]",
        "-[_WKTextExtractionInteractionResult summary]",
        "-[WKWebView _performInteraction:completionHandler:]",
        "-[WKPreferences _textExtractionEnabled]",
    ]

    private static let extractionCore = [
        "@class _WKTextExtractionConfiguration",
        "-[_WKTextExtractionConfiguration outputFormat]",
        "-[_WKTextExtractionConfiguration nodeIdentifierInclusion]",
        "-[_WKTextExtractionConfiguration filterOptions]",
        "-[_WKTextExtractionConfiguration includeRects]",
        "@class _WKTextExtractionResult",
        "-[_WKTextExtractionResult textContent]",
        "-[_WKTextExtractionResult filteredOutAnyText]",
        "-[WKWebView _extractDebugTextWithConfiguration:completionHandler:]",
        "-[WKPreferences _textExtractionEnabled]",
    ]
}
