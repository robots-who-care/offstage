import Foundation
import OffstageEngine
import WebKit

/// The page's own fetch and XMLHttpRequest calls, for network quiet (ofs-78w; docs/architecture.md, "Network quiet").
///
/// WebKit's count of a page's loads (`ResourceLoadTracker`) needs the guarded resource-load observer and sees what reaches
/// the network; a page's data request it does not see (no observer, or a request another part of the browser answers) can
/// still be in flight while the settle calls the page quiet. So a second count is kept from the page's side:
/// - this script, in the page's own world (the only world where the page's `fetch` is reachable), in every frame from
///   document start, replaces `fetch` and `XMLHttpRequest.prototype.open` and `send` with Proxies over WebKit's, so names,
///   lengths and native `toString` stay and every call passes through unchanged. Each request's start and end go out as a
///   DOM event on the window, named at random for the process (`eventStem`), whose only detail is a number. A fetch ends
///   when its promise settles (the headers, or a failure); the page gets a promise that settles with the same value or
///   error one step later, so a failure it does not handle is still reported as unhandled. An XMLHttpRequest ends at its
///   `loadend`, at a synchronous send's return, or when `open` is called again before it ended.
/// - the counter, in the DOM-quiet script (`offstage-dom-quiet.js`, Offstage's world), which listens for those events and
///   answers with each `read()`, so the settle's and the wait's frame reads carry it at no extra call.
///
/// It decides nothing and adds no message handler. The page can call the Proxies' targets around them (a frame's pristine
/// `fetch`) or send the events itself, so the count is a signal only: it can end a wait early or hold it to its cap, never
/// read, change or send anything. EventSource and WebSocket are not wrapped, so they never count.
enum PageRequestsScript {
    /// The events' common start, random for the process so a page does not stumble on them: `-fetch` and `-xhr` start a
    /// request, `-end` ends one, `-hello` says the page half is there, `-probe` asks it to say so again.
    static let eventStem: String = {
        var generator = SystemRandomNumberGenerator()
        return "offstage-requests-" + String(format: "%016llx", generator.next() as UInt64)
    }()

    /// The placeholder in `offstage-dom-quiet.js` that `eventStem` replaces.
    static let placeholder = "__OFFSTAGE_REQUEST_EVENTS__"

