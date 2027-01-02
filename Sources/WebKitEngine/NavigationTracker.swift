import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// One tab's WKNavigationDelegate: completes navigation waits and reports page events.
///
/// A navigation is followed from its first callback to its last: redirects are collected, the
/// main document's HTTP status is read from the response policy callback, and the wait ends on
/// finish (success, or an error for a 4xx or 5xx page) or on failure. Everything runs on the
/// main actor, in the order WebKit calls it, so no callback needs a timer.
@MainActor
final class NavigationTracker: ContentRuleListReportingDelegate {
    /// What a finished navigation learned along the way.
    struct Report: Sendable, Equatable {
        var statusCode: Int?
        var redirectedFrom: [URL]
    }

    typealias Completion = @Sendable (Result<Report, EngineError>) -> Void

    /// One main-frame navigation in flight.
    private final class Record {
        let navigation: WKNavigation
        var completion: Completion?
        var lastURL: URL?
        var statusCode: Int?
        var redirectedFrom: [URL] = []
        var didCommit = false
        var didStart = false
        /// The wait ended on a policy decision (a 204 or a download). WebKit may still report the
        /// canceled load as a failure afterward; that callback is ignored.
        var isSettled = false
        /// What the wait ends with once WebKit has reported the canceled load.
        var settledResult: Result<Report, EngineError>?
        /// Waits on the next load (`watchNextLoad`) that this navigation turned out to be.
        var followers: [NextLoad] = []

        init(_ navigation: WKNavigation) { self.navigation = navigation }

        var report: Report { Report(statusCode: statusCode, redirectedFrom: redirectedFrom) }
    }

    private let tab: TabID
    private let emit: EventSink
    /// Called on every main-frame commit, back-forward restores from the page cache included: the reader bridge's
    /// document counter (`ReaderBridge.mainFrameCommitted`) and the tab's fill lock (`WebKitTab.noteMainFrameCommit`).
    var onMainFrameCommit: (@MainActor () -> Void)?
    /// Called for every document response WebKit lets into a frame below the main frame, before that frame can commit the
    /// document: a provider-resolved secret fill bound to a subframe counts them (`WebKitTab.subframeResponses`).
    var onSubframeResponse: (@MainActor () -> Void)?
    /// The tab's downloads (ofs-xqd.7): a main-frame response WebKit would download is saved while this is set and enabled.
    var downloads: TabDownloads?
    /// Called when the page's web content process ends (a crash, or `killWebContentProcess`). The tab's handler ends the
    /// tracker's waits (`endForProcessEnd`).
    var onWebContentProcessTerminated: (@MainActor () -> Void)?
    /// The session's read-only switch (ofs-5uz.32): while it is on, a navigation that writes is canceled here, and the
    /// loads its rule list blocked are reported.
    weak var readOnly: ReadOnlyMode?
    private var records: [ObjectIdentifier: Record] = [:]
    /// The navigation whose provisional load is current: response callbacks do not name one.
    private var provisional: Record?

    /// `features` is the SPI view of the tab's web view (`SPIFeatures.of`), which decides whether the rule list's reports
    /// are heard.
    init(tab: TabID, features: SPIFeatures = .processWide, emit: @escaping EventSink) {
        self.tab = tab
        self.emit = emit
        super.init(features: features)
    }

    // MARK: Waiting

    /// Calls `completion` once when `navigation` finishes or fails. `requestedURL` is where the
    /// navigation was asked to go, so the first redirect can name where it came from.
    func wait(for navigation: WKNavigation, requestedURL: URL?, completion: @escaping Completion) {
        let record = record(for: navigation)
        record.completion = completion
        record.lastURL = record.lastURL ?? requestedURL
    }

    /// Whether the navigation has committed: its page is on screen even if it is still loading.
    func didCommit(_ navigation: WKNavigation) -> Bool {
        records[ObjectIdentifier(navigation)]?.didCommit ?? false
    }

    /// Whether a main-frame load WebKit began for a navigation is still uncommitted: the page is about to replace its
    /// document unless the load fails, is canceled by policy or turns into a download. A load WebKit starts with no
    /// navigation is not seen here.
    var hasUncommittedLoad: Bool {
        guard let provisional else { return false }
        return !provisional.didCommit && !provisional.isSettled
    }

    /// Whether WebKit began or committed a load for the navigation. A same-document history
    /// move does neither.
    func hasProgress(_ navigation: WKNavigation) -> Bool {
        guard let record = records[ObjectIdentifier(navigation)] else { return false }
        return record.didStart || record.didCommit
    }

