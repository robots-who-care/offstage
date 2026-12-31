import CoreGraphics
import Foundation
import OffstageEngine

/// One line of a read: what the renderer builds from the JSON, then what the merge adds (the script's name, refs and
/// frame). Internal: the read tool's output is ofs-vhe.6's.
struct ReaderLine {
    let depth: Int
    /// Computed from the JSON (`ReaderRenderer.role`), not WebKit's accessibility role; "text" for a text line.
    let role: String
    /// The name the extraction's JSON gives under the renderer's rules; "" when none.
    let extractionName: String
    /// The name the read shows: the extraction's, or the script's when the merge rule picks it (`nameSource`).
    var name: String
    var nameSource: ReaderNameSource = .extraction
    /// The reader script's name, when the read asked for one (or the place matcher returned one): kept for the merge's
    /// measurements even when the extraction's name stayed.
    var scriptName: String?
    /// Text of a ref'd node whose role takes no name from content (a generic clickable, a combobox's value); a text
    /// line's text.
    let inline: String
    /// A link's target as the JSON gives it.
    let url: String?
    /// Bracketed states, without brackets: checked, selected, expanded, disabled, pressed, level=<n>.
    let states: [String]
    /// What the line keeps of its JSON node; nil for a text line.
    let element: Element?
    /// The frame the node belongs to (`ReaderFrame.key`), when the read could tell.
    let frameKey: String?
    /// The ref the read shows: the node's uid, or a script ref for a widget WebKit gave no uid (an orphan).
    var ref: String?
    /// The reader script's ref for the same element, when the join reached it: how state, hit tests, select and
    /// the unrendered check find the element in Offstage's world. Equal to `ref` for an orphan.
    var scriptRef: String?

    var isText: Bool { element == nil }
    var uid: String? { element?.uid }
    var rect: CGRect? { element?.rect }
    var isInteractive: Bool { ReaderRenderer.interactiveRoles.contains(role) }
    /// A uid-less line with a role Claude can act on: it needs a script ref (its join tag, else the place matcher).
    var isOrphan: Bool {
        guard let element, element.uid == nil else { return false }
        return element.nodeName == "summary" || ReaderRenderer.actionableRoles.contains(element.authorRole ?? "")
    }

    /// What a line keeps of its JSON node: small, so a held read does not keep the whole tree alive.
    struct Element: Equatable {
        let type: String
        let nodeName: String
        let uid: String?
        let rect: CGRect?
        /// The author's role (first token), when set.
        let authorRole: String?
        let joinTag: ReaderJoin.Tag?
        let hasLabeledByKey: Bool
        /// Any of the keys that label a control (`ReaderRenderer.labelKeys`).
        let hasLabelKey: Bool
        /// An orphan's own text (every text node below it, whitespace collapsed), for the place matcher's
        /// description; nil for other lines.
        let orphanText: String?
        /// What the read says of the element's state, for a line the join did not reach (ofs-vhe.13): the actionability
        /// checks judge such a line from it, since no script can find its element.
        let readState: ReadState
        /// A `<select>`'s options as the JSON lists them (ofs-6kw), shown on its line; empty for every other node. The
        /// extraction does not say which are disabled.
        let options: [SelectOption]
        /// How many options the select has, which is more than `options` lists when the script cut the list short.
        let optionTotal: Int
        /// The kind of text field the read says the element is (`TextEntryReport.FieldKind`), for a fill whose field cannot
        /// be judged from script (ofs-ci7): a single-line text input (`controlType` empty or one of the text types), a text
        /// area, or editable content; nil for anything else, a date, time, color or range input included.
        let fieldKind: TextEntryReport.FieldKind?
        /// An input's type as the JSON gives it (`controlType`), lowercased; "" for any other node and for an input that
        /// names none. sign_in tells a password field from a username field by it (ofs-57v.8, `SignInFormFinder`).
        let controlType: String
        /// A form control: its name comes from label keys only.
        var isControl: Bool { ReaderRenderer.controlTypes.contains(type) }

