import Foundation

/// A role or text target as the agent gave it (ofs-vhe.12; docs/architecture.md, "Targeting"): `ElementTarget.role` and
/// `ElementTarget.text` carry one. The engine resolves it to one ref against a new read of the page, taken for the action,
/// then acts on that ref exactly as on a ref the agent gave.
///
/// **Matching**, against the lines and names the agent sees in read snapshot mode (`PageSnapshot`), after Playwright's
/// `getByRole` and `getByText`:
/// - **Role** is the snapshot line's role, compared exactly. It must be lowercase ASCII letters and hyphens, starting with a
///   letter (every ARIA role is); anything else is `invalidRequest`. The snapshot's role words are the ARIA role names, so
///   none needs mapping; the one synonym is ARIA 1.3's `image`, which matches `img` lines (and `img` matches a page's
///   own `role="image"`). Text lines have no role (`text` is refused: use a text target).
/// - **Name** (with a role) is matched against the line's shown name, the one the snapshot prints.
/// - **Text** is matched against every line's shown name and its inline text (a text line's text, or the own text of a
///   generic clickable).
/// - **Innermost text match.** A line that matches a text target only counts when no line below it in the same frame
///   matches too, as Playwright's `getByText` skips an element whose child also matches: a card whose name repeats the
///   text of a button inside it (an author's `aria-label` often does) would otherwise match `text "Save"` twice, card and
///   button. When what matched below has no ref of its own (a link's own text line), it stands for the element, which is
///   then its own match. Role targets keep every line whose role and name match.
/// - **Name and text rules.** Both sides drop zero-width spaces, collapse runs of whitespace to one space and are trimmed.
///   By default a match is a case-insensitive substring; `exact` makes it the whole string, case-sensitively. A name or
///   text must not be empty (leave the name out to match every element with the role). No regular expressions in v1.
/// - **Lines without a ref.** A matched line with no ref (a text line, a heading, other structure) stands for its nearest
///   ancestor line with a ref in the same frame: the element the text is inside. A widget role that should have had a ref
///   and has none (an uid-less widget the reader could not reach) never maps upwards: clicking its container could reach
///   another widget. Such matches, and matches with no ancestor that has a ref, are counted but cannot be acted on.
/// - **One element per ref.** Candidates are deduplicated by ref, in read order.
/// - **Only what the read holds.** A frame the read could not reach, and what a missing engine feature took out of it
///   (`PageSnapshot.omittedFrames`, `degraded`), cannot be matched: nothing there can resolve a target or make it
///   ambiguous. Every answer then says so (`IncompleteRead`, on the resolved target and on both errors), as the snapshot
///   the agent reads does.
public enum ElementLocator: Sendable, Equatable, CustomStringConvertible {
    /// Elements whose snapshot role is `role` and, when `name` is given, whose shown name matches it.
    case role(String, name: String?, exact: Bool)
    /// Lines whose shown name or text matches `text`; a line without a ref stands for the element it is inside.
    case text(String, exact: Bool)

    /// How many candidates an ambiguous answer carries at most (`AmbiguousTarget.candidates`).
    public static let candidateLimit = 10

    /// ARIA role names the snapshot spells another way, to the snapshot's word. Both sides of a role comparison go through
    /// it, so a page's own `role="image"` and the renderer's `img` meet.
    public static let roleSynonyms: [String: String] = ["image": "img"]

    /// Widget roles: a line with one of these roles and no ref is an element the reader could not reach, never text
    /// inside another element, so it does not stand for its ancestor. The reader's interactive and actionable roles
    /// (`ReaderRenderer.interactiveRoles` and `actionableRoles`; a WebKitEngine test checks they agree).
    public static let widgetRoles: Set<String> = [
        "button", "link", "checkbox", "radio", "switch", "tab", "menuitem", "menuitemcheckbox", "menuitemradio", "option",
        "slider", "spinbutton", "textbox", "searchbox", "combobox", "listbox", "gridcell", "treeitem",
    ]

    /// The locator in the agent's words, for messages: `role button named "Save"`, `text exactly "Sign in"`. It quotes only
    /// what the agent sent (escaped, cut to 120 characters), never page text.
    public var description: String {
        switch self {
        case .role(let role, let name, let exact):
            let shown = Self.isRoleToken(role) ? role : Self.quoted(role)
            guard let name else { return "role \(shown)" }
            return "role \(shown) named \(exact ? "exactly " : "")\(Self.quoted(name))"
        case .text(let text, let exact):
            return "text \(exact ? "exactly " : "")\(Self.quoted(text))"
        }
    }

