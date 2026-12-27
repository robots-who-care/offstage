import Foundation
import SPIGuard
import WebKit

/// `lifetime`: how long a ref or uid keeps naming the same node. On the fixture page, for both
/// readers (and for Playwright refs held as reader-world `WKJSHandle`s): a second read, DOM
/// mutations (insert before, rename, replace with a clone, remove), same-document navigation,
/// node-id actions on an off-viewport node, a full navigation, back, and reload.
@MainActor
struct LifetimeCheck {
    let source: String
    let fixtureBase: URL

    static let targets = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "below"]

    func run() async throws -> [String: Any] {
        try await PageHost.with { page in
            let probe = LifetimeProbe(page: page, source: source)
            let first = fixtureBase.appendingPathComponent("lifetime.html")
            var report: [String: Any] = ["load": try await page.load(first)]
            try await probe.prepareDocument()
            let baseline = try await probe.read()
            report["baseline"] = baseline.json
            report["steps"] = try await steps(probe, baseline: baseline, page: page, first: first)
            return report
        }
    }

    private func steps(_ probe: LifetimeProbe, baseline: LifetimeProbe.Reading, page: PageHost, first: URL) async throws -> [[String: Any]] {
        var steps: [[String: Any]] = []
        steps.append(try await probe.step("re-read", baseline: baseline, action: nil))
        for mutation in ["insert-before", "rename-delta", "replace-echo", "remove-foxtrot", "hash", "push-state"] {
            steps.append(try await probe.step(mutation, baseline: baseline) {
                _ = try await page.scripts.json(LifetimeScripts.mutate, ["operation": mutation], in: ReaderWorld.world)
            })
        }
        steps.append(try await probe.offViewportActions(baseline: baseline))
        let second = fixtureBase.appendingPathComponent("lifetime-other.html")
        steps.append(try await probe.step("navigate-new-document", baseline: baseline, rereadNeedsInstall: true) {
            _ = try await page.load(second)
        })
        steps.append(try await probe.step("back", baseline: baseline, rereadNeedsInstall: true) {
            _ = try await page.engine.navigate(page.tabID, to: .back, timeout: .seconds(30))
        })
        steps.append(try await probe.step("reload", baseline: baseline, rereadNeedsInstall: true) {
            _ = try await page.engine.navigate(page.tabID, to: .reload, timeout: .seconds(30))
        })
        return steps
    }
}

/// Reads ids, resolves old ids and acts on them, for one fixture tab.
@MainActor
final class LifetimeProbe {
    let page: PageHost
    let source: String

    init(page: PageHost, source: String) {
        self.page = page
        self.source = source
    }

    /// What one read of both readers gave: element id to uid, ref and reader-world handle.
    struct Reading {
        let extraction: TextExtraction
        let uids: [String: String]
        let refs: [String: String]
        let handles: [String: WKJSHandle]

        var json: [String: Any] { ["uids": uids, "refs": refs, "handles": handles.keys.sorted()] }
    }

    func prepareDocument() async throws {
        _ = try await PlaywrightReader(page: page, source: source).install()
        _ = try await page.scripts.json(LifetimeScripts.installEventLog, in: ReaderWorld.world)
    }

    /// Both readers' ids for every element of the fixture, found by resolving each id.
    func read() async throws -> Reading {
        let (extraction, _) = try await ExtractionReader(page: page).extract(.treeInteractive)
        var uids: [String: String] = [:]
        for line in SnapshotLines.extraction(extraction.text) {
            let element = try await identify(uid: line.id, in: extraction)
            if element != "null", !element.hasPrefix("detached") { uids[element] = line.id }
        }
        let snapshot = try await PlaywrightReader(page: page, source: source).snapshot()
        var refs: [String: String] = [:]
        for line in SnapshotLines.playwright(snapshot.text) {
            let element = try await identify(ref: line.id)
            if !["null", "no-reader", "?"].contains(element), !element.hasPrefix("detached") { refs[element] = line.id }
        }
        var handles: [String: WKJSHandle] = [:]
        for id in LifetimeCheck.targets {
            if let handle = try await page.scripts.handle(LifetimeScripts.makeHandle, ["id": id], in: ReaderWorld.world) {
                handles[id] = handle
            }
        }
        return Reading(extraction: extraction, uids: uids, refs: refs, handles: handles)
    }

