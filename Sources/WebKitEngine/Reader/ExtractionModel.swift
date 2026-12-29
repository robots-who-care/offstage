import CoreGraphics
import Foundation
import SPIGuard

/// One node of WebKit's text extraction JSON (`ExtractionRequest.Format.json`, version 2 on macOS 27.3), typed
/// (ofs-vhe.3). Parsed defensively: a key of the wrong type is ignored, an unknown key is kept as a string field, and a
/// node that is not an object is skipped, so a WebKit change blanks a field rather than failing the read. The
/// canary page and `ExtractionDocument.shapeProblems` catch such changes.
///
/// What the JSON carries (measured on 27.3, spikes/06-reader/NATIVE.md "Evidence, A", and this task's exploration):
/// - `type`: root, text, container, button, link, input, textarea, select, contentEditable, image, iframe, section,
///   navigation, list, list-item, form, superscript and others;
/// - `nodeName` (with the tag-name switch), `uid` (interactive nodes; `<frame>_<process>_<n>` in subframes),
///   `rect` (viewport coordinates of the main frame, subframe nodes included), `content` (text nodes), `url` (links,
///   with the URL switch), `role` (only an author's role), `events` (listener kinds), `options` (selects);
/// - string keys: `aria-*`, `label`, `alt`, `title`, `placeholder`, `controlType`, `value`, `origin`, `src`, ...;
/// - client attributes the reader asked for (`ofsj`, `ReaderJoin.attributeName`), on uid nodes and on tagged
///   candidates without a uid alike.
///
/// Subframe content, cross-origin frames read through `additionalFrames` included, nests under its iframe node.
struct ExtractionNode {
    /// The `type` key; "" when missing.
    let type: String
    /// The `nodeName` key, lowercased; "" when missing (the tag-name switch is off or gone).
    let nodeName: String
    /// WebKit's node id, when the node has one.
    let uid: String?
    /// The node's box in the main frame's viewport (CSS pixels), when the JSON gives one.
    let rect: CGRect?
    /// A text node's text, as WebKit gives it.
    let content: String
    /// A link's target.
    let url: String?
    /// The author's role: the first token of the `role` key, lowercased; nil when absent, empty, or not made of
    /// ASCII letters and hyphens only (every ARIA role is). The role is printed bare before the name and the
    /// bracket tags, so a page must not be able to put quotes, brackets or `[ref=...]` there (ofs-vhe.6).
    let role: String?
    /// Every other scalar key, as a string (booleans as "true"/"false", numbers in their shortest form).
    let fields: [String: String]
    /// The `events` key: listener kinds such as `click` or `keyboard`.
    let events: [String]
    /// A select's options.
    let options: [Option]
    let children: [ExtractionNode]

    struct Option: Equatable {
        let value: String
        let label: String
        let isSelected: Bool
    }

    /// The field, with whitespace collapsed; "" when absent.
    func string(_ key: String) -> String { fields[key].map(ExtractionText.collapse) ?? "" }

    /// Whether the field is present at all.
    func has(_ key: String) -> Bool { fields[key] != nil }

    var hasEvents: Bool { !events.isEmpty }

    /// True when the rect has no area (or there is no rect): the empty-rect filter for a WebKit without the
    /// clipped-content switch drops such nodes.
    var isRectEmpty: Bool {
        guard let rect else { return false }
        return rect.width <= 0 || rect.height <= 0
    }

    /// The reader's join tag (`ofsj = "<frame key>|<index>"`), when the node carries one.
    var joinTag: ReaderJoin.Tag? { fields[ReaderJoin.attributeName].flatMap(ReaderJoin.tag(from:)) }