        init(_ node: ExtractionNode, context: ReadContext = ReadContext()) {
            type = node.type
            nodeName = node.nodeName
            uid = node.uid
            rect = node.rect
            authorRole = node.role
            joinTag = node.joinTag
            hasLabeledByKey = !node.string("aria-labelledby").isEmpty
            hasLabelKey = ReaderRenderer.labelKeys.contains { !node.string($0).isEmpty }
            let isOrphan = node.uid == nil && (node.nodeName == "summary" || ReaderRenderer.actionableRoles.contains(node.role ?? ""))
            orphanText = isOrphan ? ReaderRenderer.subtreeText(of: node) : nil
            readState = ReadState(node, context: context)
            options = node.type == "select"
                ? node.options.map { SelectOption(label: $0.label, value: $0.value, isSelected: $0.isSelected) } : []
            optionTotal = node.type == "select" ? max(options.count, Int(node.string("optionCount")) ?? 0) : 0
            fieldKind = Self.fieldKind(node, typing: readState.typing)
            controlType = node.type == "input" ? node.string("controlType").lowercased() : ""
        }

        /// Input types that take one line of typed text (`offstageReader`'s TYPING_TEXT_TYPES).
        static let singleLineTypes: Set<String> = ["text", "search", "email", "url", "tel", "password", "number"]

        private static func fieldKind(_ node: ExtractionNode, typing: ReadState.Typing) -> TextEntryReport.FieldKind? {
            switch node.type {
            case "textarea": return .textArea
            case "input":
                let kind = node.string("controlType").lowercased()
                return kind.isEmpty || singleLineTypes.contains(kind) ? .input : nil
            default: return typing == .editable ? .editable : nil
            }
        }
    }

    /// The element's state as the extraction's JSON carries it (ofs-vhe.13), judged with the reader script's rules
    /// (`offstageReader.isDisabled`, `isReadOnly`, `typingKind`) as far as the JSON allows. WebKit's JSON (version 2,
    /// macOS 27.3, measured on actionability.html) gives a control its own `disabled` (a control in a disabled fieldset
    /// carries it too, as WebKit computes the control's state) and `readonly` (an input or text area), every `aria-*`
    /// attribute of the node,
    /// `controlType` (an input's type) and `contentEditable` as the type of an editing host; what a node inherits from the
    /// nodes above it comes from `ReadContext`.
    struct ReadState: Equatable {
        /// How the element takes typing, as `offstageReader.typingKind` names it.
        enum Typing: String, Equatable {
            case value, select, editable, file, none
        }

        /// Disabled: its own `disabled` (not a fieldset's), `aria-disabled="true"` on it, or either inherited.
        let disabled: Bool
        /// Read-only: `readonly` on an input or text area, `aria-readonly="true"` on it or on the editing host it is in.
        let readOnly: Bool
        let typing: Typing

        init(_ node: ExtractionNode, context: ReadContext) {
            disabled = context.disabled || ReadContext.ownDisabled(node) || ReadContext.ariaTrue(node, "aria-disabled")
            let host = context.editingHost ?? (node.type == "contentEditable" ? ReadContext.ariaTrue(node, "aria-readonly") : nil)
            let typing: Typing
            switch node.type {
            case "textarea": typing = .value
            case "select": typing = .select
            case "input":
                let kind = node.string("controlType").lowercased()
                typing = kind == "file" ? .file
                    : kind.isEmpty || ReadState.typingTypes.contains(kind) ? .value : .none
            default: typing = host != nil ? .editable : .none
            }
            self.typing = typing
            readOnly = ((node.type == "input" || node.type == "textarea") && node.fields["readonly"] == "true")
                || ReadContext.ariaTrue(node, "aria-readonly") || host == true
        }

        /// Input types that take typing (`offstageReader`'s TYPING_TEXT_TYPES and TYPING_VALUE_TYPES).
        static let typingTypes: Set<String> = [
            "text", "search", "email", "url", "tel", "password", "number", "date", "datetime-local", "month", "week", "time", "color",
            "range",
        ]
    }

    /// What a node passes down to the nodes below it in the extraction, for `ReadState`: disabled (a disabled control other
    /// than a fieldset, or `aria-disabled="true"`, as `offstageReader.isDisabled` walks ancestors), and the editing host it
    /// is in, with whether that host is `aria-readonly`. A frame's content starts afresh, as the reader script's walk stops
    /// at its document.
    struct ReadContext: Equatable {
        var disabled = false
        /// Inside an editing host: whether the host has `aria-readonly="true"`; nil outside one.
        var editingHost: Bool?

        /// The context `node`'s children get.
        func below(_ node: ExtractionNode) -> ReadContext {
            if node.type == "iframe" { return ReadContext() }
            var next = self
            if Self.ownDisabled(node) || Self.ariaTrue(node, "aria-disabled") { next.disabled = true }
            if next.editingHost == nil, node.type == "contentEditable" { next.editingHost = Self.ariaTrue(node, "aria-readonly") }
            return next
        }

