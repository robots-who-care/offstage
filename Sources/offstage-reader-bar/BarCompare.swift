import Foundation

/// One production line with a ref: what the agent reads, and what the comparison matches on.
struct ProductionItem {
    /// Position among the read's refs (read order).
    let index: Int
    let ref: String
    let scriptRef: String?
    let frameKey: String?
    let isMainFrame: Bool
    let role: String
    /// The quoted name.
    let name: String
    let inline: String
    /// The reader script's own name for the element, when the merge kept the extraction's.
    let scriptName: String?
    let url: String?
    let nodeName: String
    let isOrphan: Bool
    /// The name an agent reads: the quoted name, else the inline text (the bake-off's `label`).
    var label: String { name.isEmpty ? inline : name }
    /// Every name the read has for the element, for the matching rule.
    var candidates: [String] { [name, inline, scriptName ?? ""] }
    var isInteractive: Bool { Bar.interactiveRoles.contains(role) }
}

enum Bar {
    /// Playwright's interactive roles in the synthesis (PW_INTERACTIVE) and the production renderer's set.
    static let interactiveRoles: Set<String> = [
        "link", "button", "textbox", "searchbox", "combobox", "checkbox", "radio", "switch", "tab",
        "menuitem", "menuitemcheckbox", "menuitemradio", "option", "slider", "spinbutton", "listbox",
    ]
    /// The fixture's widget roles (confirm/summarize.py, WIDGET_ROLES).
    static let widgetRoles: Set<String> = [
        "tab", "menuitem", "menuitemcheckbox", "menuitemradio", "combobox", "option", "listbox", "gridcell", "switch",
        "slider", "spinbutton", "button", "link", "checkbox", "radio", "textbox", "searchbox",
    ]
    static let coarse: [String: String] = [
        "link": "link",
        "button": "button", "menuitem": "button", "menuitemcheckbox": "button", "menuitemradio": "button", "tab": "button", "option": "button",
        "textbox": "entry", "searchbox": "entry", "combobox": "entry", "listbox": "entry", "spinbutton": "entry", "slider": "entry",
        "checkbox": "toggle", "radio": "toggle", "switch": "toggle",
    ]
    static let threshold = (coverage: 0.97, names: 0.95, roles: 0.99)

    static func norm(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased() }

    static func normURL(_ u: String?, base: URL?) -> String? {
        guard let u, !u.isEmpty, let absolute = URL(string: u, relativeTo: base)?.absoluteURL,
              let c = URLComponents(url: absolute, resolvingAgainstBaseURL: true) else { return nil }
        var host = c.host ?? ""
        if host.hasSuffix(".localhost") { host = String(host.dropLast(".localhost".count)) }
        var s = host + (c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath)
        if let q = c.percentEncodedQuery { s += "?" + q }
        if let f = c.percentEncodedFragment { s += "#" + f }
        return s
    }

    static func nameVerdict(_ got: String, _ want: String) -> String {
        let g = norm(got), w = norm(want)
        if g.isEmpty { return "none" }
        if g == w { return "equal" }
        if g.contains(w) || w.contains(g) { return "contains" }
        return "differs"
    }
}

/// Coverage and fidelity by the bake-off's matching rule (confirm/Compare.swift, native/synthesis/compare_pw_json.py),
/// with production lines as the items:
///   - a Playwright line is interactive when its role is in `Bar.interactiveRoles`; its name is the quoted name, else
///     the inline text, else its descendants' inline text; it is "named" when that is not empty;
///   - items are the production lines with a ref (a uid or a script ref). Match order: same normalized name (any of
///     the item's candidates) and same coarse class; same name, other class; for links, the same resolved URL. Each
///     item once;
///   - on a matched pair the item's label (quoted name, else inline) is compared with Playwright's name: equal after
///     whitespace collapse and case folding, or one contains the other. Roles: exact equality.
enum BarCompare {
    struct Pair { let pw: Int; let item: Int?; let how: String }

    struct Result {
        var counts: [String: Any]
        var pairs: [Pair]
        /// Playwright interactive named lines with no item, and matched pairs whose names differ.
        var unmatchedNamed: [Int]
        var namesDiffer: [(pw: Int, item: Int)]
        var rolesDiffer: [(pw: Int, item: Int)]
        var coverage: Double? { ratio("matchedNamed", "named") }
        var names: Double? {
            guard let matched = counts["matchedNamed"] as? Int, matched > 0 else { return nil }
            return Double((counts["nameEqual"] as? Int ?? 0) + (counts["nameContains"] as? Int ?? 0)) / Double(matched)
        }
        var roles: Double? { ratio("roleExact", "matched") }

