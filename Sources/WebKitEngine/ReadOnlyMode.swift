import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// A session's read-only switch (ofs-5uz.32): its state, its layers, and what each layer reports.
///
/// While it is on, every view of the session has, from its creation where it can:
///
/// 1. **The navigation policy** (`refusesWrite`): `NavigationTracker` cancels every navigation whose method is not GET or
///    HEAD, in every frame, and the request for a new window is refused the same way (`TabUIDelegate`). A server redirect
///    asks again with the method it leaves, so a 307 that keeps a POST is refused too.
/// 2. **One content rule list** (`ReadOnlyRules`), on every view's user content controller, a popup's too (the factory gives
///    a popup a controller of its own): document loads with POST, PUT, PATCH or DELETE, new WebSockets, pings, and every
///    load WebKit types "other" (beacons, the scripts of workers and service workers, event streams). WebKit applies a
///    `request-method` trigger to document loads only, so the list cannot refuse a page's non-GET fetch by method. With
///    `network.content-rule-list-reports`, WebKit tells the navigation delegate of each load the list blocked.
/// 3. **Six WebKit feature flags off** (`WriteAPIFlags`, `network.write-apis-off`), on the view's preferences before its
///    first load: service workers, sendBeacon, WebSocket, WebTransport, RTCPeerConnection and SharedWorker are gone.
/// 4. **The page wrapper** (`ReadOnlyWrapper`), a script in the page's own world, in every frame from document start, that
///    refuses non-GET fetch and XHR, beacons, WebSockets, workers and non-GET form submits, and reports each refusal
///    through a message handler. Workers and service workers are outside its reach (the list and the flags cover them).
/// 5. **The observer backstop**: a request with a write method that the resource-load observer still saw go out is
///    reported as sent.
///
/// A rule list added to an open view applies at once; the wrapper and the flags apply from its next document. So turning
/// the switch on puts the layers on every open view first, then builds a new view for each tab or loads it again
/// (`WebKitSession.turnOnReadOnly`). Turning it off removes the handler, the list and the flags, and loads nothing: a page
/// keeps the wrapper (which does nothing without its handler) and its missing APIs until it loads another page.
@MainActor
final class ReadOnlyMode {
    /// The message handler the page wrapper reports to, in the page world.
    static let handlerName = "offstageReadOnly"

    /// The session whose notices the refusals go to.
    weak var session: WebKitSession?
    /// The SPI view the layers are judged and set in: the session's (`WebKitSession.spiFeatures`).
    private var features: SPIFeatures { session?.spiFeatures ?? .processWide }
    /// When it went on; nil while off.
    private(set) var since: Date?
    var isOn: Bool { since != nil }
    /// The layers as they stood when it went on.
    private(set) var layers = ReadOnlyLayers(active: [])
    /// The compiled list, once compiled.
    private var ruleList: WKContentRuleList?
    private lazy var handler = ReadOnlyMessages(mode: self)

    /// The state for status, nil while off.
    var state: ReadOnlyState? { since.map { ReadOnlyState(since: $0, layers: layers) } }

    /// Turns the switch on and works out its layers. The views are the session's to update.
    func turnOn(at now: Date, rules: () async -> Result<WKContentRuleList, ReadOnlyRules.Failure> = { await ReadOnlyRules.list() }) async {
        guard !isOn else { return }
        var active: [ReadOnlyLayer] = [.navigationPolicy, .pageWrapper]
        var missing: [ReadOnlyLayers.Missing] = []
        switch await rules() {
        case .success(let list):
            ruleList = list
            active.append(.ruleList)
            if features.isUsable(.contentRuleListReports) {
                active.append(.ruleListReports)
            } else {
                missing.append(.init(layer: .ruleListReports, reason: reason(for: .contentRuleListReports)))
            }
        case .failure(let failure):
            missing.append(.init(layer: .ruleList, reason: "the rule list did not compile: \(failure.description)"))
            missing.append(.init(layer: .ruleListReports, reason: "there is no rule list to report on"))
        }
        if let problem = WriteAPIFlags.problem(in: features) {
            missing.append(.init(layer: .featureFlags, reason: problem))
        } else {
            active.append(.featureFlags)
        }
        if features.isUsable(.resourceLoads) {
            active.append(.requestObserver)
        } else {
            missing.append(.init(layer: .requestObserver, reason: reason(for: .resourceLoads)))
        }
        layers = ReadOnlyLayers(active: active, missing: missing)
        since = now
    }

