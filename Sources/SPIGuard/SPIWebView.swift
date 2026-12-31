import AppKit
import OffstageSPI
import WebKit

/// Guarded private calls on one web view. Each method checks its feature first, in the view the web view carries
/// (`SPIFeatures.of`, the process-wide `SPIRegistry` unless an engine attached its own), and throws `SPIError.unavailable`
/// rather than touching a missing or disabled selector.
@MainActor
public struct SPIWebView {
    public let webView: WKWebView
    /// The availability this web view's guards read, as it was attached when this value was made.
    public let features: SPIFeatures

    public init(_ webView: WKWebView) {
        self.webView = webView
        features = SPIFeatures.of(webView)
    }

    // MARK: Input

    /// Sends one interaction through `_performInteraction:completionHandler:`.
    public func perform(_ request: InteractionRequest, timeout: Duration = .seconds(5)) async throws(SPIError) -> InteractionOutcome {
        try features.require(request.feature)
        let interaction = makeInteraction(request)
        let includesBounds = features.isUsable(.interactionByNode)
        let result: Result<InteractionOutcome, SPIError> = try await awaitCallback("interaction", timeout: timeout) { done in
            webView.offstagePerformInteraction(interaction) { result in
                if let error = result.error {
                    done(.failure(.webKitFailure(operation: "interaction", message: error.localizedDescription)))
                } else {
                    done(.success(InteractionOutcome(summary: result.summary,
                                                     interactedElementBounds: includesBounds ? result.interactedElementBounds : nil)))
                }
            }
        }
        return try result.get()
    }

    /// Hover for the NSEvent route: `_simulateMouseMove:` with a mouse-moved event in window
    /// coordinates.
    public func simulateMouseMove(_ event: NSEvent) throws(SPIError) {
        try features.require(.simulatedMouseMove)
        webView._simulateMouseMove(event)
    }

    // MARK: Reading

    /// Runs `_extractDebugTextWithConfiguration:` and returns the result, which can also map
    /// its node ids to JS handles. `additionalFrames` brings cross-origin frames in.
    /// `clientAttributes` tags nodes in the JSON output (`read.client-attributes`): each handle must
    /// come from a content world that may create handles, such as the reader script's.
    /// `targetNode` extracts only that node's subtree (`read.target-node`): with a handle from such a
    /// world, the element's own node carries its uid when it counts as interactive (ofs-vhe.8's
    /// identity check, `NodeIdentity`).
    public func extractText(_ request: ExtractionRequest, additionalFrames: [WKFrameInfo] = [],
                            clientAttributes: [ExtractionClientAttribute] = [], targetNode: WKJSHandle? = nil,
                            timeout: Duration = .seconds(8)) async throws(SPIError) -> TextExtraction {
        try features.require(.textExtraction)
        if !additionalFrames.isEmpty { try features.require(.frameExtraction) }
        if !clientAttributes.isEmpty { try features.require(.clientAttributes) }
        if targetNode != nil { try features.require(.targetNode) }
        let (configuration, applied) = makeExtractionConfiguration(request, additionalFrames: additionalFrames)
        for attribute in clientAttributes {
            configuration.offstageAddClientAttribute(attribute.name, value: attribute.value, forNode: attribute.node)
        }
        if let targetNode { configuration.targetNodeHandle = targetNode }
        let skipped = Set(request.switches.keys).subtracting(applied.keys)
        return try await awaitCallback("text extraction", timeout: timeout) { done in
            webView.offstageExtractDebugText(configuration) { result in
                MainActor.assumeIsolated { done(TextExtraction(result, features: features, appliedSwitches: applied, skippedSwitches: skipped)) }
            }
        }
    }