    /// True for a role token Offstage prints: ASCII lowercase letters and hyphens, starting with a letter.
    static func isRoleToken(_ token: String) -> Bool {
        guard let first = token.unicodeScalars.first, ("a"..."z").contains(first) else { return false }
        return token.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || $0 == "-" }
    }

    /// Keys this model reads itself; the rest go to `fields`.
    static let structuralKeys: Set<String> = ["type", "nodeName", "uid", "rect", "children", "content", "url", "role",
                                              "events", "options", "version"]

    /// Builds a node from a JSON object. Returns nil for a value that is not an object. `depth` bounds recursion.
    init?(json value: Any, depth: Int = 0) {
        guard let object = value as? [String: Any] else { return nil }
        type = object["type"] as? String ?? ""
        nodeName = (object["nodeName"] as? String ?? "").lowercased()
        uid = (object["uid"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (object["uid"] as? NSNumber)?.stringValue
        rect = Self.rect(object["rect"])
        content = object["content"] as? String ?? ""
        url = (object["url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        role = (object["role"] as? String).flatMap { raw in
            raw.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }.flatMap { Self.isRoleToken($0) ? $0 : nil }
        }
        events = (object["events"] as? [Any] ?? []).compactMap { $0 as? String }
        options = (object["options"] as? [Any] ?? []).compactMap { entry in
            guard let option = entry as? [String: Any] else { return nil }
            return Option(value: Self.scalar(option["value"]) ?? "", label: Self.scalar(option["label"]) ?? "",
                          isSelected: (option["selected"] as? NSNumber)?.boolValue ?? false)
        }
        var fields: [String: String] = [:]
        for (key, entry) in object where !Self.structuralKeys.contains(key) {
            if let text = Self.scalar(entry) { fields[key] = text }
        }
        self.fields = fields
        if depth < Self.maximumDepth, let list = object["children"] as? [Any] {
            children = list.compactMap { ExtractionNode(json: $0, depth: depth + 1) }
        } else {
            children = []
        }
    }

    /// Deeper nodes are dropped (a pathological page); real pages measured stay far below.
    static let maximumDepth = 400

    private static func rect(_ value: Any?) -> CGRect? {
        guard let box = value as? [String: Any] else { return nil }
        func number(_ key: String) -> Double? { (box[key] as? NSNumber)?.doubleValue }
        guard let x = number("x"), let y = number("y") else { return nil }
        return CGRect(x: x, y: y, width: number("width") ?? 0, height: number("height") ?? 0)
    }

    private static func scalar(_ value: Any?) -> String? {
        switch value {
        case let text as String: return text
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): return number.boolValue ? "true" : "false"
        case let number as NSNumber: return number.stringValue
        default: return nil
        }
    }
}

/// A WebKit node id split into its frame prefix and its local part: `177` (main frame) or `5_1_361` (a subframe;
/// prefix `5_1`). The prefix names the frame within one extraction only.
struct ExtractionUID: Equatable {
    let prefix: String?
    let local: String

    init?(_ text: String) {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "_") }),
              !text.hasPrefix("_"), !text.hasSuffix("_"), !text.contains("__") else { return nil }
        if let bar = text.lastIndex(of: "_") {
            prefix = String(text[..<bar])
            local = String(text[text.index(after: bar)...])
        } else {
            prefix = nil
            local = text
        }
    }
}

/// One whole extraction: the root node and what the reader checks on every read.
struct ExtractionDocument {
    let root: ExtractionNode
    /// The root's `version` key (2 on macOS 27.3).
    let version: Int?
    let nodeCount: Int
    let uidCount: Int
    /// The JSON's size in Unicode scalars, for the measurement notes.
    let scalarCount: Int

    /// Whether the root object carries a `children` list (an empty page's is empty, not missing).
    var hasChildrenList = true

    /// The JSON version this reader was written against.
    static let expectedVersion = 2

    /// Parses the extraction text. Returns nil when it is not a JSON object. A lone surrogate in page text, which WebKit
    /// writes as an escape Foundation's parser rejects, is repaired to U+FFFD first (`LoneSurrogates`, ofs-285.17).
    static func parse(_ text: String) -> ExtractionDocument? {
        guard let data = LoneSurrogates.repairedJSON(text).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let root = ExtractionNode(json: object) else { return nil }
        var nodes = 0
        var uids = 0
        var stack = [root]
        while let node = stack.popLast() {
            nodes += 1
            if node.uid != nil { uids += 1 }
            stack.append(contentsOf: node.children)
        }
        return ExtractionDocument(root: root, version: (object["version"] as? NSNumber)?.intValue, nodeCount: nodes,
                                  uidCount: uids, scalarCount: text.unicodeScalars.count, hasChildrenList: object["children"] is [Any])
    }