        func ratio(_ a: String, _ b: String) -> Double? {
            guard let d = counts[b] as? Int, d > 0 else { return nil }
            return Double(counts[a] as? Int ?? 0) / Double(d)
        }
    }

    static func run(pw allPW: [PlaywrightLine], items: [ProductionItem], base: URL?) -> Result {
        let pw = allPW.filter(\.isInteractive)
        var byName: [String: [Int]] = [:]
        var byURL: [String: [Int]] = [:]
        for (i, item) in items.enumerated() {
            var seen = Set<String>()
            for c in item.candidates {
                let k = Bar.norm(c)
                if !k.isEmpty, seen.insert(k).inserted { byName[k, default: []].append(i) }
            }
            if let k = Bar.normURL(item.url, base: base) { byURL[k, default: []].append(i) }
        }
        var used = Set<Int>()
        func take(_ candidates: [Int], cls: String?) -> Int? {
            for i in candidates where !used.contains(i) {
                if let cls {
                    let c = Bar.coarse[items[i].role] ?? "other"
                    if c != cls && !(cls == "button" && items[i].role == "generic") { continue }
                }
                used.insert(i)
                return i
            }
            return nil
        }
        var c: [String: Int] = [:]
        var unmatchedByRole: [String: Int] = [:], roleDisagreements: [String: Int] = [:]
        var pairs: [Pair] = []
        var unmatchedNamed: [Int] = [], namesDiffer: [(Int, Int)] = [], rolesDiffer: [(Int, Int)] = []
        c["pwInteractive"] = pw.count
        for l in pw {
            let pwName = l.pwName
            let named = !Bar.norm(pwName).isEmpty
            if named { c["named", default: 0] += 1 }
            let cls = Bar.coarse[l.role] ?? "other"
            var hit: Int?
            var how = "none"
            if named {
                if let i = take(byName[Bar.norm(pwName)] ?? [], cls: cls) { hit = i; how = "nameSame" }
                else if let i = take(byName[Bar.norm(pwName)] ?? [], cls: nil) { hit = i; how = "nameOther" }
            }
            if hit == nil, l.role == "link", let k = Bar.normURL(l.url, base: base), let i = take(byURL[k] ?? [], cls: nil) { hit = i; how = "url" }
            pairs.append(Pair(pw: l.index, item: hit, how: how))
            guard let i = hit else {
                c["unmatched", default: 0] += 1
                if named { c["unmatchedNamed", default: 0] += 1; unmatchedNamed.append(l.index) }
                unmatchedByRole[l.role, default: 0] += 1
                continue
            }
            c[["nameSame": "matchedNameSameClass", "nameOther": "matchedNameOtherClass", "url": "matchedUrlOnly"][how]!, default: 0] += 1
            c["matched", default: 0] += 1
            let item = items[i]
            let xn = Bar.norm(item.label), pn = Bar.norm(pwName)
            if xn.isEmpty { c["matchedProductionUnnamed", default: 0] += 1 }
            if named {
                c["matchedNamed", default: 0] += 1
                if !xn.isEmpty && xn == pn { c["nameEqual", default: 0] += 1 }
                else if !xn.isEmpty && (pn.contains(xn) || xn.contains(pn)) { c["nameContains", default: 0] += 1 }
                else { c["nameDiffers", default: 0] += 1; namesDiffer.append((l.index, i)) }
            }
            if item.role == l.role { c["roleExact", default: 0] += 1 } else {
                roleDisagreements["\(l.role)->\(item.role)", default: 0] += 1
                rolesDiffer.append((l.index, i))
            }
        }
        let interactive = items.indices.filter { items[$0].isInteractive }
        c["productionRefLines"] = items.count
        c["productionInteractive"] = interactive.count
        c["productionInteractiveNamed"] = interactive.filter { !items[$0].label.isEmpty }.count
        c["productionOnly"] = interactive.filter { !used.contains($0) }.count
        var counts: [String: Any] = c
        for k in ["named", "matched", "matchedNamed", "unmatched", "unmatchedNamed", "nameEqual", "nameContains", "nameDiffers", "roleExact"]
        where counts[k] == nil { counts[k] = 0 }
        counts["unmatchedByRole"] = unmatchedByRole
        counts["roleDisagreements"] = roleDisagreements
        return Result(counts: counts, pairs: pairs, unmatchedNamed: unmatchedNamed, namesDiffer: namesDiffer, rolesDiffer: rolesDiffer)
    }
}
