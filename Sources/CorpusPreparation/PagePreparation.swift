import Foundation
import WebKit
@_spi(Check) import WebKitEngine

// A corpus page's preparation steps (harness/corpus/pages.json, the page's `prepare` list), shared by the two dev-only
// harness drivers that load the replayed corpus: offstage-refs (harness/refs.zsh, the ref-click oracle) and
// offstage-reader-bar (harness/reader-bar.zsh, the reader bar on the production read). Each applies a page's steps after
// every load of the page and before it reads: decisions of 2026-12-24, "Ref-click oracle: BBC's consent overlay is
// cleared before sampling" (ofs-vhe.31) and "Reader bar: BBC's consent banner is cleared there too, and the census hit
// test sees into shadow roots" (ofs-vhe.6). A library of the package that no product depends on: it is linked only into
// those two executables, which scripts/bundle.zsh never copies, so it never reaches Contents/MacOS.

/// A preparation step declared for a corpus page. Declared data, not code: the drivers know one kind of step and the
/// page names what it acts on.
///
/// `remove-overlay`: waits until the overlay is up (an element matching `overlay` is rendered), removes every element
/// matching `overlay` and, when the step names a scroll lock, the lock's class if it is on, waits `settleMs`, then
/// checks the effect: nothing matches `overlay` or any of `parts`, the lock's class is off, and the element at the
/// viewport's centre is not inside anything matching them. Every check runs in Offstage's private
/// content world, so page script can neither see nor redirect it. A target that never shows up, or an overlay that is
/// still there afterwards, fails the page as an error (exit 2): the step never passes silently.
public struct PreparationStep: Codable, Sendable, Equatable {
    public struct ScrollLock: Codable, Sendable, Equatable {
        /// A selector for the element that carries the class (`html`).
        public var element: String
        public var `class`: String

        public init(element: String, class: String) {
            self.element = element
            self.class = `class`
        }
    }

    public static let kinds: Set<String> = ["remove-overlay"]

    public var kind: String
    /// What the step clears, in a few words, for the report.
    public var what: String
    /// Where the rule for it is written down.
    public var why: String?
    /// The harnesses that apply the step (`refs` for harness/refs.zsh, `reader-bar` for harness/reader-bar.zsh); the
    /// others load the page as recorded.
    public var harnesses: [String]
    /// A selector for the overlay's outermost element; every match is removed.
    public var overlay: String
    /// Selectors for elements that belong to the overlay (its iframe): they must be gone afterwards too, and must not be
    /// what the viewport's centre hits.
    public var parts: [String]?
    /// The page's scroll lock: its class is removed with the overlay when it is on, and must be off afterwards. Not part
    /// of "up": the overlay's script may leave scrolling free.
    public var scrollLock: ScrollLock?
    /// How long to wait for the overlay to be up (default 15 s).
    public var timeoutMs: Int?
    /// How long to wait after removing it before checking (default 500 ms).
    public var settleMs: Int?

    public init(kind: String, what: String, why: String? = nil, harnesses: [String], overlay: String, parts: [String]? = nil,
                scrollLock: ScrollLock? = nil, timeoutMs: Int? = nil, settleMs: Int? = nil) {
        self.kind = kind
        self.what = what
        self.why = why
        self.harnesses = harnesses
        self.overlay = overlay
        self.parts = parts
        self.scrollLock = scrollLock
        self.timeoutMs = timeoutMs
        self.settleMs = settleMs
    }

    public var timeout: Duration { .milliseconds(timeoutMs ?? 15_000) }
    public var settle: Duration { .milliseconds(settleMs ?? 500) }
    /// Everything that must be gone afterwards.
    public var selectors: [String] { [overlay] + (parts ?? []) }
}