        /// The node's own `disabled` key, for anything but a fieldset (whose first legend stays enabled; its controls carry
        /// their own `disabled`).
        static func ownDisabled(_ node: ExtractionNode) -> Bool {
            node.fields["disabled"] == "true" && node.nodeName != "fieldset" && node.type != "fieldset"
        }

        /// `key` is exactly `true`, as the reader script compares it.
        static func ariaTrue(_ node: ExtractionNode, _ key: String) -> Bool { node.fields[key] == "true" }
    }
}

/// Where a line's name came from.
enum ReaderNameSource: Equatable {
    /// The extraction's JSON (the default).
    case extraction
    /// The reader script's name won under the merge rule (`ReaderMerge`); `source` is the script's step
    /// (content, labelledby, label, title, ...), `reason` why it won.
    case script(source: String, reason: ReaderMerge.Reason)
    /// The DOM reader read the page (ofs-xqd.23, `ReaderSource.domReader`): no extraction name exists; `source` is the
    /// reader script's accname step.
    case dom(source: String)
}

/// The renderer: WebKit's extraction JSON to the lines an agent reads (ported from
/// spikes/06-reader/native/confirm/Render.swift, the bake-off's candidate renderer; ofs-vhe.3).
///
/// Line format, two spaces of indent per level:
///
///     - <role> "<name>" [ref=<ref>] [<state>]... [-> <url>][: <inline text>]
///     - text: <text>
///
/// - **Role:** the author's `role` (first token), else the `type`, `controlType` and `nodeName` mapped to an implicit
///   role. Not WebKit's accessibility role.
/// - **Name:** inputs: aria-labelledby text, aria-label, label, title, placeholder. Roles that take their name from
///   content: aria-labelledby, aria-label, the subtree's text (nested actionable items left out), the first
///   descendant alt, title. Images: alt, aria-label, title. Others: aria-labelledby, aria-label, title. The merge may
///   replace it with the reader script's name.
/// - **Ref:** the uid, or a script ref for an orphan; states from `aria-*` keys; level for headings.
/// - **URL:** a path on the page's origin, `#fragment` on the page itself, else the whole URL.
///
/// Lines exist for every uid node (but an input's own built-in parts, `isBuiltInPart`), explicit roles (not
/// presentation, none or generic), headings, dialogs, named regions, images with alt and, new against the probe,
/// `<summary>`: it is actionable, and the reader gives it a script ref (the probe left it out, NATIVE.md "The ARIA
/// fixture"). Text outside lines becomes `- text:` lines, adjacent ones merged. An actionable line folds its
/// descendants into its name, except nested actionable uid nodes, which get their own indented line. A generic
/// clickable folds only short plain text (80 characters, no nested line).
///
/// `dropsEmptyRects` drops every node whose rect has no area, with its subtree: the reader's filter when the
/// clipped-content switch is missing (macOS 27.0's headers lack it), as the bake-off's "clip on" reader did. It is
/// partial: on 27.3 WebKit gives content an ancestor clips away its full rect, so only nodes with no area of their own
/// go (27.0 itself is not measured).
enum ReaderRenderer {
    static let interactiveRoles: Set<String> = [
        "link", "button", "textbox", "searchbox", "combobox", "checkbox", "radio", "switch", "tab",
        "menuitem", "menuitemcheckbox", "menuitemradio", "option", "slider", "spinbutton", "listbox",
    ]
    /// Roles a widget needs before Claude can act on it (the reader script's ACTIONABLE_ROLES).
    static let actionableRoles: Set<String> = [
        "button", "link", "checkbox", "radio", "switch", "tab", "menuitem", "menuitemcheckbox", "menuitemradio",
        "option", "slider", "spinbutton", "textbox", "searchbox", "combobox", "gridcell", "treeitem",
    ]
    static let nameFromContent: Set<String> = [
        "button", "cell", "checkbox", "columnheader", "gridcell", "heading", "link", "menuitem", "menuitemcheckbox",
        "menuitemradio", "option", "radio", "row", "rowheader", "switch", "tab", "tooltip", "treeitem",
    ]
    static let inputRoles: Set<String> = ["textbox", "searchbox", "combobox", "slider", "spinbutton"]
    /// Node types whose name comes from label keys only.
    static let controlTypes: Set<String> = ["input", "textarea", "select", "contentEditable"]
    /// Keys that label a control.
    static let labelKeys = ["aria-labelledby", "aria-label", "label", "title", "placeholder"]

