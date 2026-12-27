import Testing
@testable import offstage_reader_bar

/// Bar items 3 to 5 on reachable lines, matched by element (`BarReachable`, the ruling of 2026-12-24 on ofs-vhe.30, with
/// its follow-ups on ofs-vhe.6 and ofs-vhe.33: no exception on any page): which Playwright lines are left out, how lines
/// pair, and the three ratios. Pure: no web view.
@Suite("Reader bar: items 3-5 on reachable lines")
struct BarReachableTests {
    static func item(_ index: Int, role: String, name: String, inline: String = "") -> ProductionItem {
        ProductionItem(index: index, ref: "\(index)", scriptRef: "s\(index)", frameKey: "f0", isMainFrame: true, role: role, name: name,
                       inline: inline, scriptName: nil, url: nil, nodeName: role == "link" ? "a" : "button", isOrphan: false)
    }

    static func line(_ ref: String, role: String = "link", name: String, rendered: Bool? = true, hitTest: Bool? = true,
                     why: String? = nil, pair: Int?) -> BarReachable.Line {
        BarReachable.Line(ref: ref, role: role, name: name, rendered: rendered, hitTest: hitTest, hitTestWhy: why, pair: pair)
    }

    @Test("GitHub's shape: lines clipped or visually hidden fail Playwright's hit test and are left out; the rest pair by element")
    func hitTestFailuresLeftOut() {
        let items = [Self.item(0, role: "link", name: "Code"), Self.item(1, role: "link", name: "Issues 12"), Self.item(2, role: "button", name: "Star")]
        let lines = [
            Self.line("e1", name: "Code", pair: 0),
            Self.line("e2", name: "Issues", pair: 1),  // contained in the production name
            Self.line("e3", role: "button", name: "Star", pair: 2),
            Self.line("e4", name: "Skip to content", hitTest: false, why: "hit span", pair: nil),
            Self.line("e5", name: "#44792", hitTest: false, why: "hit div", pair: nil),
            // A line whose production line fails the hit test too is still left out: the rule is Playwright's hit test.
            Self.line("e6", name: "Code", hitTest: false, why: "hit div", pair: 0),
        ]
        let result = BarReachable.judge(lines: lines, items: items, hitTestApplied: true)
        #expect(result.playwrightInteractive == 6 && result.reachable == 3 && result.leftOutHitTest == 3 && result.leftOutUnrendered == 0)
        #expect(result.leftOutHitTestBy == ["hit span": 1, "hit div": 2])
        #expect(result.named == 3 && result.namedCovered == 3 && result.coverage == 1)
        #expect(result.nameEqual == 2 && result.nameContains == 1 && result.names == 1)
        #expect(result.pairs == 3 && result.roleExact == 3 && result.roles == 1 && result.sharedProductionLines == 0)
        #expect(result.leftOut.map(\.ref) == ["e4", "e5", "e6"] && result.leftOut.first?.why == "hit-test failure (hit span)")
    }

    @Test("BBC's shape, banner cleared: unrendered links are left out before anything pairs, and hit-test failures leave like on every page")
    func unrenderedFirstThenHitTestFailures() {
        let items = [Self.item(0, role: "link", name: "Story one"), Self.item(1, role: "img", name: "Story one picture"),
                     Self.item(2, role: "link", name: "Story two"), Self.item(3, role: "link", name: "Story three")]
        let lines = [
            // Unrendered (checkVisibility false) and failing the hit test: counted once, as unrendered. By identity its
            // production line is the img inside it, which would have disagreed on the role.
            Self.line("e1", name: "Story one picture", rendered: false, hitTest: false, why: "no-box", pair: 1),
            Self.line("e2", name: "Story one", pair: 0),
            Self.line("e3", name: "Story two", pair: 2),
            // Covered even with the banner gone: left out, whatever its production line.
            Self.line("e4", name: "Story three", hitTest: false, why: "hit div", pair: 3),
        ]
        let result = BarReachable.judge(lines: lines, items: items, hitTestApplied: true)
        #expect(result.leftOutUnrendered == 1 && result.leftOutHitTest == 1 && result.hitTestFailuresNotApplied == 0)
        #expect(result.leftOut.map(\.ref) == ["e1", "e4"] && result.leftOut.first?.why == "unrendered" && result.leftOutHitTestBy == ["hit div": 1])
        #expect(result.reachable == 2 && result.coverage == 1 && result.names == 1 && result.roles == 1, "\(result.report)")
        #expect(result.roleDisagreements.isEmpty && result.hitTestNote == nil && result.hitTestApplied)
        #expect((result.report["leftOut"] as? [String: Any])?["total"] as? Int == 2)

        // Under the banner no line passed the hit test: the rule leaves everything out and judges nothing, which is not a
        // pass (the old exception kept those failures; it is gone).
        let covered = lines.map { Self.line($0.ref, role: $0.role, name: $0.name, rendered: $0.rendered, hitTest: false, why: "hit iframe", pair: $0.pair) }
        let underBanner = BarReachable.judge(lines: covered, items: items, hitTestApplied: true)
        #expect(underBanner.leftOutUnrendered == 1 && underBanner.leftOutHitTest == 3 && underBanner.reachable == 0)
        #expect(underBanner.coverage == nil && underBanner.names == nil && underBanner.roles == nil, "nothing to judge is not a pass")
    }

    @Test("misses on reachable lines count: no production line, another name, another role; unresolved lines stay in")
    func missesCount() {
        let items = [Self.item(0, role: "button", name: "Menu"), Self.item(1, role: "link", name: "Something else"),
                     Self.item(2, role: "button", name: "", inline: "")]
        let lines = [
            Self.line("e1", role: "button", name: "Menu", pair: 0),
            Self.line("e2", name: "Docs", pair: 1),              // names differ
            Self.line("e3", role: "link", name: "Menu", pair: 0), // the same production line again, and roles differ
            Self.line("e4", name: "Orphan", pair: nil),          // reachable, no production line
            Self.line("e5", name: "Ghost", rendered: nil, hitTest: nil, pair: nil), // aria-ref did not resolve: stays, uncovered
            Self.line("e6", role: "button", name: "", pair: 2),  // unnamed: roles only
        ]
        let result = BarReachable.judge(lines: lines, items: items, hitTestApplied: true)
        #expect(result.reachable == 6 && result.unresolved == 1 && result.named == 5 && result.namedCovered == 3)
        #expect(result.coverage == 3.0 / 5.0 && result.uncovered == ["e4", "e5"])
        #expect(result.nameEqual == 2 && result.nameContains == 0 && result.namesDiffer.map(\.ref) == ["e2"])
        #expect(result.pairs == 4 && result.roleExact == 3 && result.roleDisagreements == ["link->button": 1])
        #expect(result.sharedProductionLines == 1)
        #expect((result.report["leftOut"] as? [String: Any])?["total"] as? Int == 0)
    }

    @Test("census not run: hit tests unknown, nothing left out for them")
    func censusOff() {
        let items = [Self.item(0, role: "link", name: "A")]
        let lines = [Self.line("e1", name: "A", hitTest: nil, pair: 0), Self.line("e2", name: "B", rendered: false, hitTest: nil, pair: nil)]
        let result = BarReachable.judge(lines: lines, items: items, hitTestApplied: false, hitTestNote: "census not run")
        #expect(result.reachable == 1 && result.leftOutUnrendered == 1 && result.hitTestFailuresNotApplied == 0 && result.coverage == 1)
    }
}