    /// Runs `action`, then resolves the baseline's ids without a new read, then reads again and
    /// compares. With `rereadNeedsInstall`, the bundle and event log are installed again first
    /// (a new document has neither).
    func step(_ name: String, baseline: Reading, rereadNeedsInstall: Bool = false,
              action: (() async throws -> Void)?) async throws -> [String: Any] {
        var record: [String: Any] = ["step": name]
        if let action { try await action() }
        record["readerPresent"] = try await page.scripts.json(LifetimeScripts.readerPresent, in: ReaderWorld.world)
        record["oldIdsNow"] = try await resolveOld(baseline)
        if rereadNeedsInstall { try await prepareDocument() }
        record["hoverByOldUid"] = try await hoverOldUids(baseline)
        let fresh = try await read()
        record["reread"] = fresh.json
        record["comparison"] = compare(baseline, fresh)
        record["oldIdsAfterReread"] = try await resolveAfterReread(baseline, fresh)
        return record
    }

    /// For each target: what the baseline's uid (through the old and the new extraction
    /// result), ref and handle name now.
    private func resolveOld(_ baseline: Reading) async throws -> [String: Any] {
        let (current, _) = try await ExtractionReader(page: page).extract(.treeInteractive)
        var result: [String: Any] = [:]
        for id in LifetimeCheck.targets {
            var entry: [String: Any] = [:]
            if let uid = baseline.uids[id] {
                entry["uidViaOldResult"] = try await identify(uid: uid, in: baseline.extraction)
                entry["uidViaNewResult"] = try await identify(uid: uid, in: current)
            }
            if let ref = baseline.refs[id] { entry["ref"] = try await identify(ref: ref) }
            if let handle = baseline.handles[id] {
                entry["jsHandle"] = try await page.scripts.json(LifetimeScripts.identifyHandle, ["element": handle], in: ReaderWorld.world)
            }
            result[id] = entry
        }
        return result
    }

    /// After a new read (and, on a new document, a new bundle): what the baseline's uids and refs
    /// name now. A ref that names another element here is the hazard to design around.
    private func resolveAfterReread(_ baseline: Reading, _ fresh: Reading) async throws -> [String: Any] {
        var result: [String: Any] = [:]
        for id in LifetimeCheck.targets {
            var entry: [String: Any] = [:]
            if let uid = baseline.uids[id] { entry["uid"] = try await identify(uid: uid, in: fresh.extraction) }
            if let ref = baseline.refs[id] { entry["ref"] = try await identify(ref: ref) }
            result[id] = entry
        }
        return result
    }

    /// Acts on the baseline's uids without a new read: which element gets the hover?
    private func hoverOldUids(_ baseline: Reading) async throws -> [String: Any] {
        var result: [String: Any] = [:]
        for id in ["alpha", "echo", "foxtrot"] {
            guard let uid = baseline.uids[id] else { continue }
            _ = try await page.scripts.json(LifetimeScripts.scrollTop, in: ReaderWorld.world)
            var entry: [String: Any] = [:]
            do {
                _ = try await SPIWebView(page.webView).perform(InteractionRequest(action: .hover, nodeIdentifier: uid))
            } catch {
                entry["spiError"] = String(describing: error)
            }
            entry["events"] = try await page.scripts.json(LifetimeScripts.drainEventLog, in: ReaderWorld.world)
            result[id] = entry
        }
        return result
    }