    /// Drops a wait that ended another way, so its record does not outlive the call.
    func forget(_ navigation: WKNavigation) {
        records.removeValue(forKey: ObjectIdentifier(navigation))
    }

    /// What the navigation learned so far, for a wait that ended on its timeout.
    func report(for navigation: WKNavigation) -> Report {
        records[ObjectIdentifier(navigation)]?.report ?? Report(statusCode: nil, redirectedFrom: [])
    }

    // MARK: The next load, whoever starts it

    /// A wait on the first main-frame load that begins after `watchNextLoad`, started by the page
    /// itself (a form a dialog answer submits; ofs-vhe.27) or by anything else. The tracker fills it
    /// in on the main actor, in callback order, so nothing is missed between the start and the wait.
    @MainActor
    final class NextLoad {
        fileprivate(set) var didStart = false
        fileprivate(set) var didCommit = false
        /// How the load ended; nil while it runs.
        fileprivate(set) var result: Result<Report, EngineError>?
        /// The navigation, for its report on a timeout; nil for a load WebKit started with none.
        fileprivate(set) var navigation: WKNavigation?
        private var startHandlers: [@MainActor () -> Void] = []
        private var endHandlers: [@MainActor () -> Void] = []

        /// Calls `handler` once the load has begun, or the wait has ended without one (its tab
        /// closed, `endForClosedTab`): now, if either has happened.
        func whenStarted(_ handler: @escaping @MainActor () -> Void) {
            if didStart || result != nil { handler() } else { startHandlers.append(handler) }
        }

        /// Calls `handler` once the load has ended: now, if it already has.
        func whenEnded(_ handler: @escaping @MainActor () -> Void) {
            if result != nil { handler() } else { endHandlers.append(handler) }
        }

        fileprivate func start(_ navigation: WKNavigation?) {
            didStart = true
            self.navigation = navigation
            let handlers = startHandlers
            startHandlers.removeAll()
            for handler in handlers { handler() }
        }

        fileprivate func end(_ outcome: Result<Report, EngineError>) {
            guard result == nil else { return }
            result = outcome
            let handlers = startHandlers + endHandlers
            startHandlers.removeAll()
            endHandlers.removeAll()
            for handler in handlers { handler() }
        }
    }

    /// Waits not yet started: the next main-frame load claims them all.
    private var nextLoads: [NextLoad] = []
    /// Started waits on a load WebKit began with no navigation object: the next such finish or failure ends them.
    private var untrackedLoads: [NextLoad] = []

    /// Starts watching for the next main-frame load. Call `stopWatching` if none is wanted any more.
    func watchNextLoad() -> NextLoad {
        let load = NextLoad()
        nextLoads.append(load)
        return load
    }

    /// Stops a wait that has not started, so it does not claim a later load.
    func stopWatching(_ load: NextLoad) {
        nextLoads.removeAll { $0 === load }
    }

    /// Hands the waits not yet started to the load that just began.
    private func claimNextLoads(for navigation: WKNavigation?, record: Record?) {
        guard !nextLoads.isEmpty else { return }
        let claimed = nextLoads
        nextLoads.removeAll()
        if let record { record.followers += claimed } else { untrackedLoads += claimed }
        for load in claimed { load.start(navigation) }
    }

    /// Ends every wait, started or not, with `error`: next-load watches and `navigate`'s own waits.
    /// The tab calls this as it closes: once its delegate is detached WebKit reports nothing more, so
    /// a wait left open would run to its timeout, and the call waiting on it would hold the tab and its
    /// web view (and so the page's process) until then. A navigate a held dialog interrupted is still
    /// waiting here after its caller got `blockedByDialog` (ofs-vhe.28).
    ///
    /// For a closing tab only: it also forgets every navigation record and the provisional one, so a
    /// live tab that called it would lose track of the loads WebKit is still running.
    func endForClosedTab(with error: EngineError) {
        endEveryWait(with: error)
    }

    /// Ends every wait as `endForClosedTab` does, when the page's web content process ended on its own (ofs-3jg.13): WebKit
    /// then reports neither a finish nor a failure for the load that process was running, provisional or committed and still
    /// loading (only `webViewWebContentProcessDidTerminate` comes), so a wait left open would run to its timeout. No load of
    /// the ended process goes on, so forgetting its records loses nothing; the next load starts afresh.
    func endForProcessEnd(with error: EngineError) {
        endEveryWait(with: error)
    }

