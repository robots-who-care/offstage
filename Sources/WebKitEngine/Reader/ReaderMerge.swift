import Foundation

/// The merge rule: when the reader script's name replaces the extraction's (risk 5 of ofs-vhe.1's design; ofs-vhe.3).
///
/// The extraction's name is WebKit's own and DOM-literal, and it agreed with Playwright's name, equal or contained, on
/// 95 to 99% of matched lines in the confirming bake-off. So it stays unless the script's result carries evidence of
/// something the JSON cannot show. In order, the first rule that applies decides:
///
/// 1. No script name, or an empty one: the extraction's.
/// 2. The same name (whitespace collapsed): the extraction's.
/// 3. The extraction has no name: the script's (`extractionEmpty`; Wikipedia's caret back-links, icon buttons).
/// 4. A script name that hit its node budget (`truncated`) never replaces a non-empty one.
/// 5. The extraction's name has no letter or digit and the script's has: the script's (`extractionIconOnly`).
/// 6. The script left out aria-hidden text, or the script hinted aria-hidden text inside the element: the script's
///    (`ariaHidden`, gap 5: "Star ★ 1.2k" against "Star").
/// 7. The script's name comes from aria-labelledby: the script's (`labelledBy`, gap 2: WebKit shortens or drops long
///    labelledby text).
/// 8. The script's name comes from `<label>` elements: the script's (`labels`, gap 3).
/// 9. The script's name includes CSS generated content: the script's (`generatedContent`, gap 1).
/// 10. The script's name includes visually hidden text, which the read's clipped-content setting drops: the script's
///     (`visuallyHidden`, gap 4).
/// 11. Otherwise the extraction's: two names from the same element that differ without such evidence are two readings
///     of the same markup, and WebKit's is the one its own interaction calls describe.
///
/// Under the default policy only suspect lines ask for a script name (`ReaderBridge`), so rules 9 and 10 mostly act in
/// "all" reads. A name the element's own markup takes from somewhere else (aria-label, title, placeholder, an input's
/// value) is the same in both when both read it, and falls to rule 2.
enum ReaderMerge {
    /// Why the script's name won.
    enum Reason: String, Equatable, Sendable, CaseIterable {
        case extractionEmpty = "extraction-empty"
        case extractionIconOnly = "extraction-icon-only"
        case ariaHidden = "aria-hidden"
        case labelledBy = "labelledby"
        case labels = "label"
        case generatedContent = "css"
        case visuallyHidden = "visually-hidden"
    }

    /// The reader script's name for one element (`offstageReader.names`, `orphans`, `resolve`).
    struct ScriptName: Equatable, Sendable {
        var name: String
        /// The step that produced it: labelledby, embedded, aria-label, alt, value, label, caption, content, title,
        /// placeholder or none.
        var source: String
        var css = false
        var visuallyHidden = false
        var ariaHidden = false
        var inAriaHidden = false
        var truncated = false

        /// Reads the script's reply object; nil for anything else.
        init?(reply value: Any?) {
            guard let reply = value as? [String: Any] else { return nil }
            name = ExtractionText.collapse(LoneSurrogates.repaired(reply["name"] as? String ?? ""))
            source = reply["source"] as? String ?? "none"
            css = reply["css"] as? Bool ?? false
            visuallyHidden = reply["visuallyHidden"] as? Bool ?? false
            ariaHidden = reply["ariaHidden"] as? Bool ?? false
            inAriaHidden = reply["inAriaHidden"] as? Bool ?? false
            truncated = reply["truncated"] as? Bool ?? false
        }

        init(name: String, source: String, css: Bool = false, visuallyHidden: Bool = false, ariaHidden: Bool = false,
             inAriaHidden: Bool = false, truncated: Bool = false) {
            self.name = name
            self.source = source
            self.css = css
            self.visuallyHidden = visuallyHidden
            self.ariaHidden = ariaHidden
            self.inAriaHidden = inAriaHidden
            self.truncated = truncated
        }
    }

    /// The name a line shows and where it came from. `hinted`: the script found aria-hidden text inside the element.
    static func decide(extraction rawExtraction: String, script: ScriptName?, hinted: Bool) -> (name: String, source: ReaderNameSource) {
        let extraction = ExtractionText.collapse(rawExtraction)
        guard let script, !script.name.isEmpty else { return (extraction, .extraction) }
        if script.name == extraction { return (extraction, .extraction) }
        func scripts(_ reason: Reason) -> (String, ReaderNameSource) { (script.name, .script(source: script.source, reason: reason)) }
        if extraction.isEmpty { return scripts(.extractionEmpty) }
        if script.truncated { return (extraction, .extraction) }
        if ExtractionText.isIconOnly(extraction) && !ExtractionText.isIconOnly(script.name) { return scripts(.extractionIconOnly) }
        if script.ariaHidden || hinted { return scripts(.ariaHidden) }
        if script.source == "labelledby" { return scripts(.labelledBy) }
        if script.source == "label" { return scripts(.labels) }
        if script.css { return scripts(.generatedContent) }
        if script.visuallyHidden { return scripts(.visuallyHidden) }
        return (extraction, .extraction)
    }

    /// Whether a line asks the script for a name under the default policy: an empty or icon-only extraction name, an
    /// aria-labelledby key (WebKit's labelledby text can be short), or a form control with no key that labels it.
    /// Picked from the JSON alone (spikes/06-reader/native/join: 15% of Wikipedia's uid lines, 8% of GitHub's). The
    /// page adds two hints in the same call (`ReaderBridge`): aria-hidden text inside the element (gap 5), and an
    /// aria-labelledby attribute, since WebKit drops the key altogether when the text is long or hidden (gap 2).
    static func isSuspect(_ line: ReaderLine) -> Bool {
        guard let element = line.element else { return false }
        let name = ExtractionText.collapse(line.extractionName)
        if name.isEmpty || ExtractionText.isIconOnly(name) { return true }
        if element.hasLabelledByKey { return true }
        return element.isControl && !element.hasLabelKey
    }
}