    /// Ids kept, changed, gone, and ids reused for a different element.
    private func compare(_ before: Reading, _ after: Reading) -> [String: Any] {
        func diff(_ old: [String: String], _ new: [String: String]) -> [String: Any] {
            let kept = old.filter { new[$0.key] == $0.value }.keys.sorted()
            let changed = old.filter { new[$0.key] != nil && new[$0.key] != $0.value }.keys.sorted()
            let gone = old.keys.filter { new[$0] == nil }.sorted()
            let oldOwner = Dictionary(old.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
            let reused = new.filter { oldOwner[$0.value] != nil && oldOwner[$0.value] != $0.key }
                .map { "\($0.value): \(oldOwner[$0.value] ?? "?") -> \($0.key)" }.sorted()
            return ["kept": kept, "changed": changed, "gone": gone, "reusedForAnotherElement": reused]
        }
        return ["uids": diff(before.uids, after.uids), "refs": diff(before.refs, after.refs)]
    }

    /// Hover and click by uid on the element below the fold, with no scroll first: does WebKit
    /// scroll to it, and does the event arrive?
    func offViewportActions(baseline: Reading) async throws -> [String: Any] {
        var record: [String: Any] = ["step": "off-viewport-node-actions"]
        guard let uid = baseline.uids["below"] else { return record.merging(["error": "no uid for below"]) { $1 } }
        for action in [InteractionRequest.Action.hover, .click] {
            _ = try await page.scripts.json(LifetimeScripts.scrollTop, in: ReaderWorld.world)
            var entry: [String: Any] = ["scrollYBefore": try await page.scripts.json(LifetimeScripts.scrollY, in: ReaderWorld.world)]
            do {
                let outcome = try await SPIWebView(page.webView).perform(InteractionRequest(action: action, nodeIdentifier: uid))
                entry["summary"] = outcome.summary as Any
                if let bounds = outcome.interactedElementBounds {
                    entry["bounds"] = [bounds.origin.x, bounds.origin.y, bounds.width, bounds.height].map { $0.rounded() }
                }
            } catch {
                entry["spiError"] = String(describing: error)
            }
            entry["scrollYAfter"] = try await page.scripts.json(LifetimeScripts.scrollY, in: ReaderWorld.world)
            entry["events"] = try await page.scripts.json(LifetimeScripts.drainEventLog, in: ReaderWorld.world)
            record[action == .hover ? "hover" : "click"] = entry
        }
        return record
    }

    // MARK: Identification

    private func identify(uid: String, in extraction: TextExtraction) async throws -> String {
        guard let handle = try await extraction.handle(forNodeIdentifier: uid) else { return "null" }
        return try await page.scripts.string(LifetimeScripts.identifyInPageWorld, ["element": handle], in: .page)
    }

    private func identify(ref: String) async throws -> String {
        try await page.scripts.json(LifetimeScripts.identifyRef, ["ref": ref], in: ReaderWorld.world) as? String ?? "?"
    }
}

/// Scripts only the lifetime check uses.
enum LifetimeScripts {
    /// Page world, one line, as the marker bridge: the element's id, or `detached:` plus the id.
    static let identifyInPageWorld = """
        if (!element) return 'null';
        return (element.isConnected ? '' : 'detached:') + (element.id || element.localName);
        """

    static let identifyRef = """
        const reader = globalThis.__ofsReader;
        if (!reader) return JSON.stringify('no-reader');
        const element = reader.querySelector(reader.parseSelector('aria-ref=' + ref), document, false);
        if (!element) return JSON.stringify('null');
        return JSON.stringify((element.isConnected ? '' : 'detached:') + (element.id || element.localName));
        """

    static let identifyHandle = """
        if (element === undefined) return JSON.stringify('undefined');
        if (element === null) return JSON.stringify('null');
        return JSON.stringify((element.isConnected ? '' : 'detached:') + (element.id || element.localName));
        """

    static let makeHandle = """
        const element = document.getElementById(id);
        return element ? window.webkit.createJSHandle(element) : null;
        """

    static let readerPresent = "return JSON.stringify(!!globalThis.__ofsReader);"

    static let mutate = """
        switch (operation) {
          case 'insert-before': {
            const top = document.getElementById('top');
            for (const label of ['New one', 'New two', 'New three']) {
              const button = document.createElement('button');
              button.textContent = label;
              button.id = label.toLowerCase().replace(' ', '-');
              top.appendChild(button);
            }
            break;
          }
          case 'rename-delta': document.getElementById('delta').textContent = 'Delta renamed'; break;
          case 'replace-echo': { const echo = document.getElementById('echo'); echo.replaceWith(echo.cloneNode(true)); break; }
          case 'remove-foxtrot': document.getElementById('foxtrot').remove(); break;
          case 'hash': location.hash = '#bravo-target'; break;
          case 'push-state': history.pushState({}, '', location.pathname + '?pushed'); break;
        }
        return JSON.stringify(operation);
        """

    static let installEventLog = """
        if (!globalThis.__ofsLog) {
          globalThis.__ofsLog = [];
          for (const type of ['click', 'mouseover', 'mousemove']) {
            window.addEventListener(type, event => {
              const target = event.target;
              globalThis.__ofsLog.push(type + ':' + (target.id || target.localName) + ':' + event.isTrusted);
            }, true);
          }
        }
        return JSON.stringify(true);
        """

    static let drainEventLog = """
        const log = globalThis.__ofsLog || [];
        globalThis.__ofsLog = [];
        return JSON.stringify(log);
        """

    static let scrollTop = "window.scrollTo({ top: 0, behavior: 'instant' }); globalThis.__ofsLog = []; return JSON.stringify(scrollY);"
    static let scrollY = "return JSON.stringify(scrollY);"
}
