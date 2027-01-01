import Foundation
import OffstageSPI
import WebKit

/// What a load fetches, as WebKit classifies it (`_WKResourceLoadInfoResourceType`). A main-frame or
/// subframe document is `.document`; an `EventSource` stream is `.other` (tell it by
/// `ResourceLoadEvent.isEventStream`). WebSocket connections never reach the resource-load delegate.
public enum ResourceLoadKind: String, Sendable, Equatable, CaseIterable {
    case applicationManifest, beacon, cspReport, document, image, fetch, font, media, object, ping, script, stylesheet
    case xmlHTTPRequest = "xhr"
    case xslt, other
}

/// One resource load, as `_resourceLoadDelegate` reports it: the main document, subframe documents and
/// every subresource, XHR and fetch included. No bodies.
public struct ResourceLoadEvent: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case sent
        /// A server redirect (`network.resource-load-redirects`): `statusCode` is the redirect's, `method` the one the
        /// next request is sent with (GET after a POST answered 301, 302 or 303; kept after 307 or 308). The event's own
        /// `url` and `method` stay the load's original ones.
        case redirected(statusCode: Int?, method: String)
        /// Finished; `errorDescription` is set when it failed, `statusCode` when HTTP.
        /// `wasCanceled` when the error is a cancellation (an abort, or the page leaving).
        case completed(statusCode: Int?, errorDescription: String?, wasCanceled: Bool)
    }

    public let loadIdentifier: UInt64
    public let url: URL
    public let method: String
    public let isFromCache: Bool
    public let kind: ResourceLoadKind
    /// The request asked for `text/event-stream` (its `Accept` header): an `EventSource`, which stays
    /// open for as long as the page wants. Known only on `.sent`; false on `.completed`.
    public let isEventStream: Bool
    /// The document that issued the load: the same for every load one document makes, new for each
    /// document. A document load carries the id of the document it becomes (measured on macOS 27.3). Nil
    /// when WebKit gives none or `network.resource-load-documents` is unavailable.
    public let documentID: UUID?
    /// True when the main frame issued the load, false for a subframe; nil when
    /// `network.resource-load-documents` is unavailable.
    public let isMainFrame: Bool?
    public let phase: Phase
    /// The request's `Accept` header, on `.sent` (the requests tool sends it again with a GET re-fetch, ofs-xqd.3); nil
    /// otherwise.
    public let accept: String?
    /// The request's headers as WebKit reports them sent, on `.sent` (the requests tool's GET re-fetch sends them again,
    /// ofs-5uz.35); empty otherwise. `Cookie` and `Cookie2` are left out here, so no cookie value is ever held: the
    /// session's store supplies cookies. The values can be credentials (`Authorization`): memory only, never logged.
    public let requestHeaders: [ResourceLoadHeader]
    /// Where a server redirect leads, on `.redirected`; nil otherwise. Chosen by the server: untrusted.
    public let redirectedTo: URL?

    /// Request headers never kept, whatever asks: the cookie store supplies cookies, so a copy of its values is never held.
    public static let unkeptRequestHeaders: Set<String> = ["cookie", "cookie2"]

    public init(loadIdentifier: UInt64, url: URL, method: String, isFromCache: Bool, kind: ResourceLoadKind = .other,
                isEventStream: Bool = false, documentID: UUID? = nil, isMainFrame: Bool? = nil, phase: Phase, accept: String? = nil,
                requestHeaders: [ResourceLoadHeader] = [], redirectedTo: URL? = nil) {
        self.loadIdentifier = loadIdentifier
        self.url = url
        self.method = method
        self.isFromCache = isFromCache
        self.kind = kind
        self.isEventStream = isEventStream
        self.documentID = documentID
        self.isMainFrame = isMainFrame
        self.phase = phase
        self.accept = accept
        self.requestHeaders = requestHeaders.filter { !Self.unkeptRequestHeaders.contains($0.name.lowercased()) }
        self.redirectedTo = redirectedTo
    }
}

