import Foundation
import WebKit

/// The page half of the local network fence (ofs-1r4, `LocalNetworkRules`): the two connections a page can open that
/// neither the rule list nor the navigation policy sees, because they never pass through WebKit's resource loader.
///
/// - **WebRTC.** A peer connection's ICE traffic goes from WebKit's network process straight to the addresses in the
///   page's configuration and in the remote description: STUN and TURN servers, and connectivity checks to each remote
///   candidate, a private or `.local` one included. Any of them can reach the person's local network and raise macOS's
///   Local Network prompt, and a page that only gathers candidates is enough to start it.
/// - **WebTransport.** Its QUIC session skips the rule list (measured on macOS 27.3: a public page's session to a local
///   target sent its datagrams while the same page's fetch was blocked).
///
/// So a script in the page's own world (the only world where the page's constructors are reachable), in every frame from
/// document start, which reaches about:blank, `srcdoc` and `data:` frames too, wraps them while the frame's top-level page is
/// neither local nor loopback (the rule list's test: the main frame's own address, a subframe's top origin through
/// `location.ancestorOrigins`):
///
/// - `RTCPeerConnection` (constructor and `setConfiguration`): the configuration's `iceTransportPolicy` becomes `relay`,
///   and an ICE server address whose host is a local target (or that is no STUN or TURN address) is left out, each server's
///   members read once. With the relay policy, WebRTC signals and pairs only relayed candidates and looks up no remote
///   `.local` name (libwebrtc's design, not measured here), so the connection's traffic goes to the page's TURN server and
///   on from there: remote access through a cloud relay keeps working, and a direct connection (the peer on the same LAN,
///   or STUN only, no TURN) does not. `prototype.constructor` points at the wrapper too.
/// - `WebTransport`: a session to a local target is refused at once with a `SecurityError`; the address is read once, and
///   the session gets the canonical form that was judged.
///
/// Limits: a worker's `WebTransport` is not wrapped (no user script reaches a worker); a page's script that changes the
/// built-ins it relies on before it calls them can get around a page-world wrapper; and whether WebKit still registers a
/// multicast DNS name for the host's own address while a relay-only connection gathers candidates is not measured
/// (measuring it would raise the prompt on the Mac running the tests). The rules are the fence's own (`Targets`): the same
/// expressions as the rule list, in JavaScript's engine, case-insensitive.
enum LocalNetworkPageGuard {
    /// The message of a refused WebTransport session.
    static let refusalMessage = "Offstage refused this connection: a website in an agent session may not reach the local network"

    static let productSource = source(for: .product)

    /// The script for `targets`.
    static func source(for targets: LocalNetworkRules.Targets) -> String {
        func list(_ patterns: [LocalNetworkRules.HostPattern]) -> String {
            let filters = patterns.map(LocalNetworkRules.urlFilter)
            let data = (try? JSONSerialization.data(withJSONObject: filters, options: [.withoutEscapingSlashes])) ?? Data("[]".utf8)
            return String(decoding: data, as: UTF8.self)
        }
        return template
            .replacingOccurrences(of: "__LOCAL__", with: list(targets.localHosts))
            .replacingOccurrences(of: "__ALLOWED__", with: list(targets.allowedTargets))
            .replacingOccurrences(of: "__EXEMPT__", with: list(targets.exemptPages))
            .replacingOccurrences(of: "__MESSAGE__", with: refusalMessage)
    }

