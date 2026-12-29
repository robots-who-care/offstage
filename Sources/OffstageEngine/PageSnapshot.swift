import Foundation

/// A structured read of the page (`ReadMode.snapshot`, ofs-vhe.6): every line the reader renders, in read order, with
/// the refs `PageAction` can target, the frames the lines came from, and each element's box at read time.
///
/// The engine holds the read a snapshot came from: refs resolve against it, and the next snapshot read of the tab
/// replaces it (a ref from an older read then fails as `EngineError.staleRef`).
public struct PageSnapshot: Sendable, Equatable {
    /// A box in CSS pixels, in the main frame's viewport at read time (top-left origin). Elements in subframes are in
    /// the same coordinates.
    public struct Box: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        /// Whether the two boxes overlap with a positive area. A box with no area intersects nothing.
        public func intersects(_ other: Box) -> Bool {
            guard width > 0, height > 0, other.width > 0, other.height > 0 else { return false }
            return x < other.x + other.width && other.x < x + width && y < other.y + other.height && other.y < y + height
        }
    }

    /// One frame of the read, main frame first.
    public struct Frame: Sendable, Equatable {
        public var url: URL?
        /// Empty for the main frame; else the parent's path plus the frame's index among its parent's frame elements.
        public var path: [Int]
        public var isCrossOrigin: Bool
        public var isMainFrame: Bool { path.isEmpty }

        public init(url: URL?, path: [Int], isCrossOrigin: Bool) {
            self.url = url
            self.path = path
            self.isCrossOrigin = isCrossOrigin
        }
    }

    /// Where a line's name came from.
    public enum NameSource: Sendable, Equatable {
        /// WebKit's text extraction (the default).
        case extraction
        /// Offstage's reader script won under the merge rule: `step` is the script's step (content, labelledby, label,
        /// title, ...), `reason` why it won (extraction-empty, aria-hidden, labelledby, label, css, visually-hidden, ...).
        /// Such a name can come from text the page hides or generates, so the snapshot file says so.
        case script(step: String, reason: String)
        /// Offstage's own DOM reader read the page (`Reader.domReader`, ofs-xqd.23): there is no WebKit name, and `step` is
        /// the reader script's accname step (content, labelledby, label, title, ..., or none).
        case dom(step: String)
    }

    /// Which reader produced the snapshot.
    public enum Reader: Sendable, Equatable {
        /// WebKit's text extraction, with Offstage's reader script filling names and refs: the primary reader
        /// (docs/decisions.md, "Reader: WebKit text extraction...").
        case extraction
        /// Offstage's own DOM reader, the fallback when the extraction cannot be used (ofs-xqd.23): the reader script
        /// walking the DOM in every frame it reaches. Names and roles follow Offstage's own rules and may differ from
        /// WebKit's; every ref is a script ref.
        case domReader(Fallback)
    }

    /// Why a snapshot came from the DOM reader.
    public enum Fallback: String, Sendable, Equatable {
        /// The capability record says WebKit's text extraction cannot be used on this Mac: its private call or its
        /// setting is missing (or a dev run turned it off with `OFFSTAGE_SPI_DISABLE`).
        case extractionUnavailable = "extraction-unavailable"
        /// The extraction answered with something the reader could not read: not JSON, or JSON whose keys changed.
        case extractionUnreadable = "extraction-unreadable"

        /// One plain sentence for the read tool's reply and the snapshot file, in Offstage's words.
        public var sentence: String {
            switch self {
            case .extractionUnavailable:
                "read by Offstage's own DOM reader because WebKit's text extraction is unavailable on this Mac; names and roles may differ"
            case .extractionUnreadable:
                "read by Offstage's own DOM reader because WebKit's text extraction answered in a form Offstage could not read; names and roles may differ"
            }
        }
    }

    /// One line: an element, or a run of text between elements.
    public struct Line: Sendable, Equatable {
        /// Nesting level in the read, from 0.
        public var depth: Int
        /// The role the reader computed from the page's markup; "text" for a text line.
        public var role: String
        /// The element's name as the reader shows it; "" when none.
        public var name: String
        /// The ref an action can target: a WebKit node id (`177`, `5_1_361` in a subframe) or a reader script ref
        /// (`s1x2.3`) for a widget WebKit gave no node id. Nil for lines without one: text, headings, structure.
        public var ref: String?
        /// Bracketed states without brackets: checked, selected, expanded, disabled, pressed, level=<n>.
        public var states: [String]
        /// A link's target as the line shows it: a path on the page's origin, `#fragment` on the page itself, else
        /// the whole URL.
        public var url: String?
        /// Text that is not the name: a text line's text, or the own text of an element whose role takes no name
        /// from its content (a generic clickable).
        public var inline: String
        /// Index into `PageSnapshot.frames`; nil when the read could not tell.
        public var frame: Int?
        /// The element's box at read time; nil for text lines and elements without one.
        public var box: Box?
        public var nameSource: NameSource
        /// The reader script's name for the element, when the read asked for one, whether or not it was shown.
        public var scriptName: String?
        public var isText: Bool
        /// A `<select>`'s options in page order, as the read found them (ofs-6kw): the line shows some of them, so an agent
        /// can choose one without guessing (`SelectOption.snapshotText`). Kept apart from `inline`, so a text target never
        /// matches a select by an option's label. Empty for every other line.
        public var options: [SelectOption]
        /// How many options the select has, when the read listed only some of them (at least `options.count`).
        public var optionTotal: Int

        public init(depth: Int, role: String, name: String, ref: String?, states: [String] = [], url: String? = nil,
                    inline: String = "", frame: Int? = 0, box: Box? = nil, nameSource: NameSource = .extraction,
                    scriptName: String? = nil, isText: Bool = false, options: [SelectOption] = [],
                    optionTotal: Int = 0) {
            self.depth = depth
            self.role = role
            self.name = name
            self.ref = ref
            self.states = states
            self.url = url
            self.inline = inline
            self.frame = frame
            self.box = box
            self.nameSource = nameSource
            self.scriptName = scriptName
            self.isText = isText
            self.options = options
            self.optionTotal = max(optionTotal, options.count)
        }

        /// A line of text between elements.
        public static func text(_ text: String, depth: Int, frame: Int? = 0) -> Line {
            Line(depth: depth, role: "text", name: "", ref: nil, inline: text, frame: frame, isText: true)
        }
    }

    public var lines: [Line]
    /// Main frame first.
    public var frames: [Frame]
    /// The main frame's viewport at read time: origin zero, the web view's size in CSS pixels.
    public var viewport: Box
    /// Frames the read could not reach (zero: every frame is in).
    public var omittedFrames: Int
    /// What a missing engine feature took away from the read, one sentence each, in Offstage's words (no page text).
    public var degraded: [String]
    /// The reader that produced the snapshot: the extraction, or the DOM reader fallback (ofs-xqd.23), which the read
    /// tool's reply says in one line.
    public var reader: Reader

    public init(lines: [Line], frames: [Frame], viewport: Box, omittedFrames: Int = 0, degraded: [String] = [],
                reader: Reader = .extraction) {
        self.lines = lines
        self.frames = frames
        self.viewport = viewport
        self.omittedFrames = omittedFrames
        self.degraded = degraded
        self.reader = reader
    }

    /// Whether the line is an element with a ref whose box intersects the viewport at read time: the snapshot's
    /// "in view" rule (docs/architecture.md, "Read tool, snapshot mode").
    public func isInView(_ line: Line) -> Bool {
        guard line.ref != nil, let box = line.box else { return false }
        return box.intersects(viewport)
    }
}