    /// WebKit's selector path for `node` (a handle from `TextExtraction.handle`), as the JSON text
    /// `{"version":1,"selectors":[[...]]}`, or nil when WebKit has none (a node in a subframe). The
    /// reader script resolves it in its private world: the uid join's fallback (`read.selector-path`).
    public func selectorPath(for node: WKJSHandle, timeout: Duration = .seconds(3)) async throws(SPIError) -> String? {
        try features.require(.selectorPath)
        let box: DataBox = try await awaitCallback("selector path", timeout: timeout) { done in
            webView.offstageSelectorPathData(node) { data in
                MainActor.assumeIsolated { done(DataBox(data: data)) }
            }
        }
        return box.data.flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: Frames

    /// Maps `rect` in `frame`'s viewport to the main frame's viewport.
    public func convertRect(_ rect: CGRect, from frame: WKFrameInfo, timeout: Duration = .seconds(3)) async throws(SPIError) -> CGRect {
        try features.require(.frameRectConversion)
        let result: Result<CGRect, SPIError> = try await awaitCallback("rect conversion", timeout: timeout) { done in
            webView.offstageConvertRect(rect, from: frame) { converted, error in
                done(error.map { .failure(.webKitFailure(operation: "rect conversion", message: $0.localizedDescription)) } ?? .success(converted))
            }
        }
        return try result.get()
    }

    // MARK: Hosting

    /// Turns window occlusion detection on or off. Off makes an offscreen window's page render.
    public func setOcclusionDetectionEnabled(_ isEnabled: Bool) throws(SPIError) {
        try features.require(.occlusionControl)
        webView._windowOcclusionDetectionEnabled = isEnabled
    }

    /// Whether window occlusion detection is on (WebKit's default), for the hosting switch's checks (ofs-3jg.3).
    public func isOcclusionDetectionEnabled() throws(SPIError) -> Bool {
        try features.require(.occlusionControl)
        return webView._windowOcclusionDetectionEnabled
    }

    // MARK: Audio

    /// Mutes or unmutes the page's audio. Only the audio bit changes; capture muting stays as
    /// WebKit has it. The state belongs to the page, so it survives navigations.
    public func setPageAudioMuted(_ isMuted: Bool) throws(SPIError) {
        try features.require(.pageAudioMute)
        var state = webView._mediaMutedState
        if isMuted { state.insert(.audioMuted) } else { state.remove(.audioMuted) }
        webView._setPageMuted(state)
    }

    /// Whether WebKit reports the page's audio as muted.
    public func isPageAudioMuted() throws(SPIError) -> Bool {
        try features.require(.pageAudioMute)
        return webView._mediaMutedState.contains(.audioMuted)
    }

    // MARK: Processes

    /// The pid of the page's WebContent process (0 before the first load).
    public func webContentProcessIdentifier() throws(SPIError) -> pid_t {
        try features.require(.processInfo)
        return webView._webProcessIdentifier
    }

    /// The pid of the process a provisional navigation is loading in; 0 when there is none.
    public func provisionalWebContentProcessIdentifier() throws(SPIError) -> pid_t {
        try features.require(.hardUnload)
        return webView._provisionalWebProcessIdentifier
    }

    /// Ends the page's WebContent process, and the provisional one if a navigation has one, at once:
    /// the hard tier of unload. WebKit kills the process, shuts its proxy down and tells the page
    /// (`webViewWebContentProcessDidTerminate`, so detach the delegate first if that is unwanted); the
    /// page is not reloaded. Every other page in the process ends too, so check first that none is
    /// someone else's (`SPIProcesses.webViewsByWebContentProcess`).
    ///
    /// Not `_killWebContentProcess`: on macOS 27.3 it left the process running with no termination
    /// callback, in the test runner and in the app, and once the page closed WebKit reaped it about a
    /// second late in the app, and not within 8 s in the test runner (ofs-vhe.28).
    public func terminateWebContentProcess() throws(SPIError) {
        try features.require(.hardUnload)
        webView._killWebContentProcessAndResetState()
    }

    // MARK: Observers

    /// Installs (or with nil, removes) a resource-load observer. WebKit holds it weakly, so the
    /// caller keeps it alive.
    public func setResourceLoadObserver(_ observer: ResourceLoadObserver?) throws(SPIError) {
        try features.require(.resourceLoads)
        webView._resourceLoadDelegate = observer
    }

    /// Installs (or with nil, removes) a history observer. WebKit holds it weakly.
    public func setHistoryObserver(_ observer: HistoryObserver?) throws(SPIError) {
        try features.require(.historyRedirects)
        webView._historyDelegate = observer
    }

    // MARK: Builders

    private func makeInteraction(_ request: InteractionRequest) -> _WKTextExtractionInteraction {
        let interaction = _WKTextExtractionInteraction(action: request.action.webKitAction)
        if let nodeIdentifier = request.nodeIdentifier { interaction.nodeIdentifier = nodeIdentifier }
        if let location = request.location { interaction.location = location }
        if let text = request.text { interaction.text = text }
        if request.replacesAll { interaction.replaceAll = true }
        if let scrollDelta = request.scrollDelta { interaction.scrollDelta = scrollDelta }
        return interaction
    }

    /// The configuration, and the switches it set: each only when its feature is usable.
    private func makeExtractionConfiguration(_ request: ExtractionRequest, additionalFrames: [WKFrameInfo])
        -> (_WKTextExtractionConfiguration, [ExtractionSwitch: Bool]) {
        let configuration = _WKTextExtractionConfiguration()
        configuration.outputFormat = request.format.webKitFormat
        configuration.nodeIdentifierInclusion = request.nodeIdentifiers.webKitInclusion
        configuration.filterOptions = request.appliesFilters ? .all : []
        configuration.includeRects = request.includesRects
        if !additionalFrames.isEmpty { configuration.additionalFrames = additionalFrames }
        var applied: [ExtractionSwitch: Bool] = [:]
        for (option, isOn) in request.switches where features.isUsable(option.feature) {
            switch option {
            case .clippedContent: configuration.includeClippedContent = isOn
            case .skipsNearlyTransparentContent: configuration.skipNearlyTransparentContent = isOn
            case .accessibilityAttributes: configuration.includeAccessibilityAttributes = isOn
            case .tagNames: configuration.includeTagName = isOn
            case .urls: configuration.includeURLs = isOn
            }
            applied[option] = isOn
        }
        return (configuration, applied)
    }
}

/// The result of one text extraction: the text, and node-id lookups against this snapshot.
@MainActor
public final class TextExtraction {
    private let result: _WKTextExtractionResult
    /// The availability of the web view that made it, for the node-handle lookup.
    private let features: SPIFeatures