    /// The script as a document-start user script for every frame, in the page's own world.
    @MainActor
    static func userScript(for targets: LocalNetworkRules.Targets = .product) -> WKUserScript {
        WKUserScript(source: ScriptSourceTap.sent(targets == .product ? productSource : source(for: targets)),
                     injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    private static let template = #"""
        (() => {
          'use strict';
          const win = window;
          const ReflectApply = Reflect.apply;
          const ReflectConstruct = Reflect.construct;
          const ProxyType = Proxy;
          const RegExpType = RegExp;
          const URLType = URL;
          const StringType = String;
          const DOMExceptionType = DOMException;
          const regexpExec = RegExp.prototype.exec;
          const arrayFrom = Array.from;
          const objectCreate = Object.create;
          const defineProperty = Object.defineProperty;
          const getOwnPropertyDescriptor = Object.getOwnPropertyDescriptor;
          const objectAssign = Object.assign;
          let hrefOf = null;
          try { hrefOf = getOwnPropertyDescriptor(URLType.prototype, 'href').get; } catch (_) { return; }
          const here = win.location;
          let ancestors = null;
          try { ancestors = here.ancestorOrigins; } catch (_) {}
          const compile = (filters) => {
            const out = [];
            for (let i = 0; i < filters.length; i++) defineProperty(out, i, { value: new RegExpType(filters[i], 'i') });
            return out;
          };
          const local = compile(__LOCAL__);
          const allowed = compile(__ALLOWED__);
          const exempt = compile(__EXEMPT__);
          const matchesAny = (patterns, text) => {
            for (let i = 0; i < patterns.length; i++) if (ReflectApply(regexpExec, patterns[i], [text]) !== null) return true;
            return false;
          };
          const canonical = (text, base) => {
            try { return ReflectApply(hrefOf, new URLType(text, base), []); } catch (_) { return null; }
          };
          const isLocalTarget = (href) => href !== null && matchesAny(local, href) && !matchesAny(allowed, href);
          // The top-level page, as the rule list judges it: the main frame's own address, a subframe's top origin.
          const topIsExempt = () => {
            let top = null;
            try { if (ancestors) for (let i = 0; ancestors[i] !== undefined; i++) top = ancestors[i] + '/'; } catch (_) {}
            if (top === null) { try { top = here.href; } catch (_) { return false; } }
            return matchesAny(exempt, top);
          };
          const replaceArgument = (args, index, value) => {
            defineProperty(args, index, { value, writable: true, enumerable: true, configurable: true });
          };
          /** Puts `replacement(original)` over `holder[name]`, keeping the property as it was otherwise. */
          const wrap = (holder, name, replacement) => {
            try {
              const descriptor = getOwnPropertyDescriptor(holder, name);
              if (!descriptor || typeof descriptor.value !== 'function') return null;
              const made = replacement(descriptor.value);
              defineProperty(holder, name, objectAssign({}, descriptor, { value: made }));
              return made;
            } catch (_) { return null; }
          };

          // WebRTC: relay only, and no ICE server on the local network.
          const iceURL = new RegExpType('^(stuns?|turns?):(//)?([^?]*)', 'i');
          // Left out: an address on a local target, and one that is no STUN or TURN address at all (WebKit would refuse it
          // anyway) or whose host does not parse, since nothing then says where it leads.
          const leavesOut = (url) => {
            const found = ReflectApply(regexpExec, iceURL, [url]);
            if (found === null) return true;
            const href = canonical('http://' + found[3] + '/');
            return href === null || isLocalTarget(href);
          };
          const keptServers = (servers) => {
            if (servers === undefined || servers === null || typeof servers !== 'object') return servers;
            const given = arrayFrom(servers);
            const kept = [];
            for (let i = 0; i < given.length; i++) {
              const server = given[i];
              if (server === null || typeof server !== 'object') { defineProperty(kept, kept.length, { value: server, enumerable: true }); continue; }
              // Each member is read once, and WebKit gets the values read, never the page's object again.
              const urls = server.urls;
              const username = server.username;
              const credential = server.credential;
              if (urls === undefined) {
                // No addresses: passed on as read, so WebKit refuses it as it would the page's own.
                defineProperty(kept, kept.length, { value: { urls, username, credential }, enumerable: true });
                continue;
              }
              const list = urls !== null && typeof urls === 'object' ? arrayFrom(urls) : [urls];
              const keptURLs = [];
              for (let j = 0; j < list.length; j++) {
                const url = StringType(list[j]);
                if (!leavesOut(url)) defineProperty(keptURLs, keptURLs.length, { value: url, enumerable: true });
              }
              if (keptURLs.length > 0) defineProperty(kept, kept.length, { value: { urls: keptURLs, username, credential }, enumerable: true });
            }
            return kept;
          };
          const relayOnly = (given) => {
            const base = given === undefined || given === null ? {} : given;
            if (typeof base !== 'object' && typeof base !== 'function') return given;
            const servers = keptServers(base.iceServers);
            const configuration = objectCreate(base);
            defineProperty(configuration, 'iceTransportPolicy', { value: 'relay', enumerable: true });
            defineProperty(configuration, 'iceServers', { value: servers, enumerable: true });
            return configuration;
          };
          for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
            const guarded = wrap(win, name, (Native) => new ProxyType(Native, {
              construct(target, args, newTarget) {
                if (!topIsExempt()) replaceArgument(args, 0, relayOnly(args[0]));
                return ReflectConstruct(target, args, newTarget);
              },
            }));
            if (!guarded) continue;
            const prototype = guarded.prototype;
            try {
              const constructor = getOwnPropertyDescriptor(prototype, 'constructor');
              if (constructor) defineProperty(prototype, 'constructor', objectAssign({}, constructor, { value: guarded }));
            } catch (_) {}
            wrap(prototype, 'setConfiguration', (native) => new ProxyType(native, {
              apply(target, self, args) {
                if (!topIsExempt()) replaceArgument(args, 0, relayOnly(args[0]));
                return ReflectApply(target, self, args);
              },
            }));
          }

          // WebTransport: no session to a local target.
          const transport = wrap(win, 'WebTransport', (Native) => new ProxyType(Native, {
            construct(target, args, newTarget) {
              if (!topIsExempt()) {
                let base = null;
                try { base = here.href; } catch (_) {}
                const href = args.length > 0 ? canonical(args[0], base) : null;
                if (isLocalTarget(href)) throw new DOMExceptionType('__MESSAGE__', 'SecurityError');
                if (href !== null) replaceArgument(args, 0, href);
              }
              return ReflectConstruct(target, args, newTarget);
            },
          }));
          if (transport) {
            try {
              const constructor = getOwnPropertyDescriptor(transport.prototype, 'constructor');
              if (constructor) defineProperty(transport.prototype, 'constructor', objectAssign({}, constructor, { value: transport }));
            } catch (_) {}
          }
        })();
        """#
}
