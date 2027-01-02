import AppKit

/// One answer button of a card: its words, what VoiceOver and Voice Control read, and what choosing it does.
struct RevealAnswer {
    enum Role: Equatable {
        /// A bezeled button.
        case plain
        /// Tinted with the accent, not filled (Hand Back during a handoff).
        case tinted
        /// A bezeled button with a wider gap before it (Deny, apart from the Allows).
        case setApart
    }

    /// Stable within its card ("deny", "handBack").
    var id: String
    var title: String
    var toolTip: String
    var accessibilityLabel: String
    var accessibilityHelp: String?
    var role: Role = .plain
    var symbol: String?
    var action: @MainActor () -> Void
}

/// What one card says (ofs-0rs), the same in the sidebar and in the bar: an eyebrow with a glyph, the session's name in
/// bold and when the wait gives up, then a headline, a gray detail or a sentence, the frame line for a question from a
/// frame of another site, and the answers. Worked out from a `RevealItem` with the menu's words for the same question.
struct RevealCardContent {
    enum Glyph: Equatable {
        case needsYou, allowed, ended, paused, held, readOnly

        var symbol: String {
            switch self {
            case .needsYou: "exclamationmark.circle"
            case .allowed: "checkmark"
            case .ended: "clock"
            case .paused: "macwindow"
            case .held: "pause.circle"
            case .readOnly: "pencil.slash"
            }
        }
    }

    var key: String
    var glyph: Glyph
    /// What VoiceOver reads for the glyph; nil leaves it out.
    var glyphDescription: String?
    var eyebrow: String
    /// The run of the eyebrow shown bold (the session's name, or the state word).
    var eyebrowBold: String?
    var headline: String?
    var detail: String?
    var sentence: String?
    var frameLine: String?
    var answers: [RevealAnswer]
    /// The × button's tooltip; nil for a card without one.
    var hideTip: String?
    var groupLabel: String
    /// What VoiceOver announces when the card shows, and again when this changes (a handoff that ended); nil for none.
    var announcement: String?

    /// Everything the card shows, for telling a changed card from the same one.
    var signature: String {
        ([key, eyebrow, eyebrowBold ?? "", headline ?? "", detail ?? "", sentence ?? "", frameLine ?? "", hideTip ?? ""]
            + answers.map { "\($0.id)=\($0.title)" }).joined(separator: "\u{1F}")
    }
}

/// What the cards' buttons do.
struct RevealCardActions {
    var answer: @MainActor (SessionApprovalRow, SessionApprovalRow.Choice) -> Void = { _, _ in }
    var handBack: @MainActor () -> Void = {}
    /// Nil leaves Couldn't Do It out: the app gave no such result.
    var couldNotDoIt: (@MainActor () -> Void)?
    /// Nil leaves Turn Off Read-Only out.
    var turnOffReadOnly: (@MainActor () -> Void)?
    var hide: @MainActor (RevealItem) -> Void = { _ in }
}