    // MARK: Building lines

    /// The lines of `document`. `mainFrameKey` and `framePrefixes` (uid prefix to frame key, from tagged nodes)
    /// attribute each line to its frame; a node's own join tag wins.
    /// `iframeKeys` (an iframe node's uid to the key of the frame it holds) attributes the content of frames no tagged
    /// node names, as the bridge measures them when the join is missing.
    static func lines(of document: ExtractionDocument, mainFrameKey: String?, framePrefixes: [String: String],
                      iframeKeys: [String: String] = [:], dropsEmptyRects: Bool) -> [ReaderLine] {
        var builder = Builder(dropsEmptyRects: dropsEmptyRects, framePrefixes: framePrefixes, iframeKeys: iframeKeys)
        for child in document.root.children { builder.emit(child, depth: 0, frameKey: mainFrameKey, context: ReaderLine.ReadContext()) }
        builder.flushText()
        return builder.out
    }

    private struct Builder {
        let dropsEmptyRects: Bool
        let framePrefixes: [String: String]
        let iframeKeys: [String: String]
        var out: [ReaderLine] = []
        var pendingText: [String] = []
        var pendingDepth = 0
        var pendingFrame: String?

        mutating func flushText() {
            guard !pendingText.isEmpty else { return }
            let text = ExtractionText.collapse(pendingText.joined(separator: " "))
            if !text.isEmpty {
                out.append(ReaderLine(depth: pendingDepth, role: "text", extractionName: "", name: "", inline: text, url: nil,
                                      states: [], element: nil, frameKey: pendingFrame))
            }
            pendingText = []
        }

        /// `context`: what the nodes above `node` pass down (`ReaderLine.ReadContext`), for the line's `readState`.
        mutating func emit(_ node: ExtractionNode, depth: Int, frameKey inherited: String?, context: ReaderLine.ReadContext) {
            if dropsEmptyRects && node.isRectEmpty { return }
            if node.type == "text" {
                let text = ExtractionText.collapse(node.content)
                if !text.isEmpty {
                    if pendingText.isEmpty { pendingDepth = depth; pendingFrame = inherited }
                    pendingText.append(text)
                }
                return
            }
            let frameKey = ReaderRenderer.frameKey(of: node, framePrefixes: framePrefixes) ?? inherited
            // A frame's content belongs to the frame: its key comes from the first attributable node inside.
            let childFrame = node.type == "iframe"
                ? ReaderRenderer.frameKey(inside: node, framePrefixes: framePrefixes) ?? node.uid.flatMap { iframeKeys[$0] }
                : frameKey
            let role = ReaderRenderer.role(of: node)
            let isLine = node.uid != nil || ReaderRenderer.isStructural(node, role: role)
            let childContext = context.below(node)
            guard isLine else {
                for child in node.children { emit(child, depth: depth, frameKey: childFrame, context: childContext) }
                return
            }
            flushText()
            var folded = Folded()
            var folds = node.uid != nil && (nameFromContent.contains(role) || inputRoles.contains(role) || role == "generic" || role == "img")
                || role == "heading" || (node.uid == nil && nameFromContent.contains(role))
            if folds { ReaderRenderer.fold(node, context: childContext, into: &folded) }
            // A generic clickable container (a card, a wrapper with a delegated listener) folds only short plain text;
            // anything bigger keeps its own lines under it.
            if folds && role == "generic"
                && (!folded.nested.isEmpty || folded.text.joined(separator: " ").count > 80 || ReaderRenderer.hasStructure(node)) {
                folds = false
                folded = Folded()
            }
            let (name, inline) = ReaderRenderer.name(of: node, role: role, folded: folded, folds: folds)
            out.append(ReaderLine(depth: depth, role: role, extractionName: name, name: name, inline: inline,
                                  url: role == "link" ? node.url : nil, states: ReaderRenderer.states(of: node, role: role),
                                  element: ReaderLine.Element(node, context: context), frameKey: frameKey))
            if folds {
                for (nested, nestedContext) in folded.nested { emit(nested, depth: depth + 1, frameKey: childFrame, context: nestedContext) }
            } else {
                for child in node.children where !ReaderRenderer.isBuiltInPart(child, of: node) {
                    emit(child, depth: depth + 1, frameKey: childFrame, context: childContext)
                }
            }
            flushText()
        }
    }