    /// Checks the locator before anything is read: a role must be a role token (and not `text`); a name, when given, and a
    /// text must not be empty once whitespace and zero-width spaces are dropped.
    public func validate() throws(EngineError) {
        switch self {
        case .role(let role, let name, _):
            if role == "text" {
                throw .invalidRequest("text lines have no role to target: give text instead of role to match the text a page shows")
            }
            guard Self.isRoleToken(role) else {
                throw .invalidRequest("role must be a role as the snapshot shows it, in lowercase letters and hyphens (button, link, textbox, checkbox, ...), not \(Self.quoted(role))")
            }
            if let name, Self.normalized(name).isEmpty {
                throw .invalidRequest("name must not be empty: leave name out to match every element with that role")
            }
        case .text(let text, _):
            guard !Self.normalized(text).isEmpty else { throw .invalidRequest("text must not be empty") }
        }
    }

    // MARK: Matching rules

    /// A role token: ASCII lowercase letters and hyphens, starting with a letter, at most 64 characters.
    public static func isRoleToken(_ role: String) -> Bool {
        let scalars = role.unicodeScalars
        guard let first = scalars.first, ("a"..."z").contains(first), scalars.count <= 64 else { return false }
        return scalars.allSatisfy { ("a"..."z").contains($0) || $0 == "-" }
    }

    /// The role with ARIA synonyms mapped to the snapshot's word.
    static func canonicalRole(_ role: String) -> String { roleSynonyms[role] ?? role }

    /// Zero-width spaces dropped, runs of whitespace collapsed to one space, trimmed (Playwright's normalization).
    public static func normalized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where scalar != "\u{200B}" { scalars.append(scalar) }
        return String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The agent's text as one quoted, escaped line of at most 120 characters.
    static func quoted(_ text: String) -> String {
        let cut = text.count > 120 ? String(text.prefix(119)) + "…" : text
        var out = "\""
        for scalar in cut.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                switch scalar.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator, .format: out += String(format: "\\u%04x", scalar.value)
                default: out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

/// A name or text query, normalized once.
struct TextQuery {
    let exact: Bool
    let wanted: String

    init(_ text: String, exact: Bool) {
        self.exact = exact
        let normalized = ElementLocator.normalized(text)
        wanted = exact ? normalized : normalized.lowercased()
    }

    func matches(_ text: String) -> Bool {
        let normalized = ElementLocator.normalized(text)
        if exact { return normalized == wanted }
        if wanted.isEmpty { return true }
        return normalized.lowercased().contains(wanted)
    }
}

/// One element a role or text target matched: what an action would act on.
public struct TargetCandidate: Sendable, Equatable {
    /// How the locator met the element.
    public enum Match: Sendable, Equatable {
        /// Its own line matched (role and name, or its name or inline text).
        case element
        /// A line inside it with no ref of its own matched, and its own line did not: text, a heading, other structure.
        case inside
    }

    /// The element's ref in the read the target was resolved against.
    public let ref: String
    /// The element's role as the snapshot shows it (a role token).
    public let role: String
    /// Its shown name: page text. Tools put it only in the untrusted block.
    public let name: String
    /// Index into the read's `PageSnapshot.frames`; nil when the read could not tell.
    public let frame: Int?
    /// Whether its box intersected the viewport at read time (`PageSnapshot.isInView`).
    public let isInView: Bool
    public let match: Match

    public init(ref: String, role: String, name: String, frame: Int?, isInView: Bool, match: Match = .element) {
        self.ref = ref
        self.role = role
        self.name = name
        self.frame = frame
        self.isInView = isInView
        self.match = match
    }
}

/// Everything a locator matched in one snapshot.
public struct LocatorMatches: Sendable, Equatable {
    /// The elements to act on, one per ref, in read order.
    public let candidates: [TargetCandidate]
    /// Matched lines that cannot be acted on: no ref and no ancestor with one in their frame, or a widget with no ref.
    public let withoutRef: Int
}

/// What the read a role or text target was matched against left out (ofs-vhe.12): frames it could not reach and what
/// missing engine features took away (`PageSnapshot.omittedFrames`, `degraded`). Nothing there could be matched, so it
/// could neither be the target nor make the target ambiguous. Offstage's words only, no page text.
///
/// It does not stop an action. Frames past the reader's bounds (16 subframes, 3 levels down) or that do not answer are
/// common on pages full of ads, and refusing there would make role and text targets useless exactly where a page has
/// many frames; the agent's own snapshot leaves out the same frames, and Playwright's page locators never look inside
/// frames at all. The tools say it instead, on success and failure alike.
public struct IncompleteRead: Sendable, Equatable, CustomStringConvertible {
    /// Frames the read could not reach.
    public let omittedFrames: Int
    /// `PageSnapshot.degraded`: one sentence per missing engine feature, in Offstage's words.
    public let degraded: [String]

    public init(omittedFrames: Int, degraded: [String] = []) {
        self.omittedFrames = omittedFrames
        self.degraded = degraded
    }

    /// `it could not reach 2 frames; no uid join: read.client-attributes is unavailable`.
    public var description: String {
        var parts: [String] = []
        if omittedFrames > 0 { parts.append("it could not reach \(omittedFrames == 1 ? "1 frame" : "\(omittedFrames) frames")") }
        parts += degraded
        return parts.joined(separator: "; ")
    }

    /// `the read was incomplete (it could not reach 1 frame), so what it left out could not be matched`.
    public var clause: String { "the read was incomplete (\(description)), so what it left out could not be matched" }
}

extension PageSnapshot {
    /// What this read left out, for a target matched against it; nil when it reached every frame with every feature.
    public var incompleteRead: IncompleteRead? {
        omittedFrames == 0 && degraded.isEmpty ? nil : IncompleteRead(omittedFrames: omittedFrames, degraded: degraded)
    }
}

/// More than one element matched a role or text target (`EngineError.ambiguousTarget`): nothing was sent.
public struct AmbiguousTarget: Sendable, Equatable {
    public let locator: ElementLocator
    /// The first `ElementLocator.candidateLimit` candidates, in read order.
    public let candidates: [TargetCandidate]
    /// How many elements matched.
    public let total: Int
    /// What the read left out; nil when it was complete.
    public let incompleteRead: IncompleteRead?

    public init(locator: ElementLocator, candidates: [TargetCandidate], total: Int, incompleteRead: IncompleteRead? = nil) {
        self.locator = locator
        self.candidates = candidates
        self.total = total
        self.incompleteRead = incompleteRead
    }
}

/// No element a role or text target could act on (`EngineError.targetNotFound`): nothing was sent.
public struct TargetNotFound: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// No line matched.
        case noMatch
        /// `matches` lines matched, but none is an element with a ref or inside one (in its frame).
        case noRef(matches: Int)
    }

