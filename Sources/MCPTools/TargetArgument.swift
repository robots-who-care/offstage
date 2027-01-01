import MCP
import OffstageEngine

/// The element argument the action tools share (ofs-vhe.12; docs/architecture.md, "Targeting"): exactly one of
///
/// - `{ref}`: a ref from a snapshot read, or from a candidate list;
/// - `{role, name?, exact?}`: the snapshot's role, optionally with the element's name;
/// - `{text, exact?}`: text the element shows or contains.
///
/// `parse` turns a call's arguments into an `ElementTarget`; `schemaProperties` is the JSON Schema fragment a tool merges
/// into its own (a flat set of properties: the parser, not the schema, says which combination is wrong); `failureReply`
/// renders the engine's ambiguous and no-match errors. The click tool (ofs-vhe.18, `ClickTool`) uses them, and the fill tool
/// (ofs-vhe.19, `FillTool`) for each field.
public enum TargetArgument {
    /// The argument names the target takes, as a tool's schema lists them.
    public static let keys: Set<String> = ["ref", "role", "name", "text", "exact"]

    /// The JSON Schema properties of the target, to merge into a tool's (or a fill field's) `properties`.
    public static var schemaProperties: [String: Value] { ToolSchemas.targetProperties }

    /// The target in `arguments`, or nil when none is given and `required` is false. Throws `invalidRequest`, naming
    /// what to change, for no form or more than one, a `name` without a `role`, `exact: true` without a name or text,
    /// `name` or `exact: true` with a `ref`, a wrong type, an empty ref, name or text, or a role that is not a role token
    /// (`ElementLocator`). `exact: false` is the default, so it is the same as leaving `exact` out, wherever it is given.
    public static func parse(_ arguments: [String: Value], required: Bool = true) throws(EngineError) -> ElementTarget? {
        let values = ToolArguments(arguments)
        func present(_ key: String) -> Bool { arguments[key].map { $0 != .null } ?? false }
        let forms = ["ref", "role", "text"].filter(present)
        guard forms.count <= 1 else {
            throw .invalidRequest("give the element one way only: ref, role (with an optional name) or text, not \(forms.joined(separator: " and "))")
        }
        // false is the default: the same as no exact at all.
        let exact: Bool? = try values.bool("exact") == true ? true : nil
        guard let form = forms.first else {
            if present("name") { throw .invalidRequest("name goes with role: give role too (such as role button), or give text to match what the element shows") }
            if exact != nil { throw .invalidRequest("exact applies to a name or a text: give role with name, or text") }
            guard required else { return nil }
            throw .invalidRequest("give the element as ref (from a snapshot read), as role with an optional name, or as text")
        }
        switch form {
        case "ref":
            guard !present("name"), exact == nil else { throw .invalidRequest("a ref names one element by itself: leave out name and exact") }
            let ref = try values.string("ref") ?? ""
            guard !ElementLocator.normalized(ref).isEmpty else { throw .invalidRequest("ref must not be empty") }
            return .ref(ref)
        case "role":
            let name = try values.string("name")
            guard exact == nil || name != nil else { throw .invalidRequest("exact applies to the name: give name with role, or leave exact out") }
            let target = ElementTarget.role(try values.string("role") ?? "", name: name, exact: exact ?? false)
            try target.locator?.validate()
            return target
        default:
            guard !present("name") else { throw .invalidRequest("name goes with role, not text: give text alone, or role with name") }
            let target = ElementTarget.text(try values.string("text") ?? "", exact: exact ?? false)
            try target.locator?.validate()
            return target
        }
    }

    // MARK: Replies

    /// The reply for an action whose role or text target matched more than one element or none (`EngineError.ambiguousTarget`,
    /// `targetNotFound`); nil for any other error. Offstage's lines carry the count, the agent's own query and the refs;
    /// candidate roles and names, which come from the page, go only in the untrusted block, one line each in the snapshot's
    /// inline format with `[in view]`, `[frame=N]` and `[inside]` (the match was text or a heading inside the element).
    /// An incomplete read (`IncompleteRead`) is said in the outcome of a miss and in the details of an ambiguity.
    /// The calling tool adds the page notices.
    public static func failureReply(for error: EngineError) -> ToolReply? {
        switch error {
        case .ambiguousTarget(let ambiguity):
            let refs = ambiguity.candidates.map(\.ref).filter(isRefShaped)
            let listed = ambiguity.candidates.count
            var outcome = "\(ambiguity.total) elements match \(ambiguity.locator) in a new read of the page, so nothing was sent."
            if ambiguity.total > listed {
                outcome += " Target one by its ref (the first \(listed) are listed), or narrow the name or text."
            } else if !refs.isEmpty {
                outcome += " Target one by its ref: \(listing(refs))."
            }
            var details = ["candidates: in page order in the page block; their refs are good now, from that read; [in view] marks one in the viewport, [frame=N] one in frame N, [inside] one that contains what matched"]
            if ambiguity.total > listed {
                details.append("listed: the first \(listed) of \(ambiguity.total); read the page (snapshot) for the rest, or narrow the name or text (exact matches the whole string, case-sensitively)")
            }
            if let gap = ambiguity.incompleteRead { details.append(incompleteDetail(gap)) }
            let body = ambiguity.candidates.map(candidateLine).joined(separator: "\n")
            return ToolReply(outcome: outcome, isError: true, page: PageContent(body: body), details: details)
        case .targetNotFound(let miss):
            let outcome: String
            switch miss.reason {
            case .noMatch:
                outcome = "No element matches \(miss.locator) in a new read of the page, so nothing was sent."
            case .noRef(let matches):
                outcome = "\(matches == 1 ? "1 line matches" : "\(matches) lines match") \(miss.locator) in a new read of the page, "
                    + "but none is an element with a ref or inside one, so nothing was sent."
            }
            // A match could be in what the read left out: the outcome says so first.
            let gap = miss.incompleteRead.map { " The read was incomplete (\($0)), so what it left out could not be matched." } ?? ""
            // A hidden page that waits on rendering may add the target once it renders; the tab stayed hidden (ofs-57v.15).
            let rendering = miss.renderingWait.map { [RenderingWaitReply.line(for: $0)] } ?? []
            return ToolReply(outcome: outcome + gap, isError: true, details: [hint(for: miss.reason)] + rendering)
        default:
            return nil
        }
    }