    /// Why the model cannot read this JSON, so the read goes to the DOM reader instead (ofs-xqd.23): the keys the renderer
    /// and the join stand on are missing or changed. Empty when the JSON can be read. A version other than
    /// `expectedVersion` alone is not here: the keys may be the same, and `shapeProblems` still records it.
    ///
    /// - the root's `type` is not `root`, or it has no `children` list;
    /// - no element node has a `type`;
    /// - more than half of the uid nodes have no rect, or more than half of the uids are not digits and underscores (a
    ///   renamed `rect`, a changed uid form);
    /// - a switch that applied left its key on no node (`nodeName`, a link's `url`);
    /// - links, buttons or form controls the reader script tagged carry no uid at all, so the read would hand out no
    ///   WebKit ref for any of them (a renamed `uid`).
    ///
    /// Odd nodes up to half of the uid nodes are not a changed format: a uid node with no rect, or a bad uid, then stays a
    /// recorded `shapeProblems` line on the extraction's read, so one strange node never costs the page WebKit's refs and
    /// names.
    /// Messages carry key names and counts, never page text.
    func unreadableProblems(appliedSwitches: [ExtractionSwitch: Bool]) -> [String] {
        var problems: [String] = []
        if root.type != "root" { problems.append("the root's type is '\(root.type)', not 'root'") }
        if !hasChildrenList { problems.append("the root has no children list") }
        var elements = 0, typed = 0, taggedControls = 0, taggedControlsWithUID = 0
        var stack = root.children
        while let node = stack.popLast() {
            stack.append(contentsOf: node.children)
            guard node.type != "text" else { continue }
            elements += 1
            if !node.type.isEmpty { typed += 1 }
            if node.joinTag != nil, Self.controlTypes.contains(node.type) {
                taggedControls += 1
                if node.uid != nil { taggedControlsWithUID += 1 }
            }
        }
        if elements > 0, typed == 0 { problems.append("none of \(elements) nodes has a type") }
        if taggedControls > 0, taggedControlsWithUID == 0 { problems.append("none of \(taggedControls) tagged links, buttons and form controls has a uid") }
        let counts = shapeCounts()
        if counts.uidWithoutRect * 2 > counts.uidNodes { problems.append(counts.uidWithoutRectProblem) }
        if counts.badUID * 2 > counts.uidNodes { problems.append(counts.badUIDProblem) }
        problems += counts.switchProblems(appliedSwitches: appliedSwitches)
        return problems
    }

    /// Node types WebKit always numbers among the interactive nodes.
    static let controlTypes: Set<String> = ["link", "button", "input", "textarea", "select"]

    /// How `shapeProblems` starts its version line.
    static let versionProblemPrefix = "JSON version"

    /// Cheap checks every read runs, so a silent WebKit change shows up in the read itself, not only on the canary
    /// page: the root's type and version, rects on uid nodes, and the keys the applied switches promise. Empty when
    /// all hold. Messages carry key names and counts, never page text.
    func shapeProblems(appliedSwitches: [ExtractionSwitch: Bool]) -> [String] {
        var problems: [String] = []
        if root.type != "root" { problems.append("the root's type is '\(root.type)', not 'root'") }
        if version != Self.expectedVersion {
            problems.append("\(Self.versionProblemPrefix) \(version.map(String.init) ?? "missing"), expected \(Self.expectedVersion)")
        }
        let counts = shapeCounts()
        if counts.uidWithoutRect > 0 { problems.append(counts.uidWithoutRectProblem) }
        if counts.badUID > 0 { problems.append(counts.badUIDProblem) }
        problems += counts.switchProblems(appliedSwitches: appliedSwitches)
        return problems
    }

    /// The counts `shapeProblems` and `unreadableProblems` judge: element nodes below the root and the uid nodes among them.
    private struct ShapeCounts {
        var uidNodes = 0, uidWithoutRect = 0, withNodeName = 0, elements = 0, links = 0, linksWithURL = 0, badUID = 0

        var uidWithoutRectProblem: String { "\(uidWithoutRect) of \(uidNodes) uid nodes have no rect" }
        var badUIDProblem: String { "\(badUID) of \(uidNodes) uids are not digits and underscores" }

        /// An applied switch whose key is on no node at all.
        func switchProblems(appliedSwitches: [ExtractionSwitch: Bool]) -> [String] {
            var problems: [String] = []
            if appliedSwitches[.tagNames] == true, elements > 0, withNodeName == 0 { problems.append("no node has a nodeName") }
            if appliedSwitches[.urls] == true, links > 0, linksWithURL == 0 { problems.append("no link has a url") }
            return problems
        }
    }

    private func shapeCounts() -> ShapeCounts {
        var counts = ShapeCounts()
        var stack = [root]
        while let node = stack.popLast() {
            stack.append(contentsOf: node.children)
            guard node.type != "text", node.type != "root" else { continue }
            counts.elements += 1
            if !node.nodeName.isEmpty { counts.withNodeName += 1 }
            if let uid = node.uid {
                counts.uidNodes += 1
                if node.rect == nil { counts.uidWithoutRect += 1 }
                if ExtractionUID(uid) == nil { counts.badUID += 1 }
                if node.type == "link" {
                    counts.links += 1
                    if node.url != nil { counts.linksWithURL += 1 }
                }
            }
        }
        return counts
    }
}

/// Text helpers shared by the model, the renderer and the merge.
enum ExtractionText {
    /// Whitespace runs collapsed to one space, trimmed.
    static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// True for a non-empty name with no letter and no digit: an icon glyph such as "★" or "×".
    static func isIconOnly(_ text: String) -> Bool {
        !text.isEmpty && !text.unicodeScalars.contains { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }
    }
}