/// One header of a request WebKit reported sent (`ResourceLoadEvent.requestHeaders`). Its value may be a credential, so
/// every description prints the name only.
public struct ResourceLoadHeader: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let name: String
    /// As sent. Never logged.
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }

    public var description: String { "\(name): (value not shown)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["name": name], displayStyle: .struct) }
}

/// Receives resource loads from one web view and forwards them as `ResourceLoadEvent`s.
/// Install with `SPIWebView.setResourceLoadObserver(_:)`.
@MainActor
public final class ResourceLoadObserver: NSObject, @MainActor OffstageResourceLoadDelegate {
    private let onEvent: @MainActor (ResourceLoadEvent) -> Void
    /// Whether loads say which document and frame issued them (`network.resource-load-documents`),
    /// as the observer's view (`SPIFeatures`) stood when it was made.
    public let readsDocuments: Bool
    /// Whether server redirects are reported (`network.resource-load-redirects`), as the observer's view stood when it
    /// was made. Without it the redirect callback is withheld from WebKit and no `.redirected` event comes.
    public let readsRedirects: Bool
    /// Private callbacks hidden from WebKit because their feature is unavailable. Fixed at creation.
    nonisolated private let withheldCallbacks: Set<String>

    /// `features` is the view of the web view the observer goes on (`SPIFeatures.of`); the process-wide registry by default.
    public init(features: SPIFeatures = .processWide, onEvent: @escaping @MainActor (ResourceLoadEvent) -> Void) {
        self.onEvent = onEvent
        readsDocuments = features.isUsable(.resourceLoadDocuments)
        readsRedirects = features.isUsable(.resourceLoadRedirects)
        withheldCallbacks = SPIDelegateCallbacks.withheldCallbacks(of: .resourceLoadRedirects, in: features)
    }

    public func webView(_ webView: WKWebView, resourceLoad: _WKResourceLoadInfo, didSend request: URLRequest) {
        let accept = request.value(forHTTPHeaderField: "Accept")
        // Cookie headers are dropped before the event is made (`ResourceLoadEvent.unkeptRequestHeaders`).
        let headers = (request.allHTTPHeaderFields ?? [:])
            .filter { !ResourceLoadEvent.unkeptRequestHeaders.contains($0.key.lowercased()) }
            .map { ResourceLoadHeader(name: $0.key, value: $0.value) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        onEvent(event(for: resourceLoad, isEventStream: accept?.localizedCaseInsensitiveContains("text/event-stream") ?? false,
                      phase: .sent, accept: accept, requestHeaders: headers))
    }

    public func webView(_ webView: WKWebView, resourceLoad: _WKResourceLoadInfo, didPerformHTTPRedirection response: URLResponse,
                        newRequest request: URLRequest) {
        let statusCode = (response as? HTTPURLResponse)?.statusCode
        onEvent(event(for: resourceLoad, isEventStream: false,
                      phase: .redirected(statusCode: statusCode, method: request.httpMethod ?? "GET"), redirectedTo: request.url))
    }

    /// WebKit asks with respondsToSelector: before calling a private callback, so a withheld redirect callback leaves the
    /// tracker with each load's original method, as on a macOS without it.
    override nonisolated public func responds(to selector: Selector!) -> Bool {
        guard let selector, withheldCallbacks.contains(NSStringFromSelector(selector)) else {
            return super.responds(to: selector)
        }
        return false
    }

    public func webView(_ webView: WKWebView, resourceLoad: _WKResourceLoadInfo,
                        didCompleteWithError error: Error?, response: URLResponse?) {
        let statusCode = (response as? HTTPURLResponse)?.statusCode
        let nsError = error as NSError?
        let wasCanceled = nsError.map { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorCancelled } ?? false
        onEvent(event(for: resourceLoad, isEventStream: false,
                      phase: .completed(statusCode: statusCode, errorDescription: error?.localizedDescription, wasCanceled: wasCanceled)))
    }

    private func event(for load: _WKResourceLoadInfo, isEventStream: Bool, phase: ResourceLoadEvent.Phase, accept: String? = nil,
                       requestHeaders: [ResourceLoadHeader] = [], redirectedTo: URL? = nil) -> ResourceLoadEvent {
        var documentID: UUID?
        var isMainFrame: Bool?
        if readsDocuments {
            // WebKit's header types these as NSUUID and _WKFrameHandle; anything else is read as unknown.
            let document: Any? = load.documentID
            documentID = (document as? NSUUID).map { $0 as UUID } ?? (document as? String).flatMap(UUID.init(uuidString:))
            isMainFrame = load.parentFrame == nil
        }
        return ResourceLoadEvent(loadIdentifier: load.resourceLoadID, url: load.originalURL, method: load.originalHTTPMethod,
                                 isFromCache: load.loadedFromCache, kind: ResourceLoadKind(load.resourceType),
                                 isEventStream: isEventStream, documentID: documentID, isMainFrame: isMainFrame, phase: phase,
                                 accept: accept, requestHeaders: requestHeaders, redirectedTo: redirectedTo)
    }
}

private extension ResourceLoadKind {
    init(_ type: _WKResourceLoadInfoResourceType) {
        switch type {
        case .applicationManifest: self = .applicationManifest
        case .beacon: self = .beacon
        case .cspReport: self = .cspReport
        case .document: self = .document
        case .image: self = .image
        case .fetch: self = .fetch
        case .font: self = .font
        case .media: self = .media
        case .object: self = .object
        case .ping: self = .ping
        case .script: self = .script
        case .stylesheet: self = .stylesheet
        case .xmlhttpRequest: self = .xmlHTTPRequest
        case .XSLT: self = .xslt
        case .other: self = .other
        @unknown default: self = .other
        }
    }
}

/// A history change WebKit reports through `_historyDelegate`.
public enum HistoryChange: Sendable, Equatable {
    case clientRedirect(from: URL, to: URL)
    case serverRedirect(from: URL, to: URL)
    case titleUpdated(title: String, url: URL)
}

/// Receives redirects and title updates from one web view. Install with
/// `SPIWebView.setHistoryObserver(_:)`.
@MainActor
public final class HistoryObserver: NSObject, @MainActor OffstageHistoryDelegate {
    private let onChange: @MainActor (HistoryChange) -> Void