    func turnOff() {
        since = nil
        layers = ReadOnlyLayers(active: [])
    }

    private func reason(for feature: SPIFeature) -> String {
        do {
            try features.require(feature)
            return "\(feature.rawValue) is available"
        } catch {
            return error.description
        }
    }

    // MARK: Views

    /// Puts every layer on a configuration before its view exists: a new tab, a popup, a replacement view. Nothing while off.
    func prepare(_ configuration: WKWebViewConfiguration) {
        guard isOn else { return }
        _ = try? WriteAPIFlags.turnOff(in: configuration.preferences, features: features)
        install(on: configuration.userContentController)
    }

    /// Puts the layers on an open view: the list applies at once, the wrapper and the flags from its next document.
    func apply(to webView: WKWebView) {
        prepare(webView.configuration)
    }

    /// Takes the layers off an open view. The wrapper script stays on its controller: WebKit has no call to remove one
    /// user script, and without its handler it does nothing from the next document on.
    func remove(from webView: WKWebView) {
        let configuration = webView.configuration
        if let ruleList { configuration.userContentController.remove(ruleList) }
        configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: .page)
        WriteAPIFlags.restoreDefaults(in: configuration.preferences, features: SPIFeatures.of(webView))
    }

    private func install(on controller: WKUserContentController) {
        if let ruleList { controller.add(ruleList) }
        if !controller.userScripts.contains(where: { $0.source == ReadOnlyWrapper.source }) {
            controller.addUserScript(ReadOnlyWrapper.userScript())
        }
        // Removed first: WebKit raises for a second handler of one name on a controller (a replacement view shares its
        // controller with the view it replaces).
        controller.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: .page)
        controller.add(handler, contentWorld: .page, name: Self.handlerName)
    }

    // MARK: Layers' reports

    /// Whether the navigation must be refused: the switch is on and its method writes. A refusal is recorded for the tab.
    func refusesWrite(_ action: WKNavigationAction, in tab: TabID) -> Bool {
        guard isOn, WriteRefusal.isWrite(action.request.httpMethod) else { return false }
        record(WriteRefusal(tab: tab, route: action.targetFrame == nil ? .newWindow : .navigation,
                            method: Self.method(action.request.httpMethod), origin: WriteRefusal.origin(of: action.request.url),
                            layer: .navigationPolicy))
        return true
    }

    /// WebKit reports that a content rule list blocked a load; only the switch's own list counts.
    func ruleListBlocked(_ url: URL, list identifier: String, in tab: TabID) {
        guard isOn, identifier == ReadOnlyRules.identifier else { return }
        record(WriteRefusal(tab: tab, route: .blockedLoad, origin: WriteRefusal.origin(of: url), layer: .ruleList))
    }

    /// The observer saw a request go out. A write is reported as sent despite the switch. OPTIONS is left out: WebKit
    /// sends it on its own before a cross-origin request with custom headers, GETs included.
    func requestSent(_ event: ResourceLoadEvent, in tab: TabID) {
        guard isOn, WriteRefusal.isWrite(event.method), event.method.uppercased() != "OPTIONS" else { return }
        record(WriteRefusal(tab: tab, route: .request, method: Self.method(event.method), origin: WriteRefusal.origin(of: event.url),
                            layer: .requestObserver, wentOut: true, kind: event.kind.rawValue))
    }

    /// The page wrapper refused a request in `webView`'s page.
    fileprivate func wrapperRefused(_ body: Any, in webView: WKWebView?) {
        guard isOn, let webView, let tab = session?.tabs.first(where: { $0.webView === webView }),
              let fields = body as? [String: Any], let route = (fields["route"] as? String).flatMap(ReadOnlyWrapper.route(named:)) else { return }
        let target = (fields["url"] as? String).flatMap { URL(string: $0) }
        record(WriteRefusal(tab: tab.id, route: route, method: Self.method(fields["method"] as? String),
                            origin: WriteRefusal.origin(of: target), layer: .pageWrapper))
    }

    private func record(_ refusal: WriteRefusal) {
        session?.record(.writeRefused(refusal))
    }

    /// A method as reports carry it: capital letters only, at most 16; anything else is unknown.
    static func method(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let method = raw.uppercased()
        guard (1...16).contains(method.count), method.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return method
    }
}