@MainActor
enum RevealCards {
    /// The card for `item` of the session `session`.
    static func content(for item: RevealItem, session: String, text: RevealText, timeZone: TimeZone = .current,
                        actions: RevealCardActions) -> RevealCardContent {
        let time = { (date: Date) in text.time(date, timeZone: timeZone) }
        switch item {
        case .question(let question):
            let due = question.deadline.map(time)
            let spoken = question.frameLine.map { text.twoSentences(question.prompt, $0) } ?? question.prompt
            let answers = question.choices.map { choice in
                let title = text.answerTitle(choice)
                return RevealAnswer(
                    id: choice.rawValue, title: title, toolTip: text.answerTip(choice),
                    accessibilityLabel: text.answerAccessibility(answer: title, question: spoken),
                    accessibilityHelp: due.map { text.answerHelp(session: session, time: $0) } ?? session,
                    role: choice == .deny ? .setApart : .plain,
                    action: { actions.answer(question, choice) })
            }
            return RevealCardContent(
                key: item.key, glyph: .needsYou, glyphDescription: text.needsYou,
                eyebrow: due.map { text.answerBy(session: session, time: $0) } ?? session, eyebrowBold: session,
                headline: question.prompt, detail: question.detail, frameLine: question.frameLine, answers: answers,
                groupLabel: text.questionGroup(session), announcement: text.announceQuestion(session: session, question: spoken))
        case .allowed(let note):
            let sentence = note.signsInAfterHandBack ? text.allowedSignIn : text.allowed
            return RevealCardContent(
                key: item.key, glyph: .allowed, eyebrow: text.allowedAt(session: session, time: time(note.at)), eyebrowBold: session,
                sentence: sentence, answers: [], hideTip: text.hideNote, groupLabel: text.allowedGroup(session), announcement: sentence)
        case .handoff(let handoff, let endedAt):
            let handBack = RevealAnswer(id: "handBack", title: text.handBack, toolTip: text.handBackTip, // l10n-ok: an identifier
                                        accessibilityLabel: text.handBack, role: endedAt == nil ? .tinted : .plain,
                                        symbol: endedAt == nil ? "arrow.uturn.backward" : nil, action: actions.handBack)
            if let endedAt {
                return RevealCardContent(
                    key: item.key, glyph: .ended, eyebrow: text.endedAt(session: session, time: time(endedAt)), eyebrowBold: session,
                    headline: text.handoffEnded, detail: text.handoffEndedDetail, answers: [handBack], hideTip: text.hideEnded,
                    groupLabel: text.handoffEndedGroup(session), announcement: text.handoffEnded)
            }
            let due = handoff.deadline.map(time)
            var answers: [RevealAnswer] = []
            if let couldNotDoIt = actions.couldNotDoIt {
                let tip = due.map { text.twoSentences(text.couldNotDoItTip, text.takeOverBy(session: session, time: $0)) } ?? text.couldNotDoItTip
                answers.append(RevealAnswer(id: "couldNotDoIt", title: text.couldNotDoIt, toolTip: tip, // l10n-ok: an identifier
                                            accessibilityLabel: text.couldNotDoIt, accessibilityHelp: text.couldNotDoItTip, action: couldNotDoIt))
            }
            answers.append(handBack)
            return RevealCardContent(
                key: item.key, glyph: .needsYou, glyphDescription: text.needsYou,
                eyebrow: due.map { text.takeOverBy(session: session, time: $0) } ?? session, eyebrowBold: session,
                headline: text.handoffHeadline, sentence: handoff.reason.map(text.handoffSays), answers: answers,
                groupLabel: text.handoffGroup(session), announcement: text.announceHandoff(session))
        case .pausedDialog(let dialog):
            return RevealCardContent(
                key: item.key, glyph: .paused, eyebrow: text.pausedTitle, eyebrowBold: text.pausedTitle,
                sentence: text.pausedText(dialog), answers: [], groupLabel: text.pausedTitle, announcement: text.pausedTitle)
        case .readOnly(let facts):
            let eyebrow = switch facts?.turnedOnBy {
            case .agent?: text.readOnlyByAgent
            case .person?: text.readOnlyByPerson
            case nil: text.readOnly
            }
            var answers: [RevealAnswer] = []
            if let turnOff = actions.turnOffReadOnly {
                answers.append(RevealAnswer(id: "turnOffReadOnly", title: text.turnOffReadOnly, toolTip: text.turnOffReadOnlyTip, // l10n-ok: an identifier
                                            accessibilityLabel: text.turnOffReadOnly, action: turnOff))
            }
            let stopped = (facts?.stoppedWrites ?? 0) > 0
            return RevealCardContent(
                key: item.key, glyph: .readOnly, glyphDescription: text.readOnly, eyebrow: eyebrow, eyebrowBold: text.readOnly,
                headline: stopped ? text.readOnlyStopped : nil, detail: text.readOnlyDetail, answers: answers,
                groupLabel: text.readOnly, announcement: stopped ? text.readOnlyStopped : nil)
        case .held(let facts):
            let sentence = facts.attempts > 0
                ? text.heldTextTried(attempts: facts.attempts, time: time(facts.lastAttempt ?? facts.since))
                : text.heldText
            return RevealCardContent(
                key: item.key, glyph: .held, eyebrow: text.heldEyebrow(time: time(facts.since)), eyebrowBold: text.heldWord,
                sentence: sentence, answers: [], hideTip: text.hideHeld, groupLabel: text.heldGroup, announcement: nil)
        }
    }
}