    public init(onChange: @escaping @MainActor (HistoryChange) -> Void) {
        self.onChange = onChange
    }

    public func _webView(_ webView: WKWebView, didPerformClientRedirectFrom sourceURL: URL, to destinationURL: URL) {
        onChange(.clientRedirect(from: sourceURL, to: destinationURL))
    }

    public func _webView(_ webView: WKWebView, didPerformServerRedirectFrom sourceURL: URL, to destinationURL: URL) {
        onChange(.serverRedirect(from: sourceURL, to: destinationURL))
    }

    public func _webView(_ webView: WKWebView, didUpdateHistoryTitle title: String, for url: URL) {
        onChange(.titleUpdated(title: title, url: url))
    }
}

/// The base class for Offstage's WKUIDelegate. It answers WebKit's private UI callbacks without showing anything:
///
/// - the beforeunload panel: WebKit only fires `beforeunload` when the delegate implements it
///   (harness/fixtures/notes/beforeunload.md); subclasses decide with `shouldLeavePage(message:frame:)`;
/// - `window.print()` (`dialogs.print`, ofs-5uz.15): completed at once with nothing printed; subclasses hear of it
///   through `didRefusePrint(in:)`. Without the callback WebKit also completes at once, silently (measured:
///   NativeSurfaceTests.printWithCallbackWithheld);
/// - `document.requestStorageAccess()` (`permissions.storage-access-panel`, `permissions.storage-access-quirks`):
///   refused at once; subclasses hear of it through `didRefuseStorageAccess(in:requestingDomain:currentDomain:)`.
///   Without the callbacks WebKit would show its own prompt.
///
/// Subclasses add the public WKUIDelegate methods.
@MainActor
open class HiddenUIDelegate: NSObject, OffstageUIDelegate {
    /// The features whose private callbacks this class implements.
    public static let callbackFeatures: [SPIFeature] = [.beforeUnloadPanel, .printRequests, .storageAccessPanel, .storageAccessQuirks]