/// What one step did on one load: the evidence that the overlay was up, what was removed, and the checks afterwards.
public struct PreparationStepReport: Codable, Sendable, Equatable {
    public var kind: String
    public var what: String
    public var overlay: String
    /// From the end of the load (and its settle wait) until the overlay was up.
    public var waitedMs: Int
    /// Before: elements matching `overlay`, how many of them were rendered, whether the scroll lock was on, and the
    /// element at the viewport's centre (tag, id, classes) with the selector that covers it, if any; and the document's
    /// scroll state (computed overflow of html and body, body position, scroll height against the viewport, html's
    /// classes), before and after.
    public var matchedBefore: Int
    public var renderedBefore: Int
    public var scrollLockBefore: Bool?
    public var centreBefore: String?
    public var centreCoveredBefore: String?
    public var scrollBefore: String?
    public var removed: Int
    public var scrollLockRemoved: Bool?
    /// After `settleMs`: matches left per selector (`overlay`, then `parts`), the scroll lock, the element at the centre.
    public var remainingAfter: [Int]
    public var scrollLockAfter: Bool?
    public var centreAfter: String?
    public var centreCoveredAfter: String?
    public var scrollAfter: String?
    public var verified: Bool
}

/// The same checks as a step's own, run again later on the same load (`PagePreparation.recheck`): the reader bar runs
/// them after its census, so its report shows the overlay stayed gone while it measured.
public struct PreparationRecheck: Codable, Sendable, Equatable {
    public var kind: String
    public var overlay: String
    /// Matches per selector (`overlay`, then `parts`).
    public var remaining: [Int]
    public var scrollLock: Bool?
    public var centre: String?
    public var centreCovered: String?
    public var verified: Bool
}

/// A page's preparation: its steps' reports from the first load, and how many loads were prepared (a reload after a
/// navigation or a popup is prepared again, and checked again).
public struct PreparationReport: Codable, Sendable, Equatable {
    public var steps: [PreparationStepReport] = []
    public var loadsPrepared = 0

    public init(steps: [PreparationStepReport] = [], loadsPrepared: Int = 0) {
        self.steps = steps
        self.loadsPrepared = loadsPrepared
    }
}

/// A step that could not do its job: the page fails as an error.
public struct PreparationFailure: Error, CustomStringConvertible {
    public let description: String

    public init(description: String) {
        self.description = description
    }
}

/// The steps declared in harness/corpus/pages.json, by page id, for one harness.
public enum PreparationSpec {
    /// The file does not parse, or declares a step of an unknown kind or with no overlay selector: a setup failure,
    /// refused before anything loads. The description names the page and the problem; the driver adds its own name.
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// The steps that name `harness` in their `harnesses`, by page id (pages with none are absent). A step for another
    /// harness is not checked here: that harness checks it when it reads the file.
    public static func steps(from data: Data, harness: String) throws(Failure) -> [String: [PreparationStep]] {
        struct Spec: Decodable {
            struct Page: Decodable {
                let id: String
                let prepare: [PreparationStep]?
            }
            let pages: [Page]
        }
        let spec: Spec
        do {
            spec = try JSONDecoder().decode(Spec.self, from: data)
        } catch {
            throw Failure(description: "the preparation steps do not parse: \(error)")
        }
        var out: [String: [PreparationStep]] = [:]
        for page in spec.pages {
            let steps = (page.prepare ?? []).filter { $0.harnesses.contains(harness) }
            for step in steps {
                guard PreparationStep.kinds.contains(step.kind) else {
                    throw Failure(description: "\(page.id): unknown preparation step kind \(step.kind) (known: "
                        + PreparationStep.kinds.sorted().joined(separator: ", ") + ")")
                }
                guard !step.overlay.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw Failure(description: "\(page.id): a \(step.kind) step needs an overlay selector")
                }
            }
            if !steps.isEmpty { out[page.id] = steps }
        }
        return out
    }
}

@MainActor
public enum PagePreparation {
    /// Applies `steps` in order to the main frame of `webView`, from Offstage's world. Throws `PreparationFailure` when a
    /// target never shows up or an overlay remains.
    public static func apply(_ steps: [PreparationStep], in webView: WKWebView) async throws -> [PreparationStepReport] {
        var reports: [PreparationStepReport] = []
        for step in steps {
            reports.append(try await apply(step, in: webView))
        }
        return reports
    }