    private func endEveryWait(with error: EngineError) {
        let ended = nextLoads + untrackedLoads + records.values.flatMap(\.followers)
        let waiting = records.values.compactMap(\.completion)
        nextLoads.removeAll()
        untrackedLoads.removeAll()
        for record in records.values {
            record.followers.removeAll()
            record.completion = nil
        }
        records.removeAll()
        provisional = nil
        for load in ended { load.end(.failure(error)) }
        for completion in waiting { completion(.failure(error)) }
    }

    private func endUntrackedLoads(with outcome: Result<Report, EngineError>) {
        let ended = untrackedLoads
        untrackedLoads.removeAll()
        for load in ended { load.end(outcome) }
    }

    // MARK: Delegate

    // WebKit passes a nil navigation for a load it starts on its own. Seen on macOS 27.3: the
    // about:blank popup a page opens with window.open('') and writes into (PopupTabTests). No wait
    // can be on such a load, so it gets its events and no record. Without a record its HTTP status
    // is not kept, so its finish is never reported as a 4xx or 5xx failure; the only such load
    // seen is about:blank, which has no status.

    /// The schemes of the navigations refused because WebKit cannot load them (`NavigationSchemePolicy`), oldest first, at
    /// most `refusedSchemeLimit`; for tests and diagnostics, never an address.
    private(set) var refusedSchemes: [String] = []
    static let refusedSchemeLimit = 32

    /// Every navigation of the tab, its frames and the new windows it asks for: what WebKit loads goes ahead as WebKit's
    /// default would let it, and an address WebKit cannot load (another app's link, `offstage:`) is refused here, so it
    /// never reaches `NSWorkspace` and Launch Services (`NavigationSchemePolicy`).
    @objc(webView:decidePolicyForNavigationAction:decisionHandler:)
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let decision = NavigationSchemePolicy.decide(navigationAction, in: webView)
        if decision == .refuse, refusedSchemes.count < Self.refusedSchemeLimit {
            refusedSchemes.append(navigationAction.request.url?.scheme?.lowercased() ?? "")
        }
        // The local network fence (ofs-1r4): a public page's navigation to a local address, in any frame or for a new window.
        if decision != .refuse, refusesLocalNetwork(navigationAction) {
            decisionHandler(.cancel)
            return
        }
        // Read-only (ofs-5uz.32): any method but GET or HEAD, in any frame or for a new window, a redirect's re-ask included.
        if decision != .refuse, readOnly?.refusesWrite(navigationAction, in: tab) == true {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(NavigationSchemePolicy.policy(decision))
    }

    /// A content rule list blocked a load (`network.content-rule-list-reports`): the read-only switch reports its own, and the
    /// local network list's are counted.
    override func contentRuleList(_ identifier: String, blockedLoadOf url: URL, in webView: WKWebView) {
        if identifier.hasPrefix(LocalNetworkRules.identifier) { localNetworkBlockedLoads += 1 }
        readOnly?.ruleListBlocked(url, list: identifier, in: tab)
    }

    // MARK: The local network fence (ofs-1r4, `LocalNetworkPolicy`)

    /// What counts as the local network for this tab's checks: the product's lists; a test sets its own.
    var localNetwork = LocalNetworkRules.Targets.product
    /// The navigations Offstage started itself, held weakly: one of them, or a redirect of one, goes ahead.
    private let ownNavigations = NSHashTable<WKNavigation>.weakObjects()
    /// The main frame's address at its last commit: the top-level page the fence judges.
    private(set) var committedPageURL: URL?
    /// Told of each refusal, with how the page asked (ofs-4h1): the session queues it as a notice, which names no address.
    /// The attempt's address goes only to the person's question (ofs-e3o), which names its host.
    var onLocalNavigationRefused: (@MainActor (LocalNavigationRefusal, LocalNavigationAttempt) -> Void)?
    /// Whether the person allowed a local host for the rest of the session (Allow for This Session, ofs-e3o): the fence lets
    /// a navigation to it through. Nil allows none.
    var allowsLocalHost: (@MainActor (String) -> Bool)?
    /// The routes of the navigations the fence refused, oldest first, at most `refusedSchemeLimit`; never an address.
    private(set) var localNetworkRefusals: [LocalNetworkPolicy.Route] = []
    /// Loads the local network rule list blocked, as WebKit reported them (only while `hearsRuleListReports`).
    private(set) var localNetworkBlockedLoads = 0