/// The page wrapper's message handler. The controller keeps it; it keeps the switch weakly.
@MainActor
private final class ReadOnlyMessages: NSObject, WKScriptMessageHandler {
    weak var mode: ReadOnlyMode?

    init(mode: ReadOnlyMode) {
        self.mode = mode
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        mode?.wrapperRefused(message.body, in: message.webView)
    }
}

/// The read-only rule list (`ReadOnlyMode`, layer 2), compiled once per process into a store of its own in the temporary
/// folder, never WebKit's default store.
@MainActor
enum ReadOnlyRules {
    static let identifier = "offstage-read-only"

    /// Why the list did not compile.
    struct Failure: Error, Equatable, CustomStringConvertible {
        var description: String
    }

    /// The rules. `request-method` applies to document loads only (measured on macOS 27.3); `resource-type` `other`
    /// covers beacons, worker and service-worker scripts and event streams, which have no type of their own.
    static let source = #"""
        [
          {"trigger": {"url-filter": ".*", "request-method": "post"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "request-method": "put"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "request-method": "patch"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "request-method": "delete"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "resource-type": ["websocket"]}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "resource-type": ["ping"]}, "action": {"type": "block"}},
          {"trigger": {"url-filter": ".*", "resource-type": ["other"]}, "action": {"type": "block"}}
        ]
        """#

    private static var compiled: WKContentRuleList?

    /// The compiled list. A failure is not kept, so the next turn-on tries again.
    static func list() async -> Result<WKContentRuleList, Failure> {
        if let compiled { return .success(compiled) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-read-only-rules-\(getpid())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return .failure(Failure(description: "cannot make its store folder (\(error.localizedDescription))"))
        }
        guard let store = WKContentRuleListStore(url: folder) else { return .failure(Failure(description: "WebKit made no rule list store")) }
        do {
            guard let list = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: source) else {
                return .failure(Failure(description: "WebKit returned no list"))
            }
            compiled = list
            return .success(list)
        } catch {
            return .failure(Failure(description: error.localizedDescription))
        }
    }
}

/// The page wrapper (`ReadOnlyMode`, layer 4): a script in the page's own world, in every frame from document start. It
/// reaches about:blank, `srcdoc` and `data:` frames too (measured on macOS 27.3), so a pristine `fetch` from a new frame is
/// refused as well. It refuses, and reports to `ReadOnlyMode.handlerName`:
///
/// - `fetch` with any method but GET or HEAD (a rejected promise with a `TypeError`, as a network failure gives);
/// - an XHR's `send` after `open` with such a method (a `NetworkError` `DOMException`);
/// - `navigator.sendBeacon` (it returns false, as for a beacon the browser did not queue);
/// - `new WebSocket`, `new Worker`, `new SharedWorker`, `new RTCPeerConnection`, `new WebTransport` and
///   `navigator.serviceWorker.register` (a `SecurityError`), where the feature flags have not removed them already: their
///   traffic cannot be checked by method;
/// - a form's `submit()` and `requestSubmit()`, and its submit event (`preventDefault`), when its method (or the
///   submitter's `formmethod`) is POST.
///
/// It captures the handler's `postMessage` before any page script runs, and does nothing when the handler is missing: on a
/// view whose switch was turned off, the script stays on the controller but the handler is gone. A page can tell it is
/// there (its functions are not native code) and can call the handler itself, so a report says what the page claims; the
/// refusal itself does not depend on it.
enum ReadOnlyWrapper {
    static let source = #"""
        (() => {
          const handlers = globalThis.webkit && globalThis.webkit.messageHandlers;
          const handler = handlers && handlers.offstageReadOnly;
          if (!handler) return;
          const post = handler.postMessage.bind(handler);
          const report = (route, method, url) => {
            let target = null;
            try { if (url != null) target = new URL(String(url), location.href).href; } catch (e) {}
            try { post({route, method: method == null ? null : String(method), url: target}); } catch (e) {}
          };
          const message = 'Offstage refused this request: the session is read-only';
          const writes = (method) => !['GET', 'HEAD'].includes(String(method == null ? 'GET' : method).toUpperCase());
          const nativeFetch = globalThis.fetch;
          if (typeof nativeFetch === 'function') {
            globalThis.fetch = function fetch(input, init) {
              let method = 'GET';
              let url = input;
              try {
                if (typeof Request === 'function' && input instanceof Request) { method = input.method; url = input.url; }
                if (init && init.method !== undefined) method = init.method;
              } catch (e) {}
              if (writes(method)) {
                report('fetch', method, url);
                return Promise.reject(new TypeError(message));
              }
              return nativeFetch.apply(this, arguments);
            };
          }
          if (typeof XMLHttpRequest === 'function') {
            const nativeOpen = XMLHttpRequest.prototype.open;
            const nativeSend = XMLHttpRequest.prototype.send;
            const requests = new WeakMap();
            XMLHttpRequest.prototype.open = function open(method, url) {
              requests.set(this, {method, url});
              return nativeOpen.apply(this, arguments);
            };
            XMLHttpRequest.prototype.send = function send() {
              const request = requests.get(this);
              if (request && writes(request.method)) {
                report('xhr', request.method, request.url);
                throw new DOMException(message, 'NetworkError');
              }
              return nativeSend.apply(this, arguments);
            };
          }
          if (typeof navigator.sendBeacon === 'function') {
            navigator.sendBeacon = function sendBeacon(url) { report('beacon', 'POST', url); return false; };
          }
          const refuseConstruction = (name, route, urlOf) => {
            const Native = globalThis[name];
            if (typeof Native !== 'function') return;
            globalThis[name] = new Proxy(Native, {
              construct(target, args) {
                report(route, null, urlOf ? args[0] : null);
                throw new DOMException(message, 'SecurityError');
              },
            });
          };
          refuseConstruction('WebSocket', 'websocket', true);
          refuseConstruction('Worker', 'worker', true);
          refuseConstruction('SharedWorker', 'sharedWorker', true);
          refuseConstruction('RTCPeerConnection', 'webRTC', false);
          refuseConstruction('WebTransport', 'webTransport', true);
          if (typeof ServiceWorkerContainer === 'function' && ServiceWorkerContainer.prototype.register) {
            ServiceWorkerContainer.prototype.register = function register(url) {
              report('serviceWorker', null, url);
              return Promise.reject(new DOMException(message, 'SecurityError'));
            };
          }
          const formWrites = (method) => String(method || 'get').toLowerCase() === 'post';
          const submission = (form, submitter) => {
            const own = submitter && submitter.hasAttribute && submitter.hasAttribute('formmethod');
            const action = submitter && submitter.hasAttribute && submitter.hasAttribute('formaction') ? submitter.formAction : form.action;
            return {method: own ? submitter.formMethod : form.method, action};
          };
          const nativeSubmit = HTMLFormElement.prototype.submit;
          const nativeRequestSubmit = HTMLFormElement.prototype.requestSubmit;
          HTMLFormElement.prototype.submit = function submit() {
            if (formWrites(this.method)) { report('form', 'POST', this.action); return; }
            return nativeSubmit.call(this);
          };
          if (typeof nativeRequestSubmit === 'function') {
            HTMLFormElement.prototype.requestSubmit = function requestSubmit(submitter) {
              const sent = submission(this, submitter);
              if (formWrites(sent.method)) { report('form', 'POST', sent.action); return; }
              return nativeRequestSubmit.apply(this, arguments);
            };
          }
          addEventListener('submit', (event) => {
            const form = event.target;
            if (!(form instanceof HTMLFormElement)) return;
            const sent = submission(form, event.submitter);
            if (formWrites(sent.method)) {
              event.preventDefault();
              report('form', 'POST', sent.action);
            }
          }, true);
        })();
        """#

    @MainActor
    static func userScript() -> WKUserScript {
        WKUserScript(source: ScriptSourceTap.sent(source), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    /// The route a wrapper report names; nil for a name the wrapper never sends.
    static func route(named name: String) -> WriteRefusal.Route? {
        switch name {
        case "fetch": .fetch
        case "xhr": .xhr
        case "beacon": .beacon
        case "websocket": .webSocket
        case "worker": .worker
        case "sharedWorker": .sharedWorker
        case "serviceWorker": .serviceWorker
        case "webRTC": .webRTC
        case "webTransport": .webTransport
        case "form": .form
        default: nil
        }
    }
}