    public static func apply(_ step: PreparationStep, in webView: WKWebView) async throws -> PreparationStepReport {
        let label = Self.label(step)
        guard PreparationStep.kinds.contains(step.kind) else {
            throw PreparationFailure(description: "\(label): unknown kind of step")
        }
        let arguments = Self.arguments(step)
        let clock = ContinuousClock()
        let started = clock.now
        // 1. Wait until the overlay is up: rendered.
        var before = try await probe(arguments, in: webView, label: label)
        while !before.isUp {
            guard clock.now - started < step.timeout else {
                throw PreparationFailure(description: "\(label): target missing: after \(step.timeoutMs ?? 15_000) ms, \(before.matched) element(s) "
                    + "match \(step.overlay), \(before.rendered) of them rendered")
            }
            try await Task.sleep(for: .milliseconds(100))
            before = try await probe(arguments, in: webView, label: label)
        }
        let waited = Int(Self.milliseconds(clock.now - started).rounded())
        // 2. Remove it and undo the scroll lock, in one call.
        let removal = try await run(removeBody, arguments, in: webView, label: label)
        // 3. Let the page react, then check.
        try await Task.sleep(for: step.settle)
        let after = try await probe(arguments, in: webView, label: label)
        var report = PreparationStepReport(
            kind: step.kind, what: step.what, overlay: step.overlay, waitedMs: waited, matchedBefore: before.matched,
            renderedBefore: before.rendered, scrollLockBefore: step.scrollLock == nil ? nil : before.locked, centreBefore: before.centre,
            centreCoveredBefore: before.coveredBy, scrollBefore: before.scroll, removed: removal["removed"] as? Int ?? 0,
            scrollLockRemoved: step.scrollLock == nil ? nil : removal["unlocked"] as? Bool ?? false, remainingAfter: after.remaining,
            scrollLockAfter: step.scrollLock == nil ? nil : after.locked, centreAfter: after.centre, centreCoveredAfter: after.coveredBy,
            scrollAfter: after.scroll, verified: false)
        let problems = Self.problems(step, after)
        guard problems.isEmpty else {
            throw PreparationFailure(description: "\(label): overlay remains after \(step.settleMs ?? 500) ms: " + problems.joined(separator: "; "))
        }
        report.verified = true
        return report
    }

    /// Runs each step's checks again on the page as it is now (nothing is removed): nothing matches the step's
    /// selectors, its scroll lock is off, and the viewport's centre is not inside the overlay. Throws
    /// `PreparationFailure` ("overlay came back") when one fails, so a measurement taken while the overlay returned is
    /// an error, never a result.
    public static func recheck(_ steps: [PreparationStep], in webView: WKWebView) async throws -> [PreparationRecheck] {
        var out: [PreparationRecheck] = []
        for step in steps {
            let label = Self.label(step)
            let now = try await probe(Self.arguments(step), in: webView, label: label)
            let problems = Self.problems(step, now)
            guard problems.isEmpty else {
                throw PreparationFailure(description: "\(label): overlay came back: " + problems.joined(separator: "; "))
            }
            out.append(PreparationRecheck(kind: step.kind, overlay: step.overlay, remaining: now.remaining,
                                          scrollLock: step.scrollLock == nil ? nil : now.locked, centre: now.centre,
                                          centreCovered: now.coveredBy, verified: true))
        }
        return out
    }

    // MARK: Scripts (function bodies, main frame, Offstage's world)

    struct Probe {
        var matched = 0
        var rendered = 0
        var locked = false
        var centre: String?
        var coveredBy: String?
        var remaining: [Int] = []
        var scroll: String?

        var isUp: Bool { rendered > 0 }
    }

    static func label(_ step: PreparationStep) -> String { "prepare \(step.kind) (\(step.what.prefix(60)))" }

    /// What is still there of the step's overlay, in words; empty when the checks pass.
    static func problems(_ step: PreparationStep, _ probe: Probe) -> [String] {
        var problems: [String] = []
        for (selector, count) in zip(step.selectors, probe.remaining) where count > 0 {
            problems.append("\(count) element(s) still match \(selector)")
        }
        if let lock = step.scrollLock, probe.locked { problems.append("the scroll lock \(lock.class) is still on \(lock.element)") }
        if let cover = probe.coveredBy { problems.append("the viewport's centre still hits \(probe.centre ?? "?"), inside \(cover)") }
        return problems
    }

