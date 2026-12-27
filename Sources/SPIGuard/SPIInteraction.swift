import CoreGraphics

/// One input action through WebKit's text-extraction interaction SPI.
public struct InteractionRequest: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// A trusted click at `location` or on `nodeIdentifier`.
        case click
        /// A hover at `location` or on `nodeIdentifier`.
        case hover
        /// Key presses of `text` into whatever has focus (or `nodeIdentifier`): real keydown
        /// events, needed for one-time-code boxes.
        case keyPress
        /// Paste-style text input into `nodeIdentifier` (beforeinput and input, no keydown).
        case textInput
        /// Picks the `<option>` whose value is `text` in the select `nodeIdentifier`.
        case selectMenuItem
        /// Scrolls the scrollable area at `location` or `nodeIdentifier` by `scrollDelta`.
        case scroll
    }

    public var action: Action
    /// A `uid` from a text extraction.
    public var nodeIdentifier: String?
    /// Web view coordinates, top-left origin; must be inside the visible bounds.
    public var location: CGPoint?
    public var text: String?
    /// For `textInput`: replace the field's value instead of inserting.
    public var replacesAll: Bool
    /// For `scroll`: the distance in points, positive y down. Nil scrolls one page down.
    public var scrollDelta: CGSize?

    public init(action: Action, nodeIdentifier: String? = nil, location: CGPoint? = nil,
                text: String? = nil, replacesAll: Bool = false, scrollDelta: CGSize? = nil) {
        self.scrollDelta = scrollDelta
        self.action = action
        self.nodeIdentifier = nodeIdentifier
        self.location = location
        self.text = text
        self.replacesAll = replacesAll
    }

    /// The feature this request needs: node-addressed text and menu actions need the by-node
    /// properties; clicks and hovers by location need only the click route. Public so the engine's
    /// input router can tell a missing feature from a refusal before the request leaves (ofs-vhe.10).
    public var feature: SPIFeature {
        switch action {
        case .click, .hover: nodeIdentifier == nil ? .interactionClick : .interactionByNode
        case .scroll: .interactionByNode
        case .keyPress: .interactionKeyPress
        case .textInput, .selectMenuItem: .interactionByNode
        }
    }
}

/// What WebKit reported after an interaction.
public struct InteractionOutcome: Sendable, Equatable {
    /// WebKit's natural-language summary of what happened, when it gives one.
    public let summary: String?
    /// The element acted on, in main-frame coordinates, when this macOS reports it.
    public let interactedElementBounds: CGRect?
}

/// Options for a text extraction.
public struct ExtractionRequest: Sendable, Equatable {
    public enum Format: Sendable, Equatable { case textTree, html, markdown, json, plainText }
    public enum NodeIdentifiers: Sendable, Equatable { case none, editableOnly, interactive, allContainers }

    public var format: Format
    public var nodeIdentifiers: NodeIdentifiers
    public var includesRects: Bool
    /// Apply WebKit's own filters (text recognition, classifier, rules). Off by default: the
    /// agent should see the whole page.
    public var appliesFilters: Bool
    /// Output switches, each its own optional feature (`ExtractionSwitch.feature`). A switch left
    /// out keeps WebKit's default. A switch whose feature is unavailable is not set, never fatal:
    /// `TextExtraction.skippedSwitches` lists it, so the caller can degrade (ofs-vhe.3).
    public var switches: [ExtractionSwitch: Bool]

    public init(format: Format = .textTree, nodeIdentifiers: NodeIdentifiers = .interactive,
                includesRects: Bool = false, appliesFilters: Bool = false, switches: [ExtractionSwitch: Bool] = [:]) {
        self.format = format
        self.nodeIdentifiers = nodeIdentifiers
        self.includesRects = includesRects
        self.appliesFilters = appliesFilters
        self.switches = switches
    }
}

/// An optional output switch of the text extraction. Each one changes the output silently when it
/// is missing, so each is its own feature, and the reader's canary page checks their effect.
public enum ExtractionSwitch: String, CaseIterable, Sendable, Codable {
    /// Content an ancestor clips away (a closed `<details>`). The reader turns it off; macOS 27.0's
    /// headers do not have it.
    case clippedContent = "clipped-content"
    /// Skipping content under 0.05 opacity. The reader turns it off, so hover-revealed links stay.
    case skipsNearlyTransparentContent = "skip-nearly-transparent-content"
    /// aria-* keys, label, alt, title, placeholder and role.
    case accessibilityAttributes = "accessibility-attributes"
    /// nodeName.
    case tagNames = "tag-names"
    /// url on links.
    case urls

    /// The feature that guards the switch.
    public var feature: SPIFeature {
        switch self {
        case .clippedContent: .extractionClippedContent
        case .skipsNearlyTransparentContent: .extractionTransparentContent
        case .accessibilityAttributes: .extractionAccessibilityAttributes
        case .tagNames: .extractionTagNames
        case .urls: .extractionURLs
        }
    }
}