    /// Private callbacks hidden from WebKit because their feature is unavailable. Fixed at
    /// creation: no launch-probe step decides these features.
    nonisolated private let withheldCallbacks: Set<String>

    /// `features` is the view of the web views the delegate serves (`SPIFeatures`); the process-wide registry by default.
    public init(features: SPIFeatures = .processWide) {
        withheldCallbacks = Self.callbackFeatures.reduce(into: Set<String>()) {
            $0.formUnion(SPIDelegateCallbacks.withheldCallbacks(of: $1, in: features))
        }
        super.init()
    }

    override public convenience init() {
        self.init(features: .processWide)
    }

    /// Decides a beforeunload prompt. The default leaves, as a user pressing Leave would.
    open func shouldLeavePage(message: String, frame: WKFrameInfo) -> Bool {
        true
    }

    public func _webView(_ webView: WKWebView, runBeforeUnloadConfirmPanelWithMessage message: String,
                         initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        completionHandler(shouldLeavePage(message: message, frame: frame))
    }

    // MARK: Print (ofs-5uz.15)

    /// A page called `window.print()`: nothing was printed and no panel shown. The default does nothing more.
    open func didRefusePrint(in webView: WKWebView) {}

    /// The page's process waits for this answer (WebKit sends PrintFrame synchronously), so it comes at once. Printing
    /// nothing is WebKit's own answer when the delegate has no print callback; this one only adds the report.
    public func _webView(_ webView: WKWebView, printFrame frame: Any, pdfFirstPageSize size: CGSize,
                         completionHandler: @escaping () -> Void) {
        completionHandler()
        didRefusePrint(in: webView)
    }

    // MARK: Storage access (ofs-5uz.15)

    /// A cross-site frame asked for storage access and was refused. The default does nothing more. `quirkDomains` counts
    /// the further domains of a several-domain (quirk) request.
    open func didRefuseStorageAccess(in webView: WKWebView, requestingDomain: String, currentDomain: String, quirkDomains: Int) {}

    public func _webView(_ webView: WKWebView, requestStorageAccessPanelForDomain requestingDomain: String,
                         underCurrentDomain currentDomain: String, completionHandler: @escaping (Bool) -> Void) {
        completionHandler(false)
        didRefuseStorageAccess(in: webView, requestingDomain: requestingDomain, currentDomain: currentDomain, quirkDomains: 0)
    }

    public func _webView(_ webView: WKWebView, requestStorageAccessPanelForDomain requestingDomain: String,
                         underCurrentDomain currentDomain: String, forQuirkDomains quirkDomains: [AnyHashable: Any],
                         completionHandler: @escaping (Bool) -> Void) {
        completionHandler(false)
        didRefuseStorageAccess(in: webView, requestingDomain: requestingDomain, currentDomain: currentDomain,
                               quirkDomains: quirkDomains.count)
    }

    /// WebKit asks with respondsToSelector: before calling a private callback, so a withheld
    /// callback leaves WebKit's own behavior: pages navigate away without beforeunload, and print nothing, as on a macOS
    /// without them; a withheld storage access callback brings back WebKit's prompt.
    override nonisolated open func responds(to selector: Selector!) -> Bool {
        guard let selector, withheldCallbacks.contains(NSStringFromSelector(selector)) else {
            return super.responds(to: selector)
        }
        return false
    }
}

/// Decides which private delegate callbacks are hidden from WebKit.
@MainActor
enum SPIDelegateCallbacks {
    /// The feature's callback selectors when the feature is unavailable in `features`; empty otherwise.
    static func withheldCallbacks(of feature: SPIFeature, in features: SPIFeatures) -> Set<String> {
        guard !features.isUsable(feature) else { return [] }
        return Set(feature.delegateCallbacks)
    }
}

extension SPIFeature {
    /// The private delegate callbacks the feature names, as selector names: what a delegate answers for it. Tests check a
    /// delegate's `responds(to:)` with these, so no private name is spelled outside the SPI targets.
    public var delegateCallbacks: [String] {
        requiredSymbols.compactMap { identifier in
            SPISymbolTable.declaration(identifier).flatMap { $0.kind == .delegateCallback ? $0.name : nil }
        }
    }
}