    /// Marks a navigation Offstage started (a load, a history move, a reload), so the fence lets it and its redirects through.
    func noteOwnNavigation(_ navigation: WKNavigation?) {
        if let navigation { ownNavigations.add(navigation) }
    }

    /// Whether the fence refuses `action` (`LocalNetworkPolicy`); a refusal is counted.
    func refusesLocalNetwork(_ action: WKNavigationAction) -> Bool {
        let route = LocalNetworkPolicy.route(of: action)
        let isOwn = action.mainFrameNavigation.map { ownNavigations.contains($0) } ?? false
        let sourcePage = LocalNetworkPolicy.sourcePage(of: action)
        let allows = allowsLocalHost
        guard LocalNetworkPolicy.refuses(destination: action.request.url, route: route, navigationType: action.navigationType,
                                         isOwn: isOwn, topPage: committedPageURL, sourcePage: sourcePage, targets: localNetwork,
                                         isAllowedHost: { allows?($0) ?? false }) else { return false }
        if localNetworkRefusals.count < Self.refusedSchemeLimit { localNetworkRefusals.append(route) }
        onLocalNavigationRefused?(LocalNavigationRefusal(tab: tab, kinds: [LocalNetworkPolicy.kind(route: route, navigationType: action.navigationType)]),
                                  LocalNavigationAttempt(destination: action.request.url, page: committedPageURL, sourcePage: sourcePage))
        return true
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard let navigation else {
            // A response that follows belongs to this load, not to an earlier navigation's record.
            provisional = nil
            claimNextLoads(for: nil, record: nil)
            return
        }
        records = records.filter { !$0.value.isSettled }
        let record = record(for: navigation)
        record.didStart = true
        record.lastURL = record.lastURL ?? webView.url
        provisional = record
        claimNextLoads(for: navigation, record: record)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard let navigation else { return }
        let record = record(for: navigation)
        guard let destination = webView.url else { return }
        if let origin = record.lastURL, origin != destination {
            record.redirectedFrom.append(origin)
            emit(.redirected(tab, from: origin, to: destination))
        }
        record.lastURL = destination
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        guard navigationResponse.isForMainFrame else {
            onSubframeResponse?()
            return .allow
        }
        let http = navigationResponse.response as? HTTPURLResponse
        if let http { provisional?.statusCode = http.statusCode }
        if let download = BlockedDownload(navigationResponse) {
            if downloads?.isEnabled == true {
                // A download is not a page: the navigation ends here with the tab where it was, as for a 204, and the
                // file is saved by `navigationResponse(_:didBecome:)` (ofs-xqd.7).
                settle(provisional, webView: webView, failing: nil)
                return .download
            }
            settle(provisional, webView: webView, failing: download.error)
            return .cancel
        }
        if let status = http?.statusCode, status == 204 || status == 205 {
            // No content: the page stays as it is and WebKit reports nothing more.
            settle(provisional, webView: webView, failing: nil)
            return .cancel
        }
        return .allow
    }

    // MARK: Downloads (ofs-xqd.7)