    public let locator: ElementLocator
    public let reason: Reason
    /// What the read left out (nothing there could match); nil when it was complete.
    public let incompleteRead: IncompleteRead?
    /// The rendering a hidden page waits on, so the target may come once it renders, when the engine could not make the
    /// tab live for it (`RenderingWait.stayedHiddenBecause`, ofs-57v.15); nil otherwise.
    public var renderingWait: RenderingWait?

    public init(locator: ElementLocator, reason: Reason, incompleteRead: IncompleteRead? = nil, renderingWait: RenderingWait? = nil) {
        self.locator = locator
        self.reason = reason
        self.incompleteRead = incompleteRead
        self.renderingWait = renderingWait
    }
}

/// What a role or text target resolved to (`ActionOutcome.resolvedTarget`): the element the action went to, by ref.
public struct ResolvedTarget: Sendable, Equatable {
    public let locator: ElementLocator
    public let element: TargetCandidate
    /// What the read left out: a match there could not count, so the action went ahead on the one match the read held.
    /// Nil when the read was complete. The tools say it (`TargetArgument.resolvedDetails`).
    public let incompleteRead: IncompleteRead?
    /// The page loaded another document during the read taken for the target, so the engine read it again, once, and the
    /// target was found in the document that replaced it (ofs-5uz.4). The tools say it (`TargetArgument.resolvedDetails`).
    public var readAgainAfterNavigation: Bool
    /// The ref the target resolved to: good for the next action, while its element stays in the page.
    public var ref: String { element.ref }

    public init(locator: ElementLocator, element: TargetCandidate, incompleteRead: IncompleteRead? = nil,
                readAgainAfterNavigation: Bool = false) {
        self.locator = locator
        self.element = element
        self.incompleteRead = incompleteRead
        self.readAgainAfterNavigation = readAgainAfterNavigation
    }
}