    /// Offstage's lines for an action whose role or text target resolved (`ActionOutcome.resolvedTarget`), for the click
    /// and fill tools' details: the query and the ref it went to (only if ref-shaped), that the read was taken again in a
    /// document the page loaded during the first (ofs-5uz.4), and what the read left out when it was incomplete. The
    /// element's role and name are page text: a tool that shows them puts them in the untrusted block.
    public static func resolvedDetails(_ resolved: ResolvedTarget) -> [String] {
        let element = isRefShaped(resolved.ref) ? "ref \(resolved.ref)" : "one element"
        var details = ["target: \(resolved.locator) resolved to \(element) in a new read of the page, now the read refs resolve against"]
        if resolved.readAgainAfterNavigation { details.append(readAgainLine) }
        if let gap = resolved.incompleteRead { details.append(incompleteDetail(gap)) }
        return details
    }

    /// The details line for a target found in a second read, after the page loaded another document during the first.
    public static let readAgainLine = "retried: the page loaded another document during the read for the target, so the target was "
        + "found in a read of the new one"

    /// The details line for an incomplete read (`IncompleteRead`): nothing it left out was matched, so nothing there could
    /// be the target or make it ambiguous.
    static func incompleteDetail(_ gap: IncompleteRead) -> String { "incomplete read: \(gap); what it left out was not matched" }

    /// What to do about an ambiguous target.
    static let ambiguityHint = "Target one of the candidates by its ref, or narrow the name or text (exact matches the whole string, case-sensitively)."

    /// What to do about a target with no element to act on. The read leaves out what WebKit does not render, what a scroll
    /// box clips away entirely and frames it could not reach, so such content cannot be matched.
    static func hint(for reason: TargetNotFound.Reason) -> String {
        switch reason {
        case .noMatch:
            "Roles and names are matched as the snapshot shows them, name and text as case-insensitive substrings unless exact. "
                + "Content the read leaves out (hidden, clipped away entirely by a scroll box, or in a frame it could not reach) cannot be matched: read the page (snapshot) to see what it shows."
        case .noRef:
            "What matched is not inside any element an action can reach: read the page (snapshot) and target a nearby element by its ref."
        }
    }

    /// One candidate as the untrusted block shows it.
    static func candidateLine(_ candidate: TargetCandidate) -> String {
        "- " + elementLine(candidate)
    }

    /// An element in the snapshot's inline format, for the untrusted block only (its role and name are page text):
    /// `button "Save" [ref=212] [in view]`, with `[frame=N]` and `[inside]` when they apply. The click tool shows the element
    /// a role or text target resolved to this way.
    static func elementLine(_ candidate: TargetCandidate) -> String {
        var line = ResponseContract.singleLine(candidate.role)
        if !candidate.name.isEmpty { line += " " + SnapshotReply.quote(candidate.name) }
        var tags = ["[ref=\(ResponseContract.singleLine(candidate.ref))]"]
        if candidate.isInView { tags.append("[in view]") }
        if let frame = candidate.frame, frame > 0 { tags.append("[frame=\(frame)]") }
        if candidate.match == .inside { tags.append("[inside]") }
        return line + " " + tags.joined(separator: " ")
    }

    /// A ref as the engine makes them, safe to show outside the untrusted block: a uid (`177`, `5_1_361`) or a script ref
    /// (`s1x2.3`).
    static func isRefShaped(_ ref: String) -> Bool {
        let scalars = Array(ref.unicodeScalars)
        guard !scalars.isEmpty, scalars.count <= 64 else { return false }
        func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }
        if scalars.allSatisfy({ isDigit($0) || $0 == "_" }) {
            return isDigit(scalars[0]) && isDigit(scalars[scalars.count - 1]) && !ref.contains("__")
        }
        guard scalars[0] == "s", let dot = scalars.lastIndex(of: "."), dot > 1, dot < scalars.count - 1 else { return false }
        return scalars[1..<dot].allSatisfy { isDigit($0) || ("a"..."z").contains($0) } && scalars[(dot + 1)...].allSatisfy(isDigit)
    }

    /// `a`, `a or b`, `a, b or c`.
    private static func listing(_ items: [String]) -> String {
        guard items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " or " + (items.last ?? "")
    }
}