// MARK: Views

/// A label that wraps to its width inside Auto Layout: it sets its preferred width from its frame on each layout, so its
/// height follows the text at any width (longer translations included).
class RevealWrappingLabel: NSTextField {
    convenience init(_ text: String, font: NSFont, color: NSColor = .labelColor) {
        self.init(wrappingLabelWithString: text)
        self.font = font
        textColor = color
        lineBreakMode = .byWordWrapping
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        followWidth()
    }

    override func layout() {
        super.layout()
        followWidth()
    }

    private func followWidth() {
        guard abs(preferredMaxLayoutWidth - bounds.width) > 0.5, bounds.width > 0 else { return }
        preferredMaxLayoutWidth = bounds.width
        invalidateIntrinsicContentSize()
    }
}

/// A wrapping label whose text can be selected and that takes the focus for it (the full address; ⌘L selects it), which a
/// label made with `wrappingLabelWithString:` refuses.
final class RevealSelectableLabel: RevealWrappingLabel {
    override var acceptsFirstResponder: Bool { isSelectable }
}

/// A button's closure, held by the view that owns the button (a button holds its target weakly).
@MainActor
final class RevealClosureTarget: NSObject {
    let body: @MainActor () -> Void
    init(_ body: @escaping @MainActor () -> Void) { self.body = body }
    @objc func run(_ sender: Any?) { body() }
}

/// The answers of a card, laid out right-aligned and wrapped onto more lines when they do not fit, with the wider gap
/// before a set-apart answer when it shares a line. Its height follows its width.
final class RevealAnswerFlow: NSView {
    static let spacing: CGFloat = 6
    static let apartSpacing: CGFloat = 16
    static let lineSpacing: CGFloat = 8

    private(set) var buttons: [NSButton] = []
    private var roles: [RevealAnswer.Role] = []
    private var targets: [RevealClosureTarget] = []
    private var laidOutWidth: CGFloat = 0
    private var height: CGFloat = 0

