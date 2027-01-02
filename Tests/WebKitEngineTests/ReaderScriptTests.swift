import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@testable import WebKitEngine

/// The first-party reader script (ofs-vhe.1, `Sources/WebKitEngine/Reader/offstage-reader.js`) in hidden product web
/// views, injected with callAsyncJavaScript into a private content world. Pages are served on loopback only (a
/// content rule list blocks the rest). Each test ends by checking that no window of this process became visible.
@MainActor
@Suite("Reader script", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ReaderScriptTests {
    init() { _ = NSApplication.shared }

    /// The roles a widget needs before Claude can act on it, for picking WebKit's uid-less nodes.
    static let actionableRoles: Set<String> = [
        "button", "link", "checkbox", "radio", "switch", "tab", "menuitem", "menuitemcheckbox", "menuitemradio",
        "option", "slider", "spinbutton", "textbox", "searchbox", "combobox", "gridcell", "treeitem",
    ]

    /// Test-only script prefix in the reader's world: `byFx(key)` finds an element by its data-fx through every shadow
    /// root this world can open.
    static let byFx = """
        (() => {
          const roots = [];
          const walk = r => { roots.push(r); for (const el of r.querySelectorAll('*')) if (el.shadowRoot) walk(el.shadowRoot); };
          walk(document);
          globalThis.__readerTestByFx = fx => { for (const r of roots) { const el = r.querySelector('[data-fx="' + fx + '"]'); if (el) return el; } return null; };
          globalThis.__readerTestRoots = roots;
        })()
        """

    // MARK: The script

    @Test("the embedded script is the file in the source tree, installs once per document, and only in its world",
          .runLimit(.minutes(1)))
    func installsOnce() async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WebKitEngine/Reader/offstage-reader.js")
        #expect(ReaderScript.source + "\n" == (try String(contentsOf: file, encoding: .utf8)))

        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))
        #expect(try await page.reader("offstageReader.version") as? Int == ReaderScript.version)
        let first = try await page.reader("offstageReader.documentId") as? String
        let second = try await page.reader("offstageReader.documentId") as? String
        #expect(first != nil && first == second, "a second load of the same version keeps the installed object")
        #expect(try await page.pageScript("return typeof offstageReader") as? String == "undefined")
        // The source evaluates to its version, as a user script would.
        let evaluated = try await page.webView.evaluateJavaScript(ReaderScript.source, in: nil, contentWorld: ReaderPage.world)
        #expect((evaluated as? NSNumber)?.intValue == ReaderScript.version)
        #expect(ReaderPage.noWindowVisible)
    }

    /// Offstage's own reader calls report an exception with WebKit's message, which SPIGuard reads from WebKit's private
    /// key (`SPIScriptErrors`, ofs-5uz.23); the public description would say only "A JavaScript exception occurred".
    @Test("an exception in a reader call comes back with WebKit's message", .runLimit(.minutes(1)))
    func exceptionMessage() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))
        do {
            _ = try await page.reader("(() => { throw new Error('fx-reader-thrown') })()")
            Issue.record("the reader call did not throw")
        } catch let error as EngineError {
            guard case .scriptFailed(let message) = error else { Issue.record("not scriptFailed: \(error)"); return }
            #expect(message.contains("fx-reader-thrown"), "\(message)")
        }
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: Names (gaps 1 to 5)

    @Test("names close gaps 1 to 5 of NATIVE.md, and the further accname cases, on the names fixture, each with its source and flags",
          .runLimit(.minutes(1)))
    func namesCloseTheGaps() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))

        let reply = try await page.reader("""
            (() => {
              \(Self.byFx);
              const out = [];
              for (const r of globalThis.__readerTestRoots) for (const el of r.querySelectorAll('[data-gap]')) {
                const n = offstageReader.nameOf(el);
                out.push({ fx: el.dataset.fx, gap: el.dataset.gap, expectName: el.dataset.name, expectSource: el.dataset.source,
                           expectFlags: el.dataset.flags || '', name: n.name, source: n.source,
                           flags: ['css', 'visuallyHidden', 'ariaHidden', 'inAriaHidden'].filter(f => n[f]).join(' '), truncated: !!n.truncated });
              }
              return out;
            })()
            """)
        let rows = try #require(reply as? [[String: Any]])
        var gapsSeen: [String: Int] = [:]
        for row in rows {
            let fx = row["fx"] as? String ?? "?"
            gapsSeen[row["gap"] as? String ?? "?", default: 0] += 1
            #expect(row["name"] as? String == row["expectName"] as? String, "\(fx): name")
            #expect(row["source"] as? String == row["expectSource"] as? String, "\(fx): source")
            let flags = Set((row["flags"] as? String ?? "").split(separator: " ").map(String.init))
            let expected = Set((row["expectFlags"] as? String ?? "").split(separator: " ").map(String.init))
            #expect(flags == expected, "\(fx): flags \(flags.sorted()) against \(expected.sorted())")
            #expect(row["truncated"] as? Bool == false, "\(fx): truncated")
        }
        for gap in (0...5).map(String.init) { #expect(gapsSeen[gap, default: 0] >= 3, "gap \(gap) has \(gapsSeen[gap, default: 0]) cases") }
        // visibility:visible inside visibility:hidden, content:none, quotes, a control inside aria-hidden, and
        // aria-labelledby into an aria-hidden subtree.
        #expect(gapsSeen["extra", default: 0] == 5)
        #expect(Set(gapsSeen.keys).isSubset(of: Set((0...5).map(String.init) + ["extra"])), "gaps: \(gapsSeen)")
        try recordMeasurement("names", ["cases": rows.count, "byGap": gapsSeen,
                                        "right": rows.filter { $0["name"] as? String == $0["expectName"] as? String
                                                               && $0["source"] as? String == $0["expectSource"] as? String }.count])
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: The uid join

    @Test("the uid join resolves every uid node: client attributes, then the selector path for the rest", .runLimit(.minutes(2)))
    func joinResolvesEveryUID() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))
        #expect(SPIRegistry.isUsable(.clientAttributes) && SPIRegistry.isUsable(.selectorPath))

        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        let attributes = try await join.tagCandidates(frameKey: "main", token: "join")
        #expect(attributes.count > 40)
        let extraction = try await page.extract(attributes)
        let tags = ReaderJoin.tags(inJSON: extraction.text)
        let uidNodes = ExtractionTree(extraction.text).nodes.filter { $0.uid != nil }
        #expect(!uidNodes.isEmpty)
        #expect(Set(tags.values.map(\.frameKey)) == ["main"])

        // Ground truth: each uid's data-fx through WebKit's page-world handle (a read; nothing is written).
        var truth: [String: String] = [:]
        for node in uidNodes {
            let uid = node.uid!
            guard let handle = try await extraction.handle(forNodeIdentifier: uid),
                  let fx = try await page.webView.callAsyncJavaScript("return element.dataset ? (element.dataset.fx || null) : null",
                                                                       arguments: ["element": handle], in: nil, contentWorld: .page) as? String
            else { continue }
            truth[uid] = fx
        }
        #expect(truth.count >= 30)

        let tagged = uidNodes.compactMap { node in tags[node.uid!].map { (node.uid!, $0.index) } }
        let taggedFx = try await page.reader("indexes.map(i => { const el = offstageReader.element(i, 'join'); return el && el.dataset ? (el.dataset.fx || null) : null; })",
                                             ["indexes": tagged.map(\.1)]) as? [Any] ?? []
        var joined: [String: String] = [:]
        for (offset, entry) in tagged.enumerated() where offset < taggedFx.count {
            if let fx = taggedFx[offset] as? String { joined[entry.0] = fx }
        }
        let misses = uidNodes.map(\.uid!).filter { tags[$0] == nil }
        let paths = await join.selectorPaths(for: misses, in: extraction)
        let pathFx = try await page.reader("paths.map(p => { const el = offstageReader.element({ path: p }); return el && el.dataset ? (el.dataset.fx || null) : null; })",
                                           ["paths": misses.compactMap { paths[$0] }]) as? [Any] ?? []
        for (offset, uid) in misses.filter({ paths[$0] != nil }).enumerated() where offset < pathFx.count {
            if let fx = pathFx[offset] as? String { joined[uid] = fx }
        }
        for (uid, fx) in truth { #expect(joined[uid] == fx, "uid \(uid): joined \(joined[uid] ?? "nothing") against \(fx)") }
        let cardUID = truth.first { $0.value == "listener-only-card" }?.key
        #expect(cardUID != nil && tags[cardUID!] == nil && paths[cardUID!] != nil,
                "the listener-only card has a uid, is no candidate, and resolves through the selector path")

        // Names by index equal the script's names by element, and gap 5's candidates are hinted.
        let names = try await page.reader("offstageReader.names('join', indexes)", ["indexes": tagged.map(\.1)]) as? [Any] ?? []
        for (offset, entry) in tagged.enumerated() {
            guard let fx = truth[entry.0], let expected = try await page.reader("\(Self.byFx), __readerTestByFx(fx).dataset.name", ["fx": fx]) as? String,
                  offset < names.count else { continue }
            #expect((names[offset] as? [String: Any])?["name"] as? String == expected, "\(fx): name by index")
        }
        let hinted = try await page.reader("offstageReader.hints('join').ariaHidden.map(i => offstageReader.element(i, 'join').dataset.fx || '')") as? [String] ?? []
        #expect(Set(["aria-hidden-count", "aria-hidden-glyph", "aria-hidden-nested"]).isSubset(of: Set(hinted)), "hinted: \(hinted)")
        #expect(try await join.release(token: "join"))
        #expect(try await join.release(token: "join") == false, "a read is released once")
        #expect(try await page.reader("offstageReader.element(0, 'join')") == nil, "a released read resolves nothing")
        #expect(ReaderPage.noWindowVisible)
    }

    @Test("a read's candidate handles in slices: enumerate's first ones, then handles' slices, each handle the candidate at its index; none past the end or for an unknown read",
          .runLimit(.minutes(1)))
    func candidateSlices() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))

        let first = try #require(try await page.reader("offstageReader.enumerate('slices', 3)") as? [String: Any])
        let count = try #require(first["count"] as? Int)
        let head = try #require(first["handles"] as? [Any])
        #expect(count > 10 && head.count == 3)
        let middle = try #require(try await page.reader("offstageReader.handles('slices', 3, 4)") as? [Any])
        let tail = try #require(try await page.reader("offstageReader.handles('slices', count - 2, 5)", ["count": count]) as? [Any])
        #expect(middle.count == 4 && tail.count == 2)
        #expect((try await page.reader("offstageReader.handles('slices', count, 5)", ["count": count]) as? [Any])?.isEmpty == true)
        #expect((try await page.reader("offstageReader.handles('unknown', 0, 5)") as? [Any])?.isEmpty == true)
        let indexed = Array(zip(0..., head)) + Array(zip(3..., middle)) + Array(zip((count - 2)..., tail))
        for (index, handle) in indexed {
            #expect(handle is WKJSHandle, "candidate \(index) came back as a handle")
            let same = try await page.reader("h === offstageReader.element(i, 'slices')", ["h": handle, "i": index]) as? Bool
            #expect(same == true, "handle \(index) is candidate \(index)")
        }
        #expect(try await ReaderJoin(webView: page.webView, world: ReaderPage.world).release(token: "slices"))
        #expect(ReaderPage.noWindowVisible)
    }

    @Test("the join's slices share one timeout: none left fails the tagging as a timed-out call", .runLimit(.minutes(1)))
    func tagCandidatesTimeout() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))
        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        await #expect(throws: EngineError.timedOut(operation: "reader script")) {
            _ = try await join.tagCandidates(frameKey: "main", token: "spent", timeout: .zero)
        }
        #expect(try await join.tagCandidates(frameKey: "main", token: "spent").count > 40)
        #expect(try await join.release(token: "spent"))
        #expect(ReaderPage.noWindowVisible)
    }

    @Test("the join is right on a page that patches setAttribute, and the page sees no write", .runLimit(.minutes(1)))
    func joinIgnoresAPatchedSetAttribute() async throws {
        let server = try await FixtureServer.start(serving: FixtureServer.readerFixtureDirectory)
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(URL(string: server.url("misdirect.html").absoluteString + "?mode=neighbor")!))

        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        let extraction = try await page.extract(try await join.tagCandidates(frameKey: "main", token: "misdirect"))
        let tags = ReaderJoin.tags(inJSON: extraction.text)
        let uidNodes = ExtractionTree(extraction.text).nodes.filter { $0.uid != nil }
        var checked = 0
        for node in uidNodes {
            guard let tag = tags[node.uid!], let handle = try await extraction.handle(forNodeIdentifier: node.uid!),
                  let truth = try await page.webView.callAsyncJavaScript("return element.dataset && element.dataset.fx ? element.textContent : null",
                                                                          arguments: ["element": handle], in: nil, contentWorld: .page) as? String
            else { continue }
            let named = try await page.reader("offstageReader.names('misdirect', [i])[0]", ["i": tag.index]) as? [String: Any]
            #expect(named?["name"] as? String == truth, "uid \(node.uid!)")
            checked += 1
        }
        #expect(checked == 28, "12 buttons, 12 links and 4 shadow buttons")
        #expect(try await page.pageScript("return window.__misdirect.writes") as? Int == 0)
        #expect(ReaderPage.noWindowVisible)
    }

    /// The uid of the element with data-fx `fx` among the extraction's uid nodes named `nodeName`, found through
    /// WebKit's page-world handle (a read; nothing is written).
    private func uid(ofFx fx: String, nodeName: String, in extraction: TextExtraction, page: ReaderPage) async throws -> String? {
        for node in ExtractionTree(extraction.text).nodes where node.uid != nil && node.nodeName == nodeName {
            guard let handle = try await extraction.handle(forNodeIdentifier: node.uid!) else { continue }
            let found = try await page.webView.callAsyncJavaScript("return element.dataset ? (element.dataset.fx || null) : null",
                                                                   arguments: ["element": handle], in: nil, contentWorld: .page) as? String
            if found == fx { return node.uid }
        }
        return nil
    }

    @Test("a uid node in a closed shadow root joins in the planned world, and stays unjoined where closed roots are unreadable",
          .runLimit(.minutes(2)))
    func closedShadowRootJoin() async throws {
        let (first, second) = try await FixtureServer.startPair(serving: FixtureServer.readerFixtureDirectory)
        defer { first.stop(); second.stop() }
        let page = try await ReaderPage.make()
        try await loadARIAFixture(page, first)

        // The planned world (allowAccessingClosedShadowRoots): the closed root's button is a candidate, its index
        // names it, its selector path reaches it, and a point for it hits it through the closed root.
        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        let extraction = try await page.extract(try await join.tagCandidates(frameKey: "main", token: "closed"))
        let closedUID = try #require(try await uid(ofFx: "shadow-closed-button", nodeName: "button", in: extraction, page: page),
                                     "WebKit gives the closed root's button a uid")
        let tag = try #require(ReaderJoin.tags(inJSON: extraction.text)[closedUID], "the closed root's button is a tagged candidate")
        let byIndex = try await page.reader("""
            (() => { const el = offstageReader.element(i, 'closed');
                     return [el.dataset.fx, el.getRootNode().mode, offstageReader.nameOf(el).name, offstageReader.refFor(el)]; })()
            """, ["i": tag.index]) as? [String] ?? []
        #expect(byIndex.prefix(3) == ["shadow-closed-button", "closed", "Closed shadow action"], "\(byIndex)")
        let path = try #require(await join.selectorPaths(for: [closedUID], in: extraction)[closedUID])
        let viaPath = try await page.reader("""
            (() => { const el = offstageReader.element({ path: p }); return [offstageReader.pathStatus(p).status, el ? el.dataset.fx : '']; })()
            """, ["p": path]) as? [String]
        #expect(viaPath == ["ok", "shadow-closed-button"])
        let point = try await page.reader("offstageReader.point(ref, { scroll: true })", ["ref": byIndex.last ?? ""]) as? [String: Any] ?? [:]
        #expect(point["hit"] as? Bool == true, "\(point)")
        #expect(try await join.release(token: "closed"))

        // A world that cannot read closed roots: the button has a uid but is no candidate, and its selector path
        // stops at the host.
        let openJoin = ReaderJoin(webView: page.webView, world: ReaderPage.openRootsWorld)
        let openExtraction = try await page.extract(try await openJoin.tagCandidates(frameKey: "main", token: "open"))
        let openUID = try #require(try await uid(ofFx: "shadow-closed-button", nodeName: "button", in: openExtraction, page: page))
        #expect(ReaderJoin.tags(inJSON: openExtraction.text)[openUID] == nil, "no candidate where closed roots are unreadable")
        let openCandidates = try await page.reader("offstageReader.enumerate('open').length", world: ReaderPage.openRootsWorld) as? Int ?? -1
        let plannedCandidates = try await page.reader("offstageReader.enumerate('closed-count').length") as? Int ?? -1
        _ = try await join.release(token: "closed-count")
        // The closed root holds one button. Any other difference would be a user-agent root walked by mistake.
        #expect(plannedCandidates - openCandidates == 1, "candidates \(plannedCandidates) in the planned world, \(openCandidates) without closed roots")
        // What the planned world's `shadowRoot` hands out, by host and mode (for ofs-vhe.2): author roots on custom
        // elements, and user-agent roots on built-in controls, which the script skips.
        let exposed = try await page.reader("""
            (() => {
              const author = new Set(['article', 'aside', 'blockquote', 'body', 'div', 'footer', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header', 'main', 'nav', 'p', 'section', 'span']);
              const out = {};
              const walk = root => {
                for (const el of root.querySelectorAll('*')) {
                  const r = el.shadowRoot;
                  if (!r) continue;
                  const isAuthor = el.namespaceURI === 'http://www.w3.org/1999/xhtml' && (el.localName.includes('-') || author.has(el.localName));
                  const key = (isAuthor ? 'author ' : 'user-agent ') + (el.localName.includes('-') ? 'custom' : el.localName) + ' ' + r.mode;
                  out[key] = (out[key] || 0) + 1;
                  if (isAuthor) walk(r);
                }
              };
              walk(document);
              return out;
            })()
            """) as? [String: Int] ?? [:]
        let openPath = try #require(await openJoin.selectorPaths(for: [openUID], in: openExtraction)[openUID])
        let openStatus = try await page.reader("offstageReader.pathStatus(p)", ["p": openPath], world: ReaderPage.openRootsWorld) as? [String: Any]
        #expect(openStatus?["status"] as? String == "no-shadow-root", "\(openStatus ?? [:])")
        _ = try await openJoin.release(token: "open")
        try recordMeasurement("closed-shadow", [
            "plannedWorld": ["tagged": true, "nameRight": byIndex.count > 2 && byIndex[2] == "Closed shadow action",
                             "pathStatus": viaPath?.first ?? "", "pathSteps": path.components(separatedBy: "],[").count,
                             "pointHit": point["hit"] as? Bool ?? false],
            "openRootsWorld": ["tagged": false, "pathStatus": openStatus?["status"] as? String ?? ""],
            "candidates": ["plannedWorld": plannedCandidates, "openRootsWorld": openCandidates],
            "shadowRootsExposedInPlannedWorld": exposed,
        ])
        #expect(ReaderPage.noWindowVisible)
    }

    @Test("a selector path resolves only when its selectors agree on one element; one the DOM made ambiguous resolves to nothing",
          .runLimit(.minutes(1)))
    func selectorPathResolution() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))
        func resolve(_ paths: [String]) async throws -> [[String]] {
            try await page.reader("""
                paths.map(p => { const s = offstageReader.pathStatus(p); const el = offstageReader.element({ path: p });
                                 return [s.status, el ? (el.dataset.fx || el.localName) : '', String(s.errors || 0), el && el.dataset.clone ? 'clone' : '',
                                         String(s.repaired || 0)]; })
                """, ["paths": paths]) as? [[String]] ?? []
        }
        func path(_ steps: String) -> String { #"{"version":1,"selectors":"# + steps + "}" }

        // Synthetic paths in WebKit's shape: [[alternatives of step 1], [alternatives inside its shadow root], ...].
        let cases: [(String, [String])] = [
            (path(##"[["#size","SELECT[data-fx=select-label-for]"]]"##), ["ok", "select-label-for", "0", "", "0"]),
            (path(##"[["#gone","#size"]]"##), ["ok", "select-label-for", "0", "", "0"]),
            (path(##"[["!bad","#size"]]"##), ["ok", "select-label-for", "1", "", "0"]),
            (path(##"[["!bad"]]"##), ["none", "", "1", "", "0"]),
            (path(##"[["FX-LABELED"],["BUTTON"]]"##), ["ok", "labelledby-in-shadow", "0", "", "0"]),
            (path(##"[["BUTTON"]]"##), ["ambiguous", "", "0", "", "0"]),
            (path(##"[["#size","SELECT"]]"##), ["ambiguous", "", "0", "", "0"]),
            (path(##"[["#size","#dual"]]"##), ["ambiguous", "", "0", "", "0"]),
            (path(##"[["#no-such-element"]]"##), ["none", "", "0", "", "0"]),
            // A <select> has a user-agent shadow root, which the planned world can see; the script does not enter it.
            (path(##"[["#size"],["BUTTON"]]"##), ["no-shadow-root", "", "0", "", "0"]),
            (path("[]"), ["invalid", "", "0", "", "0"]),
            ("not json", ["invalid", "", "0", "", "0"]),
            // Ids WebKit writes unescaped: they parse once the leading id is escaped.
            (path(##"[["#:r1:"]]"##), ["ok", "id-colons", "0", "", "1"]),
            (path(##"[["#note's > A"]]"##), ["ok", "id-apostrophe", "0", "", "1"]),
            (path(##"[["#note-1.2 > A","#note-1.2 > A:first-child"]]"##), ["ok", "id-dot-digit", "0", "", "2"]),
        ]
        let synthetic = try await resolve(cases.map(\.0))
        for (index, (json, expected)) in cases.enumerated() {
            #expect(index < synthetic.count && synthetic[index] == expected, "\(json): \(index < synthetic.count ? synthetic[index] : [])")
        }

        // WebKit's own path for the listener-only card, before and after page script inserts a copy next to it.
        let extraction = try await page.extract()
        let cardUID = try #require(try await uid(ofFx: "listener-only-card", nodeName: "div", in: extraction, page: page))
        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        let cardPath = try #require(await join.selectorPaths(for: [cardUID], in: extraction)[cardUID])
        let before = try await resolve([cardPath]).first ?? []
        #expect(before.prefix(2) == ["ok", "listener-only-card"], "\(before)")
        _ = try await page.pageScript("""
            const card = document.querySelector('[data-fx=listener-only-card]');
            const copy = card.cloneNode(true);
            copy.dataset.clone = '1';
            card.after(copy);
            return true;
            """)
        let after = try await resolve([cardPath]).first ?? []
        // WebKit's own paths for the elements with unescaped ids resolve to them.
        var oddIDs: [String: [String]] = [:]
        for (fx, nodeName) in [("id-colons", "button"), ("id-apostrophe", "a"), ("id-dot-digit", "a")] {
            guard let oddUID = try await uid(ofFx: fx, nodeName: nodeName, in: extraction, page: page),
                  let oddPath = await join.selectorPaths(for: [oddUID], in: extraction)[oddUID] else {
                Issue.record("\(fx): no uid or no selector path")
                continue
            }
            let result = try await resolve([oddPath]).first ?? []
            oddIDs[fx] = result
            #expect(result.prefix(2) == ["ok", fx], "\(fx): \(result)")
        }
        // Either the path still singles out the original (it holds a position), or it is ambiguous now; never the copy.
        #expect(after.first == "ambiguous" || (after.first == "ok" && after[1] == "listener-only-card" && after[3].isEmpty), "\(after)")
        try recordMeasurement("selector-path", ["syntheticCases": cases.count,
                                                "syntheticRight": zip(cases, synthetic).filter { $0.0.1 == $0.1 }.count,
                                                "cardBefore": before.first ?? "", "cardAfterCopy": after.first ?? "",
                                                "unescapedIDs": oddIDs.mapValues { ["status": $0.first ?? "", "repaired": $0.last ?? ""] },
                                                "cardPathAlternatives": cardPath.components(separatedBy: "\",\"").count])
        #expect(ReaderPage.noWindowVisible)
    }

    @Test("orphans match by place: same-text twins after a scroll, without text, and a removed or changed twin matches nothing",
          .runLimit(.minutes(1)))
    func orphansByPlace() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))
        // Scroll the twins into view, far below the top, before the read.
        let scrolled = try await page.reader("""
            (() => { const box = document.querySelector('[data-fx=twin-listbox]').getBoundingClientRect();
                     window.scrollTo(0, Math.round(box.top + window.scrollY - 100)); return window.scrollY; })()
            """) as? NSNumber
        let scrollY = scrolled?.doubleValue ?? 0
        #expect(scrollY > 2000)

        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        let extraction = try await page.extract(try await join.tagCandidates(frameKey: "main", token: "twins"))
        let nodes = ExtractionTree(extraction.text).nodes

        // The extraction's coordinate space: a uid node's rect against its element's viewport and document boxes.
        let farRect = try #require(nodes.first { $0.uid != nil && ($0.url ?? "").hasSuffix("#far") }?.rect)
        let boxes = try await page.reader("""
            (() => { const b = document.querySelector('[data-fx=far-link]').getBoundingClientRect();
                     return [b.left, b.top, b.left + window.scrollX, b.top + window.scrollY]; })()
            """) as? [Double] ?? []
        try #require(boxes.count == 4)
        let againstViewport = (farRect["x"]! - boxes[0], farRect["y"]! - boxes[1])
        let againstDocument = (farRect["x"]! - boxes[2], farRect["y"]! - boxes[3])
        // Measured on 27.3: the viewport's (within 0.4 px), not the document's (off by the scroll).
        #expect(abs(againstViewport.0) <= 1 && abs(againstViewport.1) <= 1,
                "extraction rect minus viewport box \(againstViewport), minus document box \(againstDocument), scrollY \(scrollY)")

        let twins = nodes.filter { $0.uid == nil && $0.role == "option" && $0.text == "Same" }
        #expect(twins.count == 3)
        let described: [[String: Any]] = twins.map { ["nodeName": $0.nodeName, "role": "option", "text": $0.text, "rect": $0.rect ?? [:]] }
        let textless = described.map { $0.filter { $0.key != "text" } }
        let placeless = described.map { $0.filter { $0.key != "rect" } }
        func match(_ descriptions: [[String: Any]]) async throws -> [String] {
            try await page.reader("""
                offstageReader.orphans(ds).map(r => r.status === 'ok' ? offstageReader.element({ ref: r.ref }).dataset.fx : r.status + (r.reason ? ':' + r.reason : ''))
                """, ["ds": descriptions]) as? [String] ?? []
        }
        let twinsInOrder = ["twin-1", "twin-2", "twin-3"]
        let byPlace = try await match(described)
        #expect(byPlace == twinsInOrder, "same text: the place decides")
        #expect(try await match(textless) == twinsInOrder, "no text: the place alone")
        #expect(try await match(placeless) == ["ambiguous", "ambiguous", "ambiguous"], "same text, no place")
        // The descriptions hold the viewport at the read: after the page scrolls, their elements are elsewhere.
        _ = try await page.reader("window.scrollBy(0, 300)")
        let afterScroll = try await match(described)
        #expect(afterScroll == ["none:far", "none:far", "none:far"])
        _ = try await page.reader("window.scrollTo(0, y)", ["y": scrollY])
        #expect(try await match(described) == twinsInOrder)

        // The read's descriptions after page script removes the middle twin (the others stay where they were) and
        // then changes the first twin's text.
        _ = try await page.pageScript("document.querySelector('[data-fx=twin-2]').remove(); return true")
        let afterRemoval = try await match(described)
        #expect(afterRemoval == ["twin-1", "none:far", "twin-3"])
        #expect(try await match(textless) == ["twin-1", "none:far", "twin-3"])
        _ = try await page.pageScript("document.querySelector('[data-fx=twin-1]').textContent = 'Other'; return true")
        let afterEdit = try await match(described)
        #expect(afterEdit.first == "none:text")
        #expect(try await join.release(token: "twins"))
        try recordMeasurement("orphans-by-place", [
            "scrollY": scrollY, "extractionMinusViewport": [againstViewport.0, againstViewport.1],
            "extractionMinusDocument": [againstDocument.0, againstDocument.1], "twins": twins.count,
            "byPlace": byPlace, "afterScroll300": afterScroll, "afterRemoval": afterRemoval, "afterTextChange": afterEdit,
        ])
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: Orphans and refs

    /// The fixture's widgets WebKit gives no uid, as the extraction describes them.
    private func orphanDescriptions(_ extraction: TextExtraction) -> [[String: Any]] {
        ExtractionTree(extraction.text).nodes.filter { node in
            node.uid == nil && (node.nodeName == "summary" || node.role.map(Self.actionableRoles.contains) == true)
        }.map { node in
            var description: [String: Any] = ["nodeName": node.nodeName, "text": node.text]
            if let role = node.role { description["role"] = role }
            if let rect = node.rect { description["rect"] = rect }
            return description
        }
    }

    private func loadARIAFixture(_ page: ReaderPage, _ server: FixtureServer) async throws {
        #expect(try await page.load(server.url("aria.html")))
        // The custom elements upgrade synchronously; the frames load on their own and are not needed here.
        try await Task.sleep(for: .milliseconds(300))
    }

    @Test("every uid-less widget on the ARIA fixture gets a ref with an actionable role; ElementInternals stays generic",
          .runLimit(.minutes(1)))
    func orphanRefs() async throws {
        let (first, second) = try await FixtureServer.startPair(serving: FixtureServer.readerFixtureDirectory)
        defer { first.stop(); second.stop() }
        let page = try await ReaderPage.make()
        try await loadARIAFixture(page, first)
        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        let attributes = try await join.tagCandidates(frameKey: "main", token: "aria")
        let extraction = try await page.extract(attributes)

        // From the extraction's descriptions of its uid-less nodes.
        let descriptions = orphanDescriptions(extraction)
        let results = try #require(try await page.reader("offstageReader.orphans(descriptions)", ["descriptions": descriptions]) as? [[String: Any]])
        #expect(results.count == descriptions.count)
        var described: [String: String] = [:]
        var describedWithoutKey: [String] = []
        for result in results {
            #expect(result["status"] as? String == "ok", "\(result)")
            let role = result["role"] as? String ?? ""
            #expect(Self.actionableRoles.contains(role), "\(result)")
            guard let ref = result["ref"] as? String else { continue }
            if let fx = try await page.reader("offstageReader.element({ ref }).dataset.fx || null", ["ref": ref]) as? String {
                described[fx] = role
            } else {
                describedWithoutKey.append("\(role)|\(result["name"] as? String ?? "")")
            }
        }
        // With client attributes on candidates, the extraction keeps <summary> as a node of its own (without them it
        // folds the summary into plain text, which `uncovered` below still finds).
        #expect(described == ["option-banana": "option", "option-cherry": "option", "option-small": "option", "shadow-role-tab": "tab",
                              "summary-closed": "button", "summary-open": "button"],
                "described orphans: \(described)")
        // The grid's two action cells: gridcells with a button inside, no tabindex, so no uid of their own.
        #expect(describedWithoutKey.sorted() == ["gridcell|Edit 1.0", "gridcell|Edit 2.0"])

        // From the read's candidates no uid covers: also finds <summary>, which this extraction request folds into text.
        let covered = Array(Set(ReaderJoin.tags(inJSON: extraction.text).values.map(\.index)))
        let uncovered = try #require(try await page.reader(
            "offstageReader.uncovered('aria', covered).map(o => [o.role, o.name, offstageReader.element(o.index, 'aria').dataset.fx || ''])",
            ["covered": covered]) as? [[String]])
        var found: [String: String] = [:]
        var extras: [String] = []
        let expected = ["option-banana": "option", "option-cherry": "option", "option-small": "option",
                        "shadow-role-tab": "tab", "summary-closed": "button", "summary-open": "button"]
        for entry in uncovered {
            #expect(Self.actionableRoles.contains(entry[0]), "\(entry)")
            if expected[entry[2]] != nil { found[entry[2]] = entry[0] } else { extras.append(entry[2].isEmpty ? entry[0] : entry[2]) }
        }
        #expect(found == expected, "uncovered orphans: \(found)")
        // Besides the gridcells, only the links this request's default skips for being nearly transparent.
        #expect(Set(extras).isSubset(of: ["gridcell", "opacity-zero", "opacity-faint", "opacity-hover-reveal", "opacity-permalink"]), "extras: \(extras)")
        let names = Set(try await page.reader("offstageReader.uncovered('aria', covered).map(o => o.name)", ["covered": covered]) as? [String] ?? [])
        #expect(Set(["Banana", "Cherry", "Small", "Shadow tab", "More options", "Open section"]).isSubset(of: names))

        // ElementInternals-only widgets: WebKit gives them uids (so they are no orphans), and their role stays generic.
        let internals = try await page.reader("['internals-switch', 'internals-checkbox'].map(fx => offstageReader.roleOf(document.querySelector('[data-fx=' + fx + ']')))")
        #expect(internals as? [String] == ["generic", "generic"])
        // The gap's pin (ofs-xqd.38): WebKit's extraction gives these two no role, label or aria-* key (checked on macOS
        // 27.3.1, WebKit 22626.1.17.11.7). A WebKit that starts to closes the gap with no grant: revisit then.
        let custom = ExtractionTree(extraction.text).nodes.filter { ["fx-toggle", "fx-check"].contains($0.nodeName) }
        #expect(custom.count == 2 && custom.allSatisfy { node in
            node.uid != nil && node.fields.keys.allSatisfy { !$0.hasPrefix("aria-") && $0 != "role" && $0 != "label" }
        }, "WebKit's extraction now describes an ElementInternals widget, so revisit ofs-xqd.38: \(custom.map { $0.fields.filter { $0.key != "children" } })")
        #expect(ReaderPage.noWindowVisible)
    }

    @Test("a ref stays the same across reads and reports stale after replace, removal, navigation and back", .runLimit(.minutes(2)))
    func refLifetime() async throws {
        let (first, second) = try await FixtureServer.startPair(serving: FixtureServer.readerFixtureDirectory)
        defer { first.stop(); second.stop() }
        let page = try await ReaderPage.make()
        try await loadARIAFixture(page, first)

        func orphanRefs() async throws -> [String: String] {
            let descriptions = orphanDescriptions(try await page.extract())
            let results = try await page.reader("offstageReader.orphans(descriptions).map(r => r.ref ? [r.ref, offstageReader.element({ ref: r.ref }).dataset.fx || ''] : null)",
                                                ["descriptions": descriptions]) as? [Any] ?? []
            var refs: [String: String] = [:]
            for case let pair as [String] in results where !pair[1].isEmpty { refs[pair[1]] = pair[0] }
            return refs
        }
        func resolve(_ refs: [String]) async throws -> [[String: Any]] {
            try await page.reader("offstageReader.resolve(refs)", ["refs": refs]) as? [[String: Any]] ?? []
        }

        let before = try await orphanRefs()
        #expect(before.count == 4, "the three options and the shadow tab")
        #expect(try await orphanRefs() == before, "a second read gives every element the same ref")
        #expect(try await resolve(Array(before.values)).allSatisfy { $0["status"] as? String == "ok" })

        // Page script replaces one option by a clone and removes another.
        _ = try await page.pageScript("""
            const banana = document.querySelector('[data-fx=option-banana]');
            banana.replaceWith(banana.cloneNode(true));
            document.querySelector('[data-fx=option-cherry]').remove();
            return true;
            """)
        let afterEdit = try await resolve([before["option-banana"]!, before["option-cherry"]!, before["option-small"]!])
        #expect(afterEdit.map { $0["status"] as? String } == ["stale", "stale", "ok"])
        #expect(afterEdit.prefix(2).allSatisfy { $0["reason"] as? String == "detached" })
        let reread = try await orphanRefs()
        #expect(reread["option-banana"] != nil && reread["option-banana"] != before["option-banana"], "the clone gets a new ref")
        #expect(reread["option-cherry"] == nil)
        #expect(reread["option-small"] == before["option-small"])

        // A new document: every old ref is stale.
        let oldDocument = try await page.reader("offstageReader.documentId") as? String
        _ = try await page.pageScript("window.__readerTestMarker = 1; return true")
        #expect(try await page.load(first.url("aria-frame.html?origin=nav")))
        let afterNavigation = try await resolve(Array(before.values))
        #expect(afterNavigation.allSatisfy { $0["status"] as? String == "stale" && $0["reason"] as? String == "document" })

        // Back: whether WebKit restores the page from its cache or loads it again, the old refs stay stale.
        #expect(try await page.goBack())
        let restored = try await page.pageScript("return window.__readerTestMarker === 1") as? Bool ?? false
        let newDocument = try await page.reader("offstageReader.documentId") as? String
        #expect(newDocument != nil && newDocument != oldDocument)
        let afterBack = try await resolve(Array(before.values))
        #expect(afterBack.allSatisfy { $0["status"] as? String == "stale" }, "after back (restored from the page cache: \(restored))")
        // Restored from the back-forward cache, the old JS objects are back and only the pageshow rotation makes the
        // refs stale; loaded again, the registry is new anyway. Which one happened is recorded, not required.
        try recordMeasurement("ref-lifetime", ["backRestoredFromPageCache": restored, "refsBefore": before.count,
                                               "staleAfterBack": afterBack.filter { $0["status"] as? String == "stale" }.count])
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: Points

    @Test("a point for a ref: the element's box, its child's box, a covered element, and one below the fold", .runLimit(.minutes(1)))
    func points() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-names.html")))
        let refs = try #require(try await page.reader("\(Self.byFx), fxs.map(fx => offstageReader.refFor(__readerTestByFx(fx)))",
                                                      ["fxs": ["css-after", "zero-box-link", "covered-button", "far-link"]]) as? [String])
        func point(_ ref: String, scroll: Bool = false) async throws -> [String: Any] {
            try await page.reader("offstageReader.point(ref, { scroll })", ["ref": ref, "scroll": scroll]) as? [String: Any] ?? [:]
        }

        let plain = try await point(refs[0])
        #expect(plain["status"] as? String == "ok" && plain["hit"] as? Bool == true && plain["via"] as? String == "box")
        if let rect = plain["rect"] as? [String: Double], let x = plain["x"] as? Double, let y = plain["y"] as? Double {
            #expect(x >= rect["x"]! && x <= rect["x"]! + rect["width"]! && y >= rect["y"]! && y <= rect["y"]! + rect["height"]!)
        } else {
            Issue.record("no rect or point: \(plain)")
        }
        let zero = try await point(refs[1])
        #expect(zero["hit"] as? Bool == true && zero["via"] as? String == "child", "\(zero)")
        let covered = try await point(refs[2])
        #expect(covered["hit"] as? Bool == false && covered["hitTag"] as? String == "span", "\(covered)")
        let far = try await point(refs[3])
        #expect(far["inViewport"] as? Bool == false && far["hit"] is NSNull, "\(far)")
        let scrolled = try await point(refs[3], scroll: true)
        #expect(scrolled["scrolled"] as? Bool == true && scrolled["inViewport"] as? Bool == true && scrolled["hit"] as? Bool == true, "\(scrolled)")
        let stale = try await point("s0.1")
        #expect(stale["status"] as? String == "stale")
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: Invisibility

    /// A page-world MutationObserver standing in for page script: every record in the document, its open shadow
    /// roots and its same-origin frames, plus the page's globals and attribute count.
    private static let watchInstall = """
        const w = { records: 0 };
        const mo = new MutationObserver(list => { w.records += list.length; });
        const options = { subtree: true, attributes: true, childList: true, characterData: true };
        const roots = [];
        const add = root => {
          mo.observe(root, options); roots.push(root);
          for (const el of root.querySelectorAll('*')) {
            if (el.shadowRoot) add(el.shadowRoot);
            if (el.localName === 'iframe') { try { if (el.contentDocument) add(el.contentDocument); } catch (e) {} }
          }
        };
        add(document);
        const attributes = () => roots.reduce((sum, root) => sum + Array.from(root.querySelectorAll('*')).reduce((s, el) => s + el.attributes.length, 0), 0);
        w.read = () => { w.records += mo.takeRecords().length; return { records: w.records, attributes: attributes(), globals: Object.getOwnPropertyNames(window).length, reader: typeof offstageReader }; };
        window.__readerTestWatch = w;
        return JSON.stringify(w.read());
        """

    @Test("nothing the script does is visible to page script: no record, no attribute, no global", .runLimit(.minutes(2)))
    func invisibleToPageScript() async throws {
        let (first, second) = try await FixtureServer.startPair(serving: FixtureServer.readerFixtureDirectory)
        let names = try await FixtureServer.start()
        defer { first.stop(); second.stop(); names.stop() }
        for url in [names.url("reader-names.html"), first.url("aria.html")] {
            let page = try await ReaderPage.make()
            #expect(try await page.load(url))
            try await Task.sleep(for: .milliseconds(300))
            let before = try JSONSerialization.jsonObject(with: Data((try await page.pageScript(Self.watchInstall) as? String ?? "").utf8)) as? [String: Any]
            // Globals the watch itself added are already counted in `before`.

            let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
            let attributes = try await join.tagCandidates(frameKey: "main", token: "quiet")
            let extraction = try await page.extract(attributes)
            let indexes = Array(Set(ReaderJoin.tags(inJSON: extraction.text).values.map(\.index))).sorted()
            _ = try await page.reader("offstageReader.names('quiet', indexes)", ["indexes": indexes])
            _ = try await page.reader("offstageReader.hints('quiet')")
            let refs = try await page.reader("offstageReader.refs('quiet', indexes)", ["indexes": indexes]) as? [Any] ?? []
            let liveRefs = refs.compactMap { $0 as? String }
            _ = try await page.reader("offstageReader.orphans(descriptions)", ["descriptions": orphanDescriptions(extraction)])
            _ = try await page.reader("offstageReader.resolve(refs)", ["refs": liveRefs])
            _ = try await page.reader("refs.map(ref => offstageReader.point(ref))", ["refs": liveRefs])
            _ = try await page.reader("offstageReader.release('quiet')")
            #expect(!liveRefs.isEmpty)

            let after = try JSONSerialization.jsonObject(with: Data((try await page.pageScript("return JSON.stringify(window.__readerTestWatch.read())") as? String ?? "").utf8)) as? [String: Any]
            #expect(after?["records"] as? Int == 0, "\(url.lastPathComponent): mutation records \(after ?? [:])")
            #expect(after?["attributes"] as? Int == before?["attributes"] as? Int, "\(url.lastPathComponent): attribute count")
            #expect(after?["globals"] as? Int == before?["globals"] as? Int, "\(url.lastPathComponent): page globals")
            #expect(after?["reader"] as? String == "undefined")
            #expect(page.refusedNavigations == 0)
        }
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: Guards

    @Test("the join's private calls throw instead of running when their selectors are stubbed", .runLimit(.minutes(1)))
    func stubbedJoinThrows() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        // The page's web view carries a view of this test's own, so the stub below reaches its guards alone.
        let features = RegistrySwap.ownFeatures()
        features.attach(to: page.webView)
        #expect(try await page.load(server.url("reader-names.html")))
        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        let attributes = Array(try await join.tagCandidates(frameKey: "main", token: "stub").prefix(1))
        let extraction = try await page.extract()
        let uid = try #require(ExtractionTree(extraction.text).nodes.compactMap(\.uid).first)
        let handle = try #require(try await extraction.handle(forNodeIdentifier: uid))

        // Stub only the symbols each feature adds, never the extraction core the page's own read needs.
        let core = Set(SPIFeature.textExtraction.requiredSymbols)
        let extras = (SPIFeature.clientAttributes.requiredSymbols + SPIFeature.selectorPath.requiredSymbols).filter { !core.contains($0) }
        #expect(extras.count == 2)
        RegistrySwap.stub(entries: extras, in: features)
        #expect(!features.isUsable(.clientAttributes) && !features.isUsable(.selectorPath))
        #expect(features.isUsable(.textExtraction))
        await #expect(throws: SPIError.self) { _ = try await page.extract(attributes) }
        await #expect(throws: SPIError.self) { _ = try await SPIWebView(page.webView).selectorPath(for: handle) }
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: Corpus

    @Test("the 368 caret back-links on the Wikipedia corpus page get their CSS name through the join", .runLimit(.minutes(1)),
          .enabled(if: CorpusServer.recordingAvailable, CorpusServer.missing))
    func wikipediaBacklinks() async throws {
        let server = try #require(CorpusServer(port: 18773), "the corpus recording is missing (harness/corpus/data)")
        defer { server.stop() }
        let address = try #require(try await server.pageURLs().first { $0.contains("wikipedia") })
        let page = try await ReaderPage.make()
        #expect(try await page.load(URL(string: address)!, timeout: .seconds(60)))
        try await waitForStableText(page)

        let clock = ContinuousClock()
        let join = ReaderJoin(webView: page.webView, world: ReaderPage.world)
        var start = clock.now
        let attributes = try await join.tagCandidates(frameKey: "main", token: "wiki")
        let enumerateTime = clock.now - start
        start = clock.now
        let extraction = try await page.extract(attributes)
        let extractTime = clock.now - start
        let tags = ReaderJoin.tags(inJSON: extraction.text)
        let nodes = ExtractionTree(extraction.text).nodes

        // Back-links the extraction leaves without a name: uid links to a #cite_ref fragment with no text and no name key.
        let nameless = nodes.filter { node in
            node.uid != nil && (node.url ?? "").contains("#cite_ref") && node.text.isEmpty
                && ["aria-label", "label", "title"].allSatisfy { node.string($0).isEmpty }
        }
        let indexes = nameless.compactMap { tags[$0.uid!]?.index }
        #expect(indexes.count == nameless.count, "every back-link is a tagged candidate")
        start = clock.now
        let names = try await page.reader("offstageReader.names('wiki', indexes)", ["indexes": indexes]) as? [Any] ?? []
        let nameTime = clock.now - start
        let named = names.compactMap { $0 as? [String: Any] }
        let carets = named.filter { $0["name"] as? String == "^" && $0["css"] as? Bool == true }
        let otherNamed = named.filter { !($0["name"] as? String ?? "").isEmpty && $0["name"] as? String != "^" }
        #expect(nameless.count == 443, "back-links without an extraction name (the bake-off counted 443)")
        #expect(carets.count == 368, "back-links named with the CSS caret")
        #expect(otherNamed.isEmpty, "the other back-links' counters are not resolved, as in Playwright")
        _ = try await page.reader("offstageReader.release('wiki')")

        try recordMeasurement("wikipedia-backlinks", [
            "candidates": attributes.count, "uidNodes": nodes.filter { $0.uid != nil }.count, "taggedUIDs": tags.count,
            "namelessBacklinks": nameless.count, "caretNamed": carets.count, "otherNamed": otherNamed.count,
            "enumerateMs": enumerateTime.milliseconds, "extractionWithTagsMs": extractTime.milliseconds, "namesMs": nameTime.milliseconds,
            "refusedNavigations": page.refusedNavigations,
        ])
        #expect(ReaderPage.noWindowVisible)
    }

    /// Waits until the body text reads the same three times, 250 ms apart (20 s at most).
    private func waitForStableText(_ page: ReaderPage) async throws {
        var previous: String?
        var unchanged = 0
        for _ in 0..<80 {
            let current = try await page.reader("document.body ? document.body.innerText : ''") as? String
            unchanged = current == previous && !(current ?? "").isEmpty ? unchanged + 1 : 0
            if unchanged >= 3 { return }
            previous = current
            try await Task.sleep(for: .milliseconds(250))
        }
        Issue.record("the page text never settled")
    }

    /// Counts and timings only, into build/reader-script/ (git-ignored), for the measurement notes.
    private func recordMeasurement(_ name: String, _ values: [String: Any]) throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/reader-script", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var record = values
        record["recordedAt"] = ISO8601DateFormatter().string(from: Date())
        record["macOS"] = ProcessInfo.processInfo.operatingSystemVersionString
        let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("\(name).json"))
    }
}

private extension Duration {
    /// Milliseconds, to a tenth.
    var milliseconds: Double {
        let (seconds, attoseconds) = components
        return ((Double(seconds) * 1000 + Double(attoseconds) / 1e15) * 10).rounded() / 10
    }
}