    static func arguments(_ step: PreparationStep) -> [String: Any] {
        ["overlay": step.overlay, "selectors": step.selectors, "lockElement": step.scrollLock?.element ?? NSNull(),
         "lockClass": step.scrollLock?.class ?? NSNull()]
    }

    private static func probe(_ arguments: [String: Any], in webView: WKWebView, label: String) async throws -> Probe {
        let reply = try await run(probeBody, arguments, in: webView, label: label)
        return Probe(matched: reply["matched"] as? Int ?? 0, rendered: reply["rendered"] as? Int ?? 0, locked: reply["locked"] as? Bool ?? false,
                     centre: reply["centre"] as? String, coveredBy: reply["coveredBy"] as? String,
                     remaining: (reply["remaining"] as? [Any])?.map { ($0 as? Int) ?? 0 } ?? [], scroll: reply["scroll"] as? String)
    }

    private static func run(_ body: String, _ arguments: [String: Any], in webView: WKWebView, label: String) async throws -> [String: Any] {
        let value: Any?
        do {
            value = try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: WebKitEngine.agentWorld)
        } catch {
            throw PreparationFailure(description: "\(label): the script failed: \(String(describing: error).prefix(160))")
        }
        guard let text = value as? String, let reply = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw PreparationFailure(description: "\(label): the script gave no answer")
        }
        if let error = reply["error"] as? String { throw PreparationFailure(description: "\(label): \(error)") }
        return reply
    }

    /// The selectors' state: matches of `overlay` and how many are rendered, matches left per selector, the scroll
    /// lock, and the element at the viewport's centre with the first selector it is inside.
    static let probeBody = #"""
        try {
          const describe = node => {
            if (!node || node.nodeType !== 1) return null;
            let label = node.localName;
            if (node.id) label += '#' + String(node.id).slice(0, 40);
            const classes = typeof node.className === 'string' ? node.className.trim().split(/\s+/).filter(Boolean) : [];
            if (classes.length) label += '.' + classes.slice(0, 2).map(c => c.slice(0, 24)).join('.');
            return label;
          };
          const rendered = el => {
            const style = getComputedStyle(el);
            return style.display !== 'none' && style.visibility !== 'hidden'
              && [...el.getClientRects()].some(box => box.width > 0 && box.height > 0);
          };
          const found = [...document.querySelectorAll(overlay)];
          const lockElementNode = lockElement ? document.querySelector(lockElement) : null;
          const hit = document.elementFromPoint(innerWidth / 2, innerHeight / 2);
          return JSON.stringify({
            matched: found.length,
            rendered: found.filter(rendered).length,
            locked: !!(lockElementNode && lockClass && lockElementNode.classList.contains(lockClass)),
            centre: describe(hit),
            coveredBy: hit ? (selectors.find(selector => hit.closest(selector)) || null) : null,
            remaining: selectors.map(selector => document.querySelectorAll(selector).length),
            scroll: 'html ' + getComputedStyle(document.documentElement).overflowY
              + (document.body ? ', body ' + getComputedStyle(document.body).overflowY + ' ' + getComputedStyle(document.body).position : '')
              + ', height ' + document.documentElement.scrollHeight + ' of ' + innerHeight + ', classes ' + (document.documentElement.className || '-'),
          });
        } catch (error) {
          return JSON.stringify({ error: 'bad selector or page state: ' + String(error).slice(0, 120) });
        }
        """#

    /// Removes every element matching `overlay` and the scroll lock's class, in one call.
    static let removeBody = #"""
        try {
          const found = [...document.querySelectorAll(overlay)];
          for (const el of found) el.remove();
          const lockElementNode = lockElement ? document.querySelector(lockElement) : null;
          let unlocked = false;
          if (lockElementNode && lockClass && lockElementNode.classList.contains(lockClass)) {
            lockElementNode.classList.remove(lockClass);
            unlocked = true;
          }
          return JSON.stringify({ removed: found.length, unlocked });
        } catch (error) {
          return JSON.stringify({ error: 'could not remove: ' + String(error).slice(0, 120) });
        }
        """#

    static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }
}