    init(_ answers: [RevealAnswer]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for answer in answers {
            let target = RevealClosureTarget(answer.action)
            let button = NSButton(title: answer.title, target: target, action: #selector(RevealClosureTarget.run(_:)))
            button.bezelStyle = .push
            button.controlSize = .regular
            // Never the default button: Return belongs to the page.
            button.keyEquivalent = ""
            button.toolTip = answer.toolTip
            button.setAccessibilityLabel(answer.accessibilityLabel)
            if let help = answer.accessibilityHelp { button.setAccessibilityHelp(help) }
            button.setAccessibilityUserInputLabels([answer.title])
            button.identifier = NSUserInterfaceItemIdentifier("offstage.reveal.answer.\(answer.id)") // l10n-ok: an identifier
            if let symbol = answer.symbol {
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                button.imagePosition = .imageLeading
            }
            if answer.role == .tinted {
                button.tintProminence = .secondary
                button.bezelColor = .controlAccentColor
            }
            button.sizeToFit()
            addSubview(button)
            buttons.append(button)
            roles.append(answer.role)
            targets.append(target)
        }
        setContentHuggingPriority(.defaultHigh, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") } // l10n-ok: never shown

    override var isFlipped: Bool { true }

    /// The width `answers` take on one line, with their gaps.
    static func naturalWidth(of answers: [RevealAnswer]) -> CGFloat {
        answers.enumerated().reduce(0) { width, element in
            let button = NSButton(title: element.element.title, target: nil, action: nil)
            button.bezelStyle = .push
            let gap: CGFloat = element.offset == 0 ? 0 : (element.element.role == .setApart ? apartSpacing : spacing)
            return width + gap + button.fittingSize.width + (element.element.symbol == nil ? 0 : 20)
        }
    }

    /// Enables or dims every answer (the guard after a card appears).
    func setAwake(_ awake: Bool) {
        for button in buttons { button.isEnabled = awake }
    }

    /// The lines the buttons take at `width`, each a list of button indices.
    func lines(at width: CGFloat) -> [[Int]] {
        var lines: [[Int]] = [[]]
        var used: CGFloat = 0
        for (index, button) in buttons.enumerated() {
            let gap = lines[lines.count - 1].isEmpty ? 0 : (roles[index] == .setApart ? Self.apartSpacing : Self.spacing)
            let needed = button.fittingSize.width
            if !lines[lines.count - 1].isEmpty, used + gap + needed > width {
                lines.append([index])
                used = needed
            } else {
                lines[lines.count - 1].append(index)
                used += gap + needed
            }
        }
        return lines.filter { !$0.isEmpty }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: buttons.isEmpty ? 0 : max(height, lineHeight))
    }

    private var lineHeight: CGFloat { buttons.map { $0.fittingSize.height }.max() ?? 0 }

    override func layout() {
        super.layout()
        let width = bounds.width
        let lines = lines(at: width)
        var y: CGFloat = 0
        for line in lines {
            var x = width
            for index in line.reversed() {
                let button = buttons[index]
                let size = button.fittingSize
                x -= size.width
                button.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
                if index != line.first { x -= roles[index] == .setApart ? Self.apartSpacing : Self.spacing }
            }
            y += lineHeight + Self.lineSpacing
        }
        let newHeight = lines.isEmpty ? 0 : y - Self.lineSpacing
        if abs(newHeight - height) > 0.5 || abs(width - laidOutWidth) > 0.5 {
            height = newHeight
            laidOutWidth = width
            invalidateIntrinsicContentSize()
        }
    }
}

/// One card's view (ofs-0rs). In the sidebar it is a rounded card; in the bar a row with the text at the leading side and
/// the answers at the trailing side, or under the text when the window is narrow. Only standard controls and semantic
/// colors, so Dark Mode, Increase Contrast and Reduce Transparency adapt without custom code.
final class RevealCardView: NSView {
    enum Style: Equatable {
        case sidebar
        case bar(stacked: Bool)
    }

    let content: RevealCardContent
    let style: Style
    let answers: RevealAnswerFlow
    private(set) var hideButton: NSButton?
    private(set) var moreButton: NSButton?
    let eyebrowLabel: RevealWrappingLabel
    private var targets: [RevealClosureTarget] = []

    /// `more`: the bar's link to the session's next question, in the eyebrow.
    init(_ content: RevealCardContent, style: Style, hide: (label: String, action: @MainActor () -> Void)? = nil,
         more: (title: String, label: String, tip: String, action: @MainActor () -> Void)? = nil) {
        self.content = content
        self.style = style
        answers = RevealAnswerFlow(content.answers)
        eyebrowLabel = RevealWrappingLabel("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
        eyebrowLabel.attributedStringValue = Self.eyebrow(content)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(content.groupLabel)
        identifier = NSUserInterfaceItemIdentifier("offstage.reveal.card.\(content.key)") // l10n-ok: an identifier

        let glyph = NSImageView()
        glyph.image = NSImage(systemSymbolName: content.glyph.symbol, accessibilityDescription: content.glyphDescription)
        glyph.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        switch content.glyph {
        case .needsYou: glyph.contentTintColor = .systemOrange
        case .allowed: glyph.contentTintColor = .systemGreen
        default: glyph.contentTintColor = .secondaryLabelColor
        }
        glyph.setAccessibilityElement(content.glyphDescription != nil)
        glyph.setContentHuggingPriority(.required, for: .horizontal)
        // VoiceOver reads a pause where the eye sees the middle dot.
        eyebrowLabel.setAccessibilityLabel(content.eyebrow.replacingOccurrences(of: " \u{00B7} ", with: ", ")) // l10n-ok: punctuation only
        var eyebrowViews: [NSView] = [glyph, eyebrowLabel]
        if let more {
            let target = RevealClosureTarget(more.action)
            targets.append(target)
            let link = NSButton(title: more.title, target: target, action: #selector(RevealClosureTarget.run(_:)))
            link.isBordered = false
            link.controlSize = .small
            link.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            link.contentTintColor = .linkColor
            link.attributedTitle = NSAttributedString(string: more.title, attributes: [
                .foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            ])
            link.toolTip = more.tip
            link.setAccessibilityLabel(more.label)
            link.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            moreButton = link
            eyebrowViews.append(link)
        }
        let eyebrowRow = NSStackView(views: eyebrowViews)
        eyebrowRow.orientation = .horizontal
        eyebrowRow.spacing = 5
        eyebrowRow.alignment = .top

        var textViews: [NSView] = [eyebrowRow]
        if let headline = content.headline {
            textViews.append(RevealWrappingLabel(headline, font: .systemFont(ofSize: 13, weight: .semibold)))
        }
        if let detail = content.detail {
            textViews.append(RevealWrappingLabel(detail, font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
        }
        if let sentence = content.sentence {
            textViews.append(RevealWrappingLabel(sentence, font: .systemFont(ofSize: 12)))
        }
        if let frameLine = content.frameLine {
            textViews.append(Self.frameBox(frameLine))
        }
        let textStack = NSStackView(views: textViews)
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        for view in textViews where view !== eyebrowRow {
            view.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true
        }
        eyebrowRow.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true

        let outer: NSStackView
        switch style {
        case .sidebar, .bar(stacked: true):
            var views: [NSView] = [textStack]
            if !content.answers.isEmpty { views.append(answers) }
            outer = NSStackView(views: views)
            outer.orientation = .vertical
            outer.alignment = .leading
            outer.spacing = 8
            textStack.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
            if !content.answers.isEmpty { answers.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true }
        case .bar(stacked: false):
            var views: [NSView] = [textStack]
            if !content.answers.isEmpty { views.append(answers) }
            outer = NSStackView(views: views)
            outer.orientation = .horizontal
            outer.alignment = .centerY
            outer.spacing = 14
            if !content.answers.isEmpty {
                let natural = answers.buttons.reduce(0) { $0 + $1.fittingSize.width } + CGFloat(answers.buttons.count) * RevealAnswerFlow.apartSpacing
                let width = answers.widthAnchor.constraint(equalToConstant: natural)
                width.priority = .defaultHigh
                width.isActive = true
                answers.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                answers.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            }
        }
        outer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outer)
        let inset: NSEdgeInsets = style == .sidebar ? NSEdgeInsets(top: 8, left: 9, bottom: 9, right: 9)
            : NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
        let trailingInset = inset.right + (content.hideTip == nil ? 0 : 20)
        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: topAnchor, constant: inset.top),
            outer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset.left),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -trailingInset),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset.bottom),
        ])
        if let hideTip = content.hideTip, let hide {
            let target = RevealClosureTarget(hide.action)
            targets.append(target)
            let button = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil) ?? NSImage(),
                                  target: target, action: #selector(RevealClosureTarget.run(_:)))
            button.isBordered = false
            button.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = hideTip
            button.setAccessibilityLabel(hide.label)
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 28), button.heightAnchor.constraint(equalToConstant: 28),
                button.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            ])
            hideButton = button
        }
        if style == .sidebar {
            wantsLayer = true
            layer?.cornerRadius = 10
            layer?.borderWidth = 0.5
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") } // l10n-ok: never shown

    override var wantsUpdateLayer: Bool { style == .sidebar }

    override func updateLayer() {
        guard style == .sidebar else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    /// The eyebrow as shown: 11 point secondary text with its bold run in the label color.
    static func eyebrow(_ content: RevealCardContent) -> NSAttributedString {
        let text = NSMutableAttributedString(string: content.eyebrow, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
        ])
        if let bold = content.eyebrowBold, let range = content.eyebrow.range(of: bold) {
            text.addAttributes([.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor],
                               range: NSRange(range, in: content.eyebrow))
        }
        return text
    }

    /// The frame line in its tinted box with a warning glyph, at 12 points.
    private static func frameBox(_ line: String) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.12).cgColor
        let glyph = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil) ?? NSImage())
        glyph.contentTintColor = .systemOrange
        glyph.setContentHuggingPriority(.required, for: .horizontal)
        let label = RevealWrappingLabel(line, font: .systemFont(ofSize: 12))
        let row = NSStackView(views: [glyph, label])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: box.topAnchor), row.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor), row.trailingAnchor.constraint(equalTo: box.trailingAnchor),
        ])
        return box
    }
}
