import AppKit
import CorpusPreparation
import Foundation
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine
@testable import offstage_reader_bar

/// The reader bar's follow-ups of 2026-12-24 (docs/decisions.md, "Reader bar: BBC's consent banner is cleared there too,
/// and the census hit test sees into shadow roots"; ofs-vhe.6, ofs-vhe.33): BBC's declared step reaches this harness
/// through the parser offstage-refs shares, the driver's own preparation path fails a page loudly (a missing target, an
/// overlay that comes back) and rechecks a clean one, the previous run's numbers come from its result file, the census
/// tallies count the rule before the ruling and the closed-root stops, and the shadow-aware hit test itself, run in
/// hidden product views in both worlds the census uses (scripts only: no hover, click or key, and no network; the
/// preparation pages are data URLs behind the driver's loopback fence).
@MainActor
@Suite("Reader bar: banner step, previous run, shadow-aware census hit test", .serialized)
struct CensusFollowUpTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // MARK: BBC's step

    @Test("pages.json: BBC's remove-overlay step names reader-bar too, and the reader bar gets the step the ref oracle gets")
    func bbcStepForReaderBar() throws {
        let data = try Data(contentsOf: Self.repository.appendingPathComponent("harness/corpus/pages.json"))
        let bar = try PreparationSpec.steps(from: data, harness: "reader-bar")
        let refs = try PreparationSpec.steps(from: data, harness: "refs")
        #expect(bar.keys.sorted() == ["bbc"] && bar == refs, "one step, shared: \(bar)")
        let step = try #require(bar["bbc"]?.first)
        #expect(step.kind == "remove-overlay" && step.overlay == #"[id^="sp_message_container_"]"# && step.harnesses == ["refs", "reader-bar"])
        #expect(step.parts == [#"iframe[id^="sp_message_iframe_"]"#] && step.scrollLock == .init(element: "html", class: "sp-message-open"))

        // The driver's own argument: --prepare reads it; a step of an unknown kind is refused before anything loads.
        var arguments = try BarArguments.parse(["--pages", "/p", "--bundle", "/b", "--prepare",
                                                Self.repository.appendingPathComponent("harness/corpus/pages.json").path])
        #expect(try arguments.preparation() == bar)
        let bad = FileManager.default.temporaryDirectory.appendingPathComponent("reader-bar-bad-prepare-\(getpid()).json")
        try Data(##"{ "pages": [ { "id": "a", "prepare": [ { "kind": "click-accept", "harnesses": ["reader-bar"], "what": "w", "overlay": "#o" } ] } ] }"##.utf8)
            .write(to: bad)
        defer { try? FileManager.default.removeItem(at: bad) }
        arguments.prepareFile = bad.path
        #expect(throws: BarArguments.Failure.self) { try arguments.preparation() }
        arguments.prepareFile = nil
        #expect(try arguments.preparation().isEmpty)
    }

    // MARK: The step's loud failures in the reader bar itself

    /// A page for the reader bar's own preparation path, as a data URL (the driver's fence allows data URLs; no server,
    /// no network): a main section with a button and a link under a fixed overlay `#ovl`. `returns`: the page puts the
    /// overlay back 1 s after it is removed, as a consent script that re-shows its banner would. `overlay: false`: no
    /// overlay at all, so the step's target never shows up.
    static func preparationPage(overlay: Bool = true, returns: Bool = false) -> URL {
        let html = """
            <!doctype html><html><head><title>prep</title><style>body { margin: 0; font: 16px sans-serif; }
            #ovl { position: fixed; inset: 0; background: white; z-index: 9; }</style></head><body>
            <main><h1>Page</h1><button id="act">Action</button> <a href="#a" id="lnk">A link</a></main>
            \(overlay ? #"<div id="ovl"><p>Consent</p><button>Accept</button></div>"# : "")
            <script>
              const ovl = document.getElementById('ovl');
              if (ovl && \(returns)) {
                let back = false;
                new MutationObserver(() => {
                  if (!ovl.isConnected && !back) { back = true; setTimeout(() => document.body.append(ovl), 1000); }
                }).observe(document.body, { childList: true });
              }
            </script>
            </body></html>
            """
        return URL(string: "data:text/html;charset=utf-8," + html.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!
    }

    static func overlayStep(timeoutMs: Int = 5_000) -> PreparationStep {
        PreparationStep(kind: "remove-overlay", what: "test overlay", harnesses: ["reader-bar"], overlay: "#ovl", timeoutMs: timeoutMs,
                        settleMs: 100)
    }

    @Test("the reader bar's own path: a missing target and an overlay that comes back make the page an error (exit 2); a clean page is rechecked",
          .timeLimit(.minutes(3)))
    func preparationFailsLoudlyInTheReaderBar() async throws {
        let bundle = Self.repository.appendingPathComponent("harness/vendor/playwright/injectedScript.js").path
        let run = try await BarRun.make(playwrightSource: try String(contentsOfFile: bundle, encoding: .utf8), rawDirectory: nil)

        // The target never shows up: an error at the step, before either reader reads.
        let missing = await run.measure(id: "missing", url: Self.preparationPage(overlay: false), census: false, settle: .zero,
                                        prepare: [Self.overlayStep(timeoutMs: 600)])
        let missingError = missing["error"] as? String ?? ""
        #expect(missingError.hasPrefix("prepare: ") && missingError.contains("target missing"), "\(missingError)")
        #expect(missing["run"] as? String == "prepared" && missing["preparation"] == nil && missing["bar"] == nil && missing["playwright"] == nil)

        // The overlay is removed and verified gone, then the page puts it back while the readers read: the recheck after
        // measuring finds it, and the page is an error, not a result.
        let back = await run.measure(id: "back", url: Self.preparationPage(returns: true), census: false, settle: .milliseconds(2_500),
                                     prepare: [Self.overlayStep()])
        let backError = back["error"] as? String ?? ""
        #expect(backError.contains("overlay came back") && backError.contains("still match #ovl"), "\(backError)")
        let backSteps = (back["preparation"] as? [String: Any])?["steps"] as? [[String: Any]] ?? []
        #expect(backSteps.count == 1 && backSteps.first?["verified"] as? Bool == true && backSteps.first?["removed"] as? Int == 1,
                "the step itself passed: \(backSteps)")
        #expect((back["preparation"] as? [String: Any])?["recheckAfterMeasuring"] == nil)

        // The overlay stays gone: measured, with the recheck's evidence in the row.
        let clean = await run.measure(id: "clean", url: Self.preparationPage(), census: false, settle: .milliseconds(200),
                                      prepare: [Self.overlayStep()])
        #expect(clean["error"] == nil, "\(clean["error"] ?? "")")
        let preparation = try #require(clean["preparation"] as? [String: Any], "\(clean.keys.sorted())")
        let recheck = preparation["recheckAfterMeasuring"] as? [[String: Any]] ?? []
        #expect(preparation["loadsPrepared"] as? Int == 1 && recheck.count == 1 && recheck.first?["verified"] as? Bool == true
                && recheck.first?["remaining"] as? [Int] == [0], "\(preparation)")
        #expect(clean["bar"] != nil && clean["run"] as? String == "prepared")
        await run.stop()

        // The driver's exit status: any error row makes the run a setup failure, whatever the other pages did.
        #expect(BarMain.status([clean, missing]) == 2 && BarMain.status([back]) == 2 && BarMain.status([clean]) != 2)
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
        #expect(!NSApp.isActive)
    }

    // MARK: The previous run

    /// The run's result file is harness/results/reader-bar/20261224T202733Z.json, which harness/reader-bar.zsh passes by
    /// default; results stay out of the public tree, so the test reads the fields BarPrevious takes from it, copied
    /// unchanged into `Fixtures/`.
    @Test("the previous run at 638d8c7: items 2-5 and the lines left out, per page, from its result file")
    func previousRun() throws {
        let fixture = "Tests/ReaderBarTests/Fixtures/reader-bar-20261224T202733Z.json"
        let run = try BarPrevious.load(Self.repository.appendingPathComponent(fixture).path, source: fixture)
        #expect(run.source == fixture && run.gitSHA.hasPrefix("638d8c7") && run.timestamp == "20261224T202733Z")
        // The script passes the result file by its absolute path; the source the rows carry is repository-relative.
        #expect(BarArguments.repositoryRelative("/any/checkout/harness/results/reader-bar/20261224T202733Z.json")
                == "harness/results/reader-bar/20261224T202733Z.json")
        let bbc = try #require(BarPrevious.block(page: "bbc", run: run))
        let two = try #require(bbc["2"] as? [String: Any])
        #expect(two["pass"] is NSNull && (two["production"] as? [String: Any])?["samples"] as? Int == 121
                && (two["playwright"] as? [String: Any])?["hitTestOk"] as? Int == 0)
        #expect((bbc["3"] as? [String: Any])?["matchedNamed"] as? Int == 116 && (bbc["5"] as? [String: Any])?["matched"] as? Int == 116)
        let reachable = try #require(bbc["reachable"] as? [String: Any])
        #expect(reachable["hitTestApplied"] as? Bool == false && reachable["hitTestFailuresNotApplied"] as? Int == 116)
        #expect(BarPrevious.line(bbc).contains("2 n/a 0/121 vs 0/120") && BarPrevious.line(bbc).contains("3 pass 116/116")
                && BarPrevious.line(bbc).contains("116 failures kept"), "\(BarPrevious.line(bbc))")
        let mdn = try #require(BarPrevious.block(page: "mdn", run: run))
        #expect(((mdn["reachable"] as? [String: Any])?["leftOut"] as? [String: Any])?["hitTestFailure"] as? Int == 17)
        // The fixture's items 2-5 were information there; the block takes them all the same.
        let aria = try #require(BarPrevious.block(page: "aria", run: run))
        #expect((aria["2"] as? [String: Any])?["pass"] as? Bool == false && (aria["3"] as? [String: Any])?["named"] as? Int == 63)
        #expect(BarPrevious.block(page: "nowhere", run: run) == nil)
    }

    // MARK: Tallies

    @Test("census tallies: the rule before the ruling, gains and losses, open roots entered, closed-root stops")
    func tally() {
        var t = BarRun.Tally()
        t.record(["hitOk": true, "hitOkDocument": true])                                       // light DOM
        t.record(["hitOk": true, "hitOkDocument": false, "descended": 1])                      // inside an open root
        t.record(["hitOk": false, "hitOkDocument": false, "closedStop": true, "hitTag": "fx-closed"]) // behind a closed root
        t.record(["hitOk": true, "hitOkDocument": true, "closedStop": true])                   // the closed host itself
        t.record(["hitOk": false, "hitOkDocument": false, "reason": "no-box"])
        let r = t.report
        #expect(r["hitTestOk"] as? Int == 3 && r["hitTestOkDocument"] as? Int == 2 && r["hitTestShadowGained"] as? Int == 1)
        #expect(r["hitTestShadowLost"] as? Int == 0 && r["hitTestDescended"] as? Int == 1)
        #expect(r["closedRootStops"] as? Int == 2 && r["closedRootStopsFailed"] as? Int == 1)
        #expect(r["hitTestFailedOn"] as? [String: Int] == ["fx-closed": 1] && r["noPoint"] as? [String: Int] == ["no-box": 1])
        t.recordHover(failure: nil, verdict: ["hit": true, "hitByContains": false, "trusted": true], role: "button")
        #expect(t.report["hitTestOkHoverLanded"] as? Int == 1 && t.report["hoverLandedByContains"] as? Int == 0)
    }

    // MARK: The hit test in hidden views

    static let page = #"""
        <!doctype html><html><head><style>
          body { margin: 0; font: 16px sans-serif; } .row { display: block; height: 60px; padding: 8px; position: relative; }
          #cover { position: absolute; inset: 0; background: white; }
          fx-open, fx-inner, fx-outer, fx-slot, fx-closed, fx-frame { display: inline-block; }
        </style></head><body>
        <div class="row"><fx-open id="open"></fx-open></div>
        <div class="row"><fx-outer id="outer"></fx-outer></div>
        <div class="row"><fx-slot id="slot"><span id="slotted">Slotted label</span></fx-slot></div>
        <div class="row"><fx-closed id="closed"></fx-closed></div>
        <div class="row"><input id="field" value="text"></div>
        <div class="row"><fx-open id="covered"></fx-open><div id="cover"></div></div>
        <div class="row"><fx-frame id="framehost"></fx-frame></div>
        <script>
          const define = (name, mode, html) => customElements.define(name, class extends HTMLElement {
            constructor() { super(); this.attachShadow({ mode }).innerHTML = html; } });
          define('fx-open', 'open', '<button id="b">Open action</button>');
          define('fx-inner', 'open', '<a href="#x" id="a">Inner link</a>');
          define('fx-outer', 'open', '<div><fx-inner id="inner"></fx-inner></div>');
          define('fx-slot', 'open', '<button id="b" style="padding: 6px"><slot></slot></button>');
          define('fx-closed', 'closed', '<button id="b">Closed action</button>');
          define('fx-frame', 'open', '<iframe id="f" srcdoc="<p>frame</p>" style="width: 200px; height: 40px; border: 0"></iframe>');
          document.title = 'ready';
        </script>
        </body></html>
        """#

    /// The census's own helpers on the page's elements: each element's point and hit test as `barPoint` gives them (own
    /// box, as Playwright's route), the frame element inside an open root as the production frame check finds it, and
    /// the verdict's relation for a slotted label.
    static let probe = BarScripts.helpers + #"""
        const q = sel => document.querySelector(sel);
        const inRoot = (host, sel) => host && host.shadowRoot ? host.shadowRoot.querySelector(sel) : null;
        const pick = {
          openButton: () => inRoot(q('#open'), '#b'),
          innerLink: () => inRoot(inRoot(q('#outer'), '#inner'), '#a'),
          outerHost: () => q('#outer'),
          slotButton: () => inRoot(q('#slot'), '#b'),
          closedButton: () => inRoot(q('#closed'), '#b'),
          closedHost: () => q('#closed'),
          field: () => q('#field'),
          coveredButton: () => inRoot(q('#covered'), '#b'),
        };
        const out = {};
        for (const [name, find] of Object.entries(pick)) {
          const el = find();
          if (!el) { out[name] = null; continue; }
          const r = barPoint(el, false);
          out[name] = { hitOk: !!r.hitOk, hitOkDocument: !!r.hitOkDocument, hitTag: r.hitTag || null, descended: r.descended || 0,
                        closedStop: !!r.closedStop, reason: r.reason || null };
        }
        const fe = inRoot(q('#framehost'), '#f');
        if (fe) {
          const b = fe.getBoundingClientRect();
          const d = barDeepHit(document, b.left + b.width / 2, b.top + b.height / 2);
          out.frame = { deep: d.hit === fe, flat: d.flat === fe, descended: d.descended };
        }
        const button = inRoot(q('#slot'), '#b');
        out.slotted = { inside: barInside(button, q('#slotted')), contains: button.contains(q('#slotted')),
                        hostInside: barInside(q('#slot'), button) };
        return JSON.stringify(out);
        """#

    @Test("the census hit test descends through open roots, never into a closed one, and judges inside across shadow boundaries",
          .timeLimit(.minutes(2)))
    func shadowAwareHitTest() async throws {
        let webView = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        webView.configuration.userContentController.add(try await BarFence.ruleList())
        webView.loadHTMLString(Self.page, baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while webView.title != "ready" || webView.isLoading {
            try #require(ContinuousClock.now < deadline, "the page did not load")
            try await Task.sleep(for: .milliseconds(50))
        }

        func run(_ world: WKContentWorld) async throws -> [String: Any] {
            let value = try await webView.callAsyncJavaScript(Self.probe, arguments: [:], in: nil, contentWorld: world)
            let text = try #require(value as? String)
            return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        func entry(_ reply: [String: Any], _ key: String) -> [String: Any] { reply[key] as? [String: Any] ?? [:] }

        // Offstage's world (the production census): it can read closed roots, so the mode decides.
        let agent = try await run(WebKitEngine.agentWorld)
        // The Playwright census's world: closed roots are invisible there.
        let playwright = try await run(PlaywrightSide.world)
        for (world, reply) in [("agent", agent), ("playwright", playwright)] {
            let open = entry(reply, "openButton")
            #expect(open["hitOk"] as? Bool == true && open["hitOkDocument"] as? Bool == false && open["descended"] as? Int == 1
                    && open["hitTag"] as? String == "button", "\(world): \(open)")
            let inner = entry(reply, "innerLink")
            #expect(inner["hitOk"] as? Bool == true && inner["hitOkDocument"] as? Bool == false && inner["descended"] as? Int == 2
                    && inner["hitTag"] as? String == "a", "\(world): nested open roots: \(inner)")
            let outer = entry(reply, "outerHost")
            #expect(outer["hitOk"] as? Bool == true && outer["hitOkDocument"] as? Bool == true, "\(world): a host holds its root's hits: \(outer)")
            let slot = entry(reply, "slotButton")
            #expect(slot["hitOk"] as? Bool == true && slot["hitOkDocument"] as? Bool == false, "\(world): slotted label: \(slot)")
            let field = entry(reply, "field")
            #expect(field["hitOk"] as? Bool == true && field["descended"] as? Int == 0 && field["closedStop"] as? Bool == false,
                    "\(world): a user-agent root is not entered and is not a closed stop: \(field)")
            let covered = entry(reply, "coveredButton")
            #expect(covered["hitOk"] as? Bool == false && covered["hitOkDocument"] as? Bool == false && covered["hitTag"] as? String == "div",
                    "\(world): covered stays covered: \(covered)")
            let frame = entry(reply, "frame")
            #expect(frame["deep"] as? Bool == true && frame["flat"] as? Bool == false && frame["descended"] as? Int == 1,
                    "\(world): a frame element inside an open root: \(frame)")
            let slotted = entry(reply, "slotted")
            #expect(slotted["inside"] as? Bool == true && slotted["contains"] as? Bool == false && slotted["hostInside"] as? Bool == true,
                    "\(world): \(slotted)")
        }
        // A closed root stays opaque. Offstage's world resolves the button inside it, and its hit stops at the host and
        // says so; the host itself passes, with the stop counted. The Playwright world cannot see the root at all.
        let closedButton = entry(agent, "closedButton")
        #expect(closedButton["hitOk"] as? Bool == false && closedButton["closedStop"] as? Bool == true
                && closedButton["hitTag"] as? String == "fx-closed", "\(closedButton)")
        #expect(entry(agent, "closedHost")["hitOk"] as? Bool == true && entry(agent, "closedHost")["closedStop"] as? Bool == true)
        #expect(playwright["closedButton"] is NSNull, "the Playwright world has no element inside a closed root")
        #expect(entry(playwright, "closedHost")["hitOk"] as? Bool == true && entry(playwright, "closedHost")["closedStop"] as? Bool == false,
                "a world that cannot see closed roots cannot tell; the census asks Offstage's world afterwards")

        // That afterwards: the hosts the Playwright world kept, marked there and read from Offstage's world.
        _ = try await webView.callAsyncJavaScript("document.querySelector('#closed').setAttribute('data-t', '0');"
            + "document.querySelector('#open').setAttribute('data-t', '1');", arguments: [:], in: nil, contentWorld: PlaywrightSide.world)
        let modes = try await webView.callAsyncJavaScript(BarScripts.hostModes, arguments: ["attr": "data-t"], in: nil,
                                                          contentWorld: WebKitEngine.agentWorld)
        let modesText = try #require(modes as? String)
        let parsed = try JSONSerialization.jsonObject(with: Data(modesText.utf8)) as? [String: String]
        #expect(parsed == ["0": "closed", "1": "open"], "\(String(describing: parsed))")

        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
        #expect(!NSApp.isActive)
    }
}