extension PageSnapshot {
    /// Every element `locator` matches here, by the rules in `ElementLocator`'s notes. Throws `invalidRequest` for a
    /// locator that fails `validate()`.
    public func matches(for locator: ElementLocator) throws(EngineError) -> LocatorMatches {
        try locator.validate()
        let lineMatches: (Line) -> Bool
        switch locator {
        case .role(let role, let name, let exact):
            let wanted = ElementLocator.canonicalRole(role)
            let query = name.map { TextQuery($0, exact: exact) }
            lineMatches = { line in
                !line.isText && ElementLocator.canonicalRole(line.role) == wanted && (query?.matches(line.name) ?? true)
            }
        case .text(let text, let exact):
            let query = TextQuery(text, exact: exact)
            lineMatches = { line in
                if line.isText { return query.matches(line.inline) }
                return query.matches(line.name) || (!line.inline.isEmpty && query.matches(line.inline))
            }
        }
        // `direct`: the line itself matches. `matched`: it counts (for text, only the innermost of nested matches).
        let direct = lines.map(lineMatches)
        var matched = direct
        var parents: [Int?]?
        if case .text = locator, matched.contains(true) {
            // Innermost only: a line counts when no line below it in its frame matches too. Its element is still the
            // candidate when what matched below has no ref of its own (a link and its own text line).
            let tree = parentIndices()
            parents = tree
            var below = [Bool](repeating: false, count: lines.count)
            for index in lines.indices.reversed() where matched[index] || below[index] {
                guard let parent = tree[index], lines[parent].frame == lines[index].frame else { continue }
                below[parent] = true
            }
            for index in lines.indices where below[index] { matched[index] = false }
        }
        var candidates: [TargetCandidate] = []
        var positions: [String: Int] = [:]
        var withoutRef = 0
        func add(_ index: Int, _ match: TargetCandidate.Match) {
            let line = lines[index]
            guard let ref = line.ref else { return }
            if let position = positions[ref] {
                if match == .element, candidates[position].match == .inside {
                    let found = candidates[position]
                    candidates[position] = TargetCandidate(ref: ref, role: found.role, name: found.name, frame: found.frame,
                                                           isInView: found.isInView, match: .element)
                }
                return
            }
            positions[ref] = candidates.count
            candidates.append(TargetCandidate(ref: ref, role: line.role, name: line.name, frame: line.frame,
                                              isInView: isInView(line), match: match))
        }
        for (index, line) in lines.enumerated() where matched[index] {
            if line.ref != nil {
                add(index, .element)
                continue
            }
            guard line.isText || !ElementLocator.widgetRoles.contains(line.role) else {
                withoutRef += 1
                continue
            }
            if parents == nil { parents = parentIndices() }
            if let ancestor = refAncestor(of: index, parents: parents ?? []) {
                add(ancestor, direct[ancestor] ? .element : .inside)
            } else {
                withoutRef += 1
            }
        }
        return LocatorMatches(candidates: candidates, withoutRef: withoutRef)
    }

    /// The one element `locator` matches here. Throws `ambiguousTarget` for more than one (with the first
    /// `ElementLocator.candidateLimit`), `targetNotFound` for none, `invalidRequest` for a locator that fails `validate()`.
    /// Matches that cannot be acted on (`LocatorMatches.withoutRef`) neither resolve a target nor make it ambiguous; with
    /// no candidate they make the miss `noRef`. The answer, either way, carries what the read left out (`incompleteRead`).
    public func resolve(_ locator: ElementLocator) throws(EngineError) -> ResolvedTarget {
        let found = try matches(for: locator)
        switch found.candidates.count {
        case 1:
            return ResolvedTarget(locator: locator, element: found.candidates[0], incompleteRead: incompleteRead)
        case 0:
            throw .targetNotFound(TargetNotFound(locator: locator, reason: found.withoutRef > 0 ? .noRef(matches: found.withoutRef) : .noMatch,
                                                 incompleteRead: incompleteRead))
        default:
            throw .ambiguousTarget(AmbiguousTarget(locator: locator, candidates: Array(found.candidates.prefix(ElementLocator.candidateLimit)),
                                                   total: found.candidates.count, incompleteRead: incompleteRead))
        }
    }

    /// For each line, the nearest earlier line with a smaller depth: its parent in the read's tree (lines are in depth-first
    /// order, and a text line sits one level below the line it is in).
    func parentIndices() -> [Int?] {
        var parents = [Int?](repeating: nil, count: lines.count)
        var stack: [(depth: Int, index: Int)] = []
        for (index, line) in lines.enumerated() {
            while let top = stack.last, top.depth >= line.depth { stack.removeLast() }
            parents[index] = stack.last?.index
            stack.append((line.depth, index))
        }
        return parents
    }

    /// The nearest ancestor of line `index` with a ref, in the same frame; nil when there is none before the frame's edge.
    func refAncestor(of index: Int, parents: [Int?]) -> Int? {
        let frame = lines[index].frame
        var next = parents[index]
        while let ancestor = next {
            guard lines[ancestor].frame == frame else { return nil }
            if lines[ancestor].ref != nil { return ancestor }
            next = parents[ancestor]
        }
        return nil
    }
}