    /// The frame a node itself names: its join tag, else its uid's prefix (main frame: no prefix).
    static func frameKey(of node: ExtractionNode, framePrefixes: [String: String]) -> String? {
        if let tag = node.joinTag { return tag.frameKey }
        if let uid = node.uid.flatMap(ExtractionUID.init), let prefix = uid.prefix { return framePrefixes[prefix] }
        return nil
    }

    /// The key of the frame an iframe node holds: the first node inside it (nested frames left out) that names its
    /// frame. Nil when nothing inside does, for example a frame the read left out.
    static func frameKey(inside frame: ExtractionNode, framePrefixes: [String: String]) -> String? {
        var queue = frame.children
        var index = 0
        while index < queue.count {
            let node = queue[index]
            index += 1
            if let key = frameKey(of: node, framePrefixes: framePrefixes) { return key }
            if node.type != "iframe" { queue.append(contentsOf: node.children) }
        }
        return nil
    }

    // MARK: Rules

    static func role(of node: ExtractionNode) -> String {
        if let explicit = node.role, explicit != "presentation", explicit != "none" { return explicit }
        switch node.type {
        case "link": return "link"
        case "button": return "button"
        case "input":
            let control = node.string("controlType").lowercased()
            if control == "checkbox" { return node.has("switch") ? "switch" : "checkbox" }
            if control == "radio" { return "radio" }
            if ["submit", "reset", "button", "image", "file"].contains(control) { return "button" }
            if control == "range" { return "slider" }
            if control == "number" { return "spinbutton" }
            if control == "search" { return "searchbox" }
            return "textbox"
        case "textarea", "contentEditable": return "textbox"
        case "select": return node.has("multiple") ? "listbox" : "combobox"
        case "image": return "img"
        case "iframe": return "iframe"
        case "section": return node.string("aria-label").isEmpty && node.string("aria-labelledby").isEmpty ? "generic" : "region"
        case "navigation": return "navigation"
        case "list": return "list"
        case "list-item": return "listitem"
        case "form": return "form"
        default: break
        }
        switch node.nodeName {
        case "h1", "h2", "h3", "h4", "h5", "h6": return "heading"
        case "dialog": return "dialog"
        case "summary": return "button"
        case "p": return "paragraph"
        case "table": return "table"
        case "th": return "columnheader"
        case "td": return "cell"
        case "tr": return "row"
        case "nav": return "navigation"
        case "main": return "main"
        case "article": return "article"
        case "aside": return "complementary"
        case "details", "fieldset": return "group"
        case "a": return node.url != nil ? "link" : "generic"
        case "button": return "button"
        default: return "generic"
        }
    }

    /// Whether a uid-less node gets a line of its own.
    static func isStructural(_ node: ExtractionNode, role: String) -> Bool {
        if let explicit = node.role, !["presentation", "none", "generic"].contains(explicit) { return true }
        if role == "heading" || role == "dialog" || role == "region" { return true }
        if role == "img" && !node.string("alt").isEmpty { return true }
        if node.nodeName == "summary" { return true }
        return false
    }

    struct Folded {
        var text: [String] = []
        var alt: String?
        /// Nested actionable nodes, each with what the nodes above it pass down.
        var nested: [(node: ExtractionNode, context: ReaderLine.ReadContext)] = []
    }

    /// The subtree's text and first alt, stopping at nested actionable nodes with a uid (returned in `nested`). `context`
    /// is what `node`'s children inherit.
    static func fold(_ node: ExtractionNode, context: ReaderLine.ReadContext, into folded: inout Folded) {
        for child in node.children {
            if child.type == "text" {
                let text = ExtractionText.collapse(child.content)
                if !text.isEmpty { folded.text.append(text) }
                continue
            }
            if child.uid != nil, child.type != "image", !isBuiltInPart(child, of: node) {
                let childRole = role(of: child)
                if interactiveRoles.contains(childRole) || (childRole == "generic" && child.hasEvents) {
                    folded.nested.append((child, context))
                    continue
                }
            }
            if folded.alt == nil, !child.string("alt").isEmpty { folded.alt = child.string("alt") }
            fold(child, context: context.below(child), into: &folded)
        }
    }

