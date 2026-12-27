import Foundation

/// Bar items 3 to 5 (coverage, names, roles) on reachable lines, matched by element: the user's ruling of 2026-12-24
/// ("Reader bar: items 3 to 5 judged on reachable lines, matched by element", ofs-vhe.30), which amends the reader
/// decision of 2026-12-23, as amended the same day ("Reader bar: BBC's consent banner is cleared there too, and the
/// census hit test sees into shadow roots", ofs-vhe.6 and ofs-vhe.33).
///
/// - **Reachable.** A Playwright interactive line is left out of the three items when Playwright itself finds it
///   unrendered (its element's `checkVisibility({visibilityProperty: true})` is false, read in the identity pass) or
///   when it fails Playwright's own hit test in the census (item 2's: the element's own first box, scrolled into view
///   when needed, the deepest element there through open shadow roots, which must be the element or inside it across
///   shadow boundaries; `BarScripts.helpers`). Unrendered comes first: a line that is both counts once, as unrendered.
/// - **On every page.** The rule has no exception: BBC's consent banner, under which no line passed a hit test, is
///   cleared before either reader reads (its declared preparation step). Only when the census did not run on a page
///   (`--census`) are the hit tests unknown, so only unrendered lines are left out there; `hitTestApplied` is false
///   and `hitTestNote` says so. A page where no line passes the hit test then judges nothing, and nothing to judge is
///   not a pass.
/// - **Matched by element.** A reachable line's production line is the one on the same element, by the identity
///   cross-check (`BarRun.identityCheck`: marks the production side writes from Offstage's world; the element's own
///   line, a descendant's, or an ancestor's with the same role), never by name or URL. A Playwright line whose aria-ref
///   did not resolve has no element: it stays in and is uncovered.
/// - **Ratios**, as the bar's items define them: coverage = named reachable lines with a production line / named
///   reachable lines (named: Playwright's name, else its descendants' text, is not empty); names = those whose
///   production label (quoted name, else inline text) equals or contains Playwright's name, or is contained in it,
///   after whitespace collapse and case folding / named reachable lines with a production line; roles = reachable lines
///   with a production line whose role is Playwright's / reachable lines with a production line.
enum BarReachable {
    /// What the run knows about one Playwright interactive line.
    struct Line {
        let ref: String
        let role: String
        /// Playwright's name, else its descendants' inline text (`PlaywrightLine.pwName`).
        let name: String
        /// Playwright's element rendered; nil when the aria-ref did not resolve.
        let rendered: Bool?
        /// The census hit test: true passed, false failed (`hitTestWhy` says how), nil not tried (census off, or the
        /// aria-ref did not resolve there).
        let hitTest: Bool?
        let hitTestWhy: String?
        /// The production item (index into `items`) on the same element, by identity.
        let pair: Int?
    }

    struct Result {
        var hitTestApplied: Bool
        var hitTestNote: String?
        var playwrightInteractive = 0
        var leftOutUnrendered = 0
        var leftOutHitTest = 0
        /// Hit-test failures left out, by the census's reason (`no-box`, `outside-viewport`) or the element hit (`hit <tag>`).
        var leftOutHitTestBy: [String: Int] = [:]
        /// Hit-test failures not left out because the hit test was not applied on the page (none since the census's hit
        /// tests are known exactly when it is applied; kept so a row says so).
        var hitTestFailuresNotApplied = 0
        var unresolved = 0
        var reachable = 0
        var named = 0
        var namedCovered = 0
        var nameEqual = 0
        var nameContains = 0
        var pairs = 0
        var roleExact = 0
        /// Production lines paired with more than one reachable Playwright line.
        var sharedProductionLines = 0
        var roleDisagreements: [String: Int] = [:]
        /// For the private miss list: the lines left out and why, reachable named lines with no production line, and pairs
        /// whose names or roles differ (Playwright ref, production item index).
        var leftOut: [(ref: String, why: String)] = []
        var uncovered: [String] = []
        var namesDiffer: [(ref: String, item: Int)] = []
        var rolesDiffer: [(ref: String, item: Int)] = []

        var coverage: Double? { named > 0 ? Double(namedCovered) / Double(named) : nil }
        var names: Double? { namedCovered > 0 ? Double(nameEqual + nameContains) / Double(namedCovered) : nil }
        var roles: Double? { pairs > 0 ? Double(roleExact) / Double(pairs) : nil }

        /// The JSON block (`reachable` in each page's row).
        var report: [String: Any] {
            ["hitTestApplied": hitTestApplied, "hitTestNote": hitTestNote ?? NSNull(), "playwrightInteractive": playwrightInteractive,
             "leftOut": ["total": leftOutUnrendered + leftOutHitTest, "unrendered": leftOutUnrendered, "hitTestFailure": leftOutHitTest,
                         "hitTestFailureBy": leftOutHitTestBy],
             "hitTestFailuresNotApplied": hitTestFailuresNotApplied, "unresolved": unresolved, "reachable": reachable, "named": named,
             "namedCovered": namedCovered, "nameEqual": nameEqual, "nameContains": nameContains, "pairs": pairs, "roleExact": roleExact,
             "sharedProductionLines": sharedProductionLines, "roleDisagreements": roleDisagreements,
             "coverage": coverage ?? NSNull(), "names": names ?? NSNull(), "roles": roles ?? NSNull()]
        }
    }

    /// `hitTestApplied`: false only when the census did not run on the page (its lines' hit tests are then nil).
    static func judge(lines: [Line], items: [ProductionItem], hitTestApplied: Bool, hitTestNote: String? = nil) -> Result {
        var result = Result(hitTestApplied: hitTestApplied, hitTestNote: hitTestNote)
        result.playwrightInteractive = lines.count
        var pairedWith: [Int: Int] = [:]
        for line in lines {
            if line.rendered == false {
                result.leftOutUnrendered += 1
                result.leftOut.append((line.ref, "unrendered"))
                continue
            }
            if line.hitTest == false {
                if hitTestApplied {
                    result.leftOutHitTest += 1
                    let why = line.hitTestWhy ?? "covered"
                    result.leftOutHitTestBy[why, default: 0] += 1
                    result.leftOut.append((line.ref, "hit-test failure (\(why))"))
                    continue
                }
                result.hitTestFailuresNotApplied += 1
            }
            if line.rendered == nil { result.unresolved += 1 }
            result.reachable += 1
            let named = !Bar.norm(line.name).isEmpty
            if named { result.named += 1 }
            guard let index = line.pair, items.indices.contains(index) else {
                if named { result.uncovered.append(line.ref) }
                continue
            }
            let item = items[index]
            pairedWith[index, default: 0] += 1
            result.pairs += 1
            if named {
                result.namedCovered += 1
                let got = Bar.norm(item.label), want = Bar.norm(line.name)
                if !got.isEmpty && got == want { result.nameEqual += 1 }
                else if !got.isEmpty && (want.contains(got) || got.contains(want)) { result.nameContains += 1 }
                else { result.namesDiffer.append((line.ref, index)) }
            }
            if item.role == line.role { result.roleExact += 1 } else {
                result.roleDisagreements["\(line.role)->\(item.role)", default: 0] += 1
                result.rolesDiffer.append((line.ref, index))
            }
        }
        result.sharedProductionLines = pairedWith.values.filter { $0 > 1 }.count
        return result
    }
}