    @objc(webView:navigationResponse:didBecomeDownload:)
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        adopt(download, sourceURL: navigationResponse.response.url)
    }

    @objc(webView:navigationAction:didBecomeDownload:)
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        adopt(download, sourceURL: navigationAction.request.url)
    }

    private func adopt(_ download: WKDownload, sourceURL: URL?) {
        guard let downloads else {
            download.cancel { _ in }
            return
        }
        downloads.adopt(download, sourceURL: sourceURL)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committedPageURL = webView.url
        if let navigation {
            let record = record(for: navigation)
            record.didCommit = true
            for load in record.followers { load.didCommit = true }
        } else {
            for load in untrackedLoads { load.didCommit = true }
        }
        onMainFrameCommit?()
        emit(.navigationCommitted(tab, url: webView.url))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let navigation else {
            endUntrackedLoads(with: .success(Report(statusCode: nil, redirectedFrom: [])))
            return emit(.navigationFinished(tab, url: webView.url))
        }
        let record = record(for: navigation)
        if let status = record.statusCode, status >= 400 {
            let message = NavigationErrors.describe(statusCode: status, url: webView.url)
            emit(.navigationFailed(tab, url: webView.url, message: message))
            complete(record, with: .failure(.httpStatus(status, url: webView.url, message: message)))
        } else {
            emit(.navigationFinished(tab, url: webView.url))
            complete(record, with: .success(record.report))
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        fail(navigation, webView: webView, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        fail(navigation, webView: webView, error: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onWebContentProcessTerminated?()
    }

    // MARK: Authentication challenges (ofs-5uz.15)

    /// Where HTTP sign-in and client-certificate requests are reported; set by the tab.
    var surfaces: SurfaceReports.Reporter?

    /// Every authentication challenge of the tab's loads, subresources and frames included. Server trust keeps WebKit's
    /// default handling. HTTP sign-in and client certificates get no credentials and are reported
    /// (`HTTPAuthenticationPolicy`): Offstage answers at once with no credential, and looks up no password, identity or
    /// stored credential to answer with (no Offstage source calls a keychain or credential storage API;
    /// NativeSurfaceTests.noCredentialLookups). What WebKit's network process does before it asks, or after the answer, is
    /// WebKit's (docs/architecture.md, "Native UI surfaces", gaps). Without this method WebKit would use default handling,
    /// the path that may consult stored credentials and, for a client certificate, the keychain's identities.
    @objc(webView:didReceiveAuthenticationChallenge:completionHandler:)
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let decision = HTTPAuthenticationPolicy.decide(method: space.authenticationMethod, realm: space.realm, host: space.host,
                                                       isProxy: space.isProxy())
        completionHandler(decision.disposition, nil)
        // Reported once per challenge chain: a retry after a failure is the same request.
        if let surface = decision.surface, challenge.previousFailureCount == 0 {
            surfaces?.report(surface)
        }
    }

    // MARK: Completion

    /// Ends a navigation from the response policy, before WebKit would report anything: `error`
    /// is its failure, or nil for a success that leaves the page unchanged. The wait ends when
    /// WebKit reports the canceled load, which is when the web view's URL goes back to the page
    /// it still shows (until then it names the canceled address), or after `settleFallback`
    /// when WebKit reports nothing.
    private func settle(_ record: Record?, webView: WKWebView, failing error: EngineError?) {
        if let error { emit(.navigationFailed(tab, url: webView.url, message: error.description)) }
        guard let record else { return }
        record.isSettled = true
        record.settledResult = error.map { .failure($0) } ?? .success(record.report)
        if provisional === record { provisional = nil }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.settleFallback)
            self?.finishSettled(record)
        }
    }

    /// How long a wait ended by policy holds for WebKit's cancel report before it resolves anyway.
    private static let settleFallback: Duration = .milliseconds(500)

    private func finishSettled(_ record: Record) {
        records.removeValue(forKey: ObjectIdentifier(record.navigation))
        guard let result = record.settledResult else { return }
        for load in record.followers { load.end(result) }
        record.followers.removeAll()
        guard let completion = record.completion else { return }
        record.completion = nil
        record.settledResult = nil
        completion(result)
    }

    private func fail(_ navigation: WKNavigation?, webView: WKWebView, error: any Error) {
        if let navigation, let settled = records[ObjectIdentifier(navigation)], settled.isSettled {
            finishSettled(settled)
            return
        }
        let failingURL = ((error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url
        let message = NavigationErrors.describe(error, url: failingURL)
        emit(.navigationFailed(tab, url: failingURL, message: message))
        guard let navigation else { return endUntrackedLoads(with: .failure(.navigationFailed(message))) }
        complete(record(for: navigation), with: .failure(.navigationFailed(message)))
    }

    private func complete(_ record: Record, with result: Result<Report, EngineError>) {
        records.removeValue(forKey: ObjectIdentifier(record.navigation))
        if provisional === record { provisional = nil }
        for load in record.followers { load.end(result) }
        record.followers.removeAll()
        record.completion?(result)
    }

    private func record(for navigation: WKNavigation) -> Record {
        let key = ObjectIdentifier(navigation)
        if let existing = records[key] { return existing }
        let created = Record(navigation)
        records[key] = created
        return created
    }
}

/// What Offstage answers an authentication challenge (ofs-5uz.15; docs/architecture.md, "Native UI surfaces"). HTTP
/// sign-in is not supported in v1 (a later release fills it from 1Password), so no challenge gets a
/// credential from Offstage.
@MainActor
enum HTTPAuthenticationPolicy {
    struct Decision: Equatable {
        let disposition: URLSession.AuthChallengeDisposition
        /// What the agent is told; nil for server trust, which is not a request of the page.
        let surface: NativeSurface?
    }

    /// The answer to an HTTP sign-in (Basic, Digest, NTLM, Negotiate and any other password scheme): canceling the
    /// challenge. Measured on macOS 27.3 against a loopback 401 (NativeSurfaceTests.httpAuthenticationDispositions): every
    /// answer that gives no credential lets WebKit show the server's 401 page and hands a page's fetch the 401 with its body,
    /// but rejecting the protection space and an empty credential both make the network stack send the request a second
    /// time (a form's POST included), where canceling sends it once. Default handling is never used for these: it is the
    /// path that consults stored credentials. A variable only so that test can compare the dispositions.
    static var passwordDisposition = URLSession.AuthChallengeDisposition.cancelAuthenticationChallenge

    /// The answer to a client-certificate request: rejecting the space, meant to let the TLS handshake go on without a
    /// certificate so the server decides (canceling would end the handshake, and the load with it), as Apple's
    /// documentation of the disposition describes. Never default handling, which may look up the keychain's identities.
    /// Offstage's own answer is checked through the delegate with a constructed challenge
    /// (NativeSurfaceTests.challengesThroughTheDelegate): this disposition, no credential, at once. What the network stack
    /// does after the reject is not measured: a loopback TLS server that asks for a certificate needs an identity, which is
    /// keychain work. Canceling stays the alternative until it is.
    static let clientCertificateDisposition = URLSession.AuthChallengeDisposition.rejectProtectionSpace

    static func decide(method: String, realm: String?, host: String?, isProxy: Bool = false) -> Decision {
        switch method {
        case NSURLAuthenticationMethodServerTrust:
            // Unchanged: WebKit's own evaluation (a self-signed LAN device is ofs-1t4.18).
            return Decision(disposition: .performDefaultHandling, surface: nil)
        case NSURLAuthenticationMethodClientCertificate:
            return Decision(disposition: clientCertificateDisposition, surface: .clientCertificate(host: host))
        default:
            let scheme = scheme(of: method)
            let shownHost = host.map { isProxy ? "proxy \($0)" : $0 }
            return Decision(disposition: passwordDisposition,
                            surface: .httpAuthentication(scheme: scheme, realm: realm.flatMap { $0.isEmpty ? nil : $0 }, host: shownHost))
        }
    }

    static func scheme(of method: String) -> HTTPAuthenticationScheme {
        switch method {
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodDefault: .basic
        case NSURLAuthenticationMethodHTTPDigest: .digest
        case NSURLAuthenticationMethodNTLM: .ntlm
        case NSURLAuthenticationMethodNegotiate: .negotiate
        default: .other
        }
    }
}

/// The navigation delegate a closed tab's web view keeps until it is released (ofs-5uz.15). `WebKitTab.close` stops the
/// page's loads first, but a challenge already on its way would otherwise meet no delegate and get WebKit's default
/// handling, the path that may consult stored credentials. This one answers as `HTTPAuthenticationPolicy` does and reports
/// nothing, since the tab is gone. It answers the navigation policy too, so a script still running in the closed page
/// cannot hand an address to another app through WebKit's default (`NavigationSchemePolicy`, ofs-ml8.28) or open a local
/// address (`LocalNetworkPolicy`, ofs-1r4). One shared
/// instance: WebKit holds its navigation delegate weakly.
@MainActor
final class ClosedTabNavigationDelegate: NSObject, WKNavigationDelegate {
    static let shared = ClosedTabNavigationDelegate()

    @objc(webView:decidePolicyForNavigationAction:decisionHandler:)
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        // Nor can it reach the local network (ofs-1r4): nothing here is Offstage's own and nothing needs to work, so no page is
        // exempt, a local one included. (`webView.url` would not do anyway: during a load it is the pending address, so an
        // agent's navigation to a local address that had not committed would exempt the public page still running.)
        if LocalNetworkPolicy.refuses(destination: navigationAction.request.url, route: LocalNetworkPolicy.route(of: navigationAction),
                                      navigationType: navigationAction.navigationType, isOwn: false, topPage: nil, sourcePage: nil) {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(NavigationSchemePolicy.policy(NavigationSchemePolicy.decide(navigationAction, in: webView)))
    }

    @objc(webView:didReceiveAuthenticationChallenge:completionHandler:)
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        completionHandler(HTTPAuthenticationPolicy.decide(method: space.authenticationMethod, realm: nil, host: nil).disposition, nil)
    }

    /// A download a closed page's script still manages to start is canceled, not saved (ofs-xqd.7).
    @objc(webView:navigationResponse:didBecomeDownload:)
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.cancel { _ in }
    }

    @objc(webView:navigationAction:didBecomeDownload:)
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.cancel { _ in }
    }
}