    /// The request's switches this extraction set, with their values.
    public let appliedSwitches: [ExtractionSwitch: Bool]
    /// The request's switches it could not set because their feature is unavailable: the output has
    /// WebKit's default for them.
    public let skippedSwitches: Set<ExtractionSwitch>

    init(_ result: _WKTextExtractionResult, features: SPIFeatures, appliedSwitches: [ExtractionSwitch: Bool] = [:],
         skippedSwitches: Set<ExtractionSwitch> = []) {
        self.result = result
        self.features = features
        self.appliedSwitches = appliedSwitches
        self.skippedSwitches = skippedSwitches
    }

    /// The extracted page in the requested format.
    public var text: String { result.textContent }

    /// True when WebKit's filters removed some text.
    public var filteredOutAnyText: Bool { result.filteredOutAnyText }

    /// Maps a `uid` from this extraction (or a search text) to a public JS handle, or nil when
    /// nothing matches.
    public func handle(forNodeIdentifier nodeIdentifier: String?, searchText: String? = nil,
                       timeout: Duration = .seconds(3)) async throws(SPIError) -> WKJSHandle? {
        try features.require(.nodeHandle)
        let box: HandleBox = try await awaitCallback("node handle lookup", timeout: timeout) { done in
            result.offstageRequestHandle(forNodeIdentifier: nodeIdentifier, searchText: searchText) { handle in
                MainActor.assumeIsolated { done(HandleBox(handle: handle)) }
            }
        }
        return box.handle
    }
}

/// One client attribute for `SPIWebView.extractText`: the extraction adds `name: value` to the JSON
/// entry of the node behind `node`.
public struct ExtractionClientAttribute {
    public let name: String
    public let value: String
    public let node: WKJSHandle

    public init(name: String, value: String, node: WKJSHandle) {
        self.name = name
        self.value = value
        self.node = node
    }
}

private struct DataBox: Sendable {
    let data: Data?
}

/// Carries a main-actor JS handle across the completion-handler boundary.
@MainActor
private final class HandleBox: Sendable {
    let handle: WKJSHandle?
    init(handle: WKJSHandle?) { self.handle = handle }
}

// MARK: - Mapping to WebKit's enums

private extension InteractionRequest.Action {
    var webKitAction: _WKTextExtractionAction {
        switch self {
        case .click: .click
        case .hover: .hover
        case .keyPress: .keyPress
        case .textInput: .textInput
        case .selectMenuItem: .selectMenuItem
        case .scroll: .scroll
        }
    }
}

private extension ExtractionRequest.Format {
    var webKitFormat: _WKTextExtractionOutputFormat {
        switch self {
        case .textTree: .textTree
        case .html: .HTML
        case .markdown: .markdown
        case .json: .JSON
        case .plainText: .plainText
        }
    }
}

private extension ExtractionRequest.NodeIdentifiers {
    var webKitInclusion: _WKTextExtractionNodeIdentifierInclusion {
        switch self {
        case .none: .none
        case .editableOnly: .editableOnly
        case .interactive: .interactive
        case .allContainers: .allContainers
        }
    }
}