    static let source: String = #"""
        (() => {
          'use strict';
          const EVENTS = '__OFFSTAGE_REQUEST_EVENTS__';
          const win = window;
          const ReflectApply = Reflect.apply;
          const ProxyType = Proxy;
          const PromiseType = Promise;
          const promiseThen = Promise.prototype.then;
          const CustomEventType = CustomEvent;
          const dispatch = EventTarget.prototype.dispatchEvent;
          const listen = EventTarget.prototype.addEventListener;
          const defineProperty = Object.defineProperty;
          const getOwnPropertyDescriptor = Object.getOwnPropertyDescriptor;
          const objectAssign = Object.assign;
          const setAdd = Set.prototype.add;
          const setDelete = Set.prototype.delete;
          const weakGet = WeakMap.prototype.get;
          const weakSet = WeakMap.prototype.set;
          const weakDelete = WeakMap.prototype.delete;
          const open = new Set();
          const pending = new WeakMap();
          let next = 0;

          const signal = (type, id) => {
            try { ReflectApply(dispatch, win, [new CustomEventType(EVENTS + type, { detail: id })]); } catch (_) {}
          };
          const begin = (type) => {
            next += 1;
            const id = next;
            ReflectApply(setAdd, open, [id]);
            signal(type, id);
            return id;
          };
          const end = (id) => { if (ReflectApply(setDelete, open, [id])) signal('-end', id); };
          try { ReflectApply(listen, win, [EVENTS + '-probe', () => signal('-hello', 0), true]); } catch (_) {}

          /** Puts a Proxy over `holder[name]` with `handler`, keeping the property as it was otherwise. */
          const wrap = (holder, name, handler) => {
            try {
              const descriptor = getOwnPropertyDescriptor(holder, name);
              if (descriptor && typeof descriptor.value === 'function') {
                defineProperty(holder, name, objectAssign({}, descriptor, { value: new ProxyType(descriptor.value, handler) }));
              } else if (typeof holder[name] === 'function') {
                holder[name] = new ProxyType(holder[name], handler);
              }
            } catch (_) {}
          };

          wrap(win, 'fetch', {
            apply(target, self, args) {
              const id = begin('-fetch');
              let result;
              try { result = ReflectApply(target, self, args); } catch (error) { end(id); throw error; }
              try {
                return new PromiseType((resolve, reject) => {
                  ReflectApply(promiseThen, result, [(value) => { end(id); resolve(value); }, (error) => { end(id); reject(error); }]);
                });
              } catch (_) {
                end(id);
                return result;
              }
            },
          });

          const XHR = win.XMLHttpRequest;
          const xhrPrototype = typeof XHR === 'function' ? XHR.prototype : null;
          if (xhrPrototype) {
            let readyState = null;
            try { readyState = getOwnPropertyDescriptor(xhrPrototype, 'readyState').get; } catch (_) {}
            const settle = (xhr) => {
              try {
                const id = ReflectApply(weakGet, pending, [xhr]);
                if (id === undefined) return;
                ReflectApply(weakDelete, pending, [xhr]);
                end(id);
              } catch (_) {}
            };
            // A request still open when open() is called again is ended there: WebKit ends it with no loadend.
            wrap(xhrPrototype, 'open', {
              apply(target, self, args) {
                settle(self);
                return ReflectApply(target, self, args);
              },
            });
            wrap(xhrPrototype, 'send', {
              apply(target, self, args) {
                settle(self);
                const id = begin('-xhr');
                try {
                  ReflectApply(weakSet, pending, [self, id]);
                  ReflectApply(listen, self, ['loadend', () => { if (ReflectApply(weakGet, pending, [self]) === id) settle(self); }, { once: true }]);
                } catch (_) {}
                let result;
                try { result = ReflectApply(target, self, args); } catch (error) { settle(self); end(id); throw error; }
                try { if (readyState && ReflectApply(readyState, self, []) === 4) settle(self); } catch (_) {}
                return result;
              },
            });
          }
          signal('-hello', 0);
        })();
        """#.replacingOccurrences(of: placeholder, with: eventStem)

    /// The script as a document-start user script for every frame, in the page's own world.
    static func userScript() -> WKUserScript {
        WKUserScript(source: ScriptSourceTap.sent(source), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }
}

/// The page's own requests as one DOM-quiet read found them in every frame that answered (ofs-78w), placed on this
/// process's clock. Nil on a reading when no frame had the page half.
struct PageRequestsReading: Equatable {
    /// One open request: when it began (placed on this process's clock from its age when its frame answered) and its kind.
    struct Open: Equatable {
        var start: ContinuousClock.Instant
        var kind: String
    }

    /// One finished request: how long it lasted and when it ended.
    struct Finished: Equatable {
        var length: Duration
        var ended: ContinuousClock.Instant
    }

    /// The listed open requests, oldest first per frame (each frame lists at most 32).
    var open: [Open] = []
    /// Every open request, listed or not: the ones not listed are younger than the listed ones of their frame.
    var openCount = 0
    /// The latest start or end in any frame; nil when no frame has seen one.
    var lastActivity: ContinuousClock.Instant?
    var finished: [Finished] = []
    /// Frames whose page half has been heard from.
    var frames = 0

    /// Adds one frame's `requests` value (`offstage-dom-quiet.js`, `requestReading`), its answer having arrived at `arrived`.
    /// A value that is not a reading adds nothing.
    mutating func add(_ value: Any?, arrivedAt arrived: ContinuousClock.Instant) -> Bool {
        guard let reply = value as? [String: Any] else { return false }
        frames += 1
        func milliseconds(_ any: Any?) -> Duration? {
            guard let number = (any as? NSNumber)?.doubleValue, number.isFinite else { return nil }
            return .milliseconds(max(0, number))
        }
        for item in reply["open"] as? [Any] ?? [] {
            guard let pair = item as? [Any], pair.count == 2, let age = milliseconds(pair[0]) else { continue }
            let kind = (pair[1] as? String).flatMap { ["fetch", "xhr"].contains($0) ? $0 : nil } ?? "fetch"
            open.append(Open(start: arrived - age, kind: kind))
        }
        let listed = (reply["open"] as? [Any])?.count ?? 0
        openCount += max((reply["openCount"] as? NSNumber)?.intValue ?? 0, listed)
        if let since = milliseconds(reply["sinceMs"]) {
            let last = arrived - since
            lastActivity = max(lastActivity ?? last, last)
        }
        for item in reply["finished"] as? [Any] ?? [] {
            guard let pair = item as? [Any], pair.count == 2, let length = milliseconds(pair[0]), let ago = milliseconds(pair[1]) else { continue }
            finished.append(Finished(length: length, ended: arrived - ago))
        }
        return true
    }
}