    /// A part of an input's own user-agent shadow tree that WebKit gave a uid (ofs-vhe.29): a file input's "Choose File"
    /// button, listed as a child `input` (controlType button) with a uid of its own. An `<input>` renders no children of
    /// its own, so a uid node under one is always the browser's, and no script can reach it (a user-agent shadow root is
    /// closed to every world), so as a line it would be a second, nameless button the join leaves without a script ref.
    /// It gets no line: the input's own line is the one ref to act on. Parts without a uid (a date input's month, day and
    /// year fields) were never lines and still fold their text into the input's.
    static func isBuiltInPart(_ child: ExtractionNode, of parent: ExtractionNode) -> Bool {
        parent.type == "input" && child.uid != nil && child.joinTag == nil
    }

    /// Every text node's text below `node`, joined with spaces, whitespace collapsed.
    static func subtreeText(of node: ExtractionNode) -> String {
        var parts: [String] = []
        var stack = Array(node.children.reversed())
        while let next = stack.popLast() {
            if next.type == "text" { parts.append(next.content) }
            stack.append(contentsOf: next.children.reversed())
        }
        return ExtractionText.collapse(parts.joined(separator: " "))
    }

    /// Whether a subtree holds a node that would get a line of its own.
    static func hasStructure(_ node: ExtractionNode) -> Bool {
        for child in node.children where child.type != "text" {
            if child.uid != nil || isStructural(child, role: role(of: child)) { return true }
            if hasStructure(child) { return true }
        }
        return false
    }

    static func name(of node: ExtractionNode, role: String, folded: Folded, folds: Bool) -> (name: String, inline: String) {
        let labelledby = node.string("aria-labelledby"), aria = node.string("aria-label"), label = node.string("label")
        let title = node.string("title"), placeholder = node.string("placeholder"), alt = node.string("alt")
        let subtree = ExtractionText.collapse(([ExtractionText.collapse(node.content)] + folded.text).filter { !$0.isEmpty }.joined(separator: " "))
        if controlTypes.contains(node.type) {
            return ([labelledby, aria, label, title, placeholder].first { !$0.isEmpty } ?? "", "")
        }
        if role == "img" { return ([alt, aria, title].first { !$0.isEmpty } ?? "", "") }
        if nameFromContent.contains(role) {
            return ([labelledby, aria, subtree, folded.alt ?? "", title].first { !$0.isEmpty } ?? "", "")
        }
        let name = [labelledby, aria, title].first { !$0.isEmpty } ?? ""
        return (name, folds && node.type != "input" ? subtree : "")
    }

    static func states(of node: ExtractionNode, role: String) -> [String] {
        var states: [String] = []
        if role == "heading", let level = Int(node.nodeName.dropFirst()) { states.append("level=\(level)") }
        for (key, state) in [("aria-checked", "checked"), ("aria-selected", "selected"), ("aria-expanded", "expanded"),
                             ("aria-disabled", "disabled"), ("aria-pressed", "pressed")] where node.string(key) == "true" {
            states.append(state)
        }
        return states
    }

    // MARK: Formatting

    /// The read's text: one line per `ReaderLine`.
    static func format(_ lines: [ReaderLine], page: URL?) -> String {
        lines.map { format($0, page: page) }.joined(separator: "\n")
    }

    static func format(_ line: ReaderLine, page: URL?) -> String {
        let indent = String(repeating: "  ", count: line.depth)
        if line.isText { return indent + "- text: " + line.inline }
        var text = indent + "- " + line.role
        if !line.name.isEmpty { text += " " + quote(line.name) }
        var tags: [String] = []
        if let ref = line.ref { tags.append("[ref=\(ref)]") }
        tags += line.states.map { "[\($0)]" }
        if !tags.isEmpty { text += " " + tags.joined(separator: " ") }
        if let url = line.url { text += " -> " + shortURL(url, page: page) }
        if !line.inline.isEmpty { text += ": " + line.inline }
        let options = SelectOption.snapshotText(line.element?.options ?? [], total: line.element?.optionTotal, quote: quote)
        if !options.isEmpty { text += " " + options }
        return text
    }

    /// The string as a JSON string literal (quotes, backslashes and control characters escaped; slashes kept).
    static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    static func shortURL(_ raw: String, page: URL?) -> String {
        guard let page, let url = URL(string: raw), url.host == page.host, url.port == page.port, url.scheme == page.scheme else { return raw }
        if url.path == page.path, url.query == page.query, let fragment = url.fragment { return "#" + fragment }
        var text = url.path.isEmpty ? "/" : url.path
        if let query = url.query { text += "?" + query }
        if let fragment = url.fragment { text += "#" + fragment }
        return text
    }
}
