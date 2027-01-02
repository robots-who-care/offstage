import AppKit

/// What the question window shows (ofs-gft): one question an agent asks, whole, with what the menu's card has no room
/// for. Made from the question's row and its session's row when the person chooses Show Full Question… or the card's "?".
public struct QuestionWindowContent: Equatable, Sendable {
    public var approvalID: Int
    /// The session that asks, which Show Session shows; nil for a row made without one (tests).
    public var claudeSessionID: String?
    /// The session's title as the menu shows it.
    public var session: String
    /// Whether the agent chose the title (a session's name), so it is the agent's words, not Offstage's.
    public var isNamedByAgent: Bool
    /// The session's project folder, from the home folder (`~/…`); nil when unknown.
    public var folder: String?
    /// The profile's name when a person named it (a folder's own profile is the folder); nil otherwise.
    public var profile: String?
    public var prompt: String
    public var detail: String?
    /// The sentence about the frame that asks, for a question from a frame of another site.
    public var frameLine: String?
    /// The site's address, which the window shows with its lock or "Not Secure"; nil when unknown.
    public var address: URL?
    /// "Answer by 9:59 AM"; nil when the deadline is unknown.
    public var due: String?
    /// The answers, in the card's order (Deny last).
    public var choices: [SessionApprovalRow.Choice]
    /// Whether Show Session can show the session's page.
    public var canReveal: Bool

    public init(approvalID: Int, claudeSessionID: String? = nil, session: String, isNamedByAgent: Bool = false,
                folder: String? = nil, profile: String? = nil, prompt: String, detail: String? = nil, frameLine: String? = nil,
                address: URL? = nil, due: String? = nil, choices: [SessionApprovalRow.Choice] = [.allowForSession, .deny],
                canReveal: Bool = false) {
        self.approvalID = approvalID
        self.claudeSessionID = claudeSessionID
        self.session = session
        self.isNamedByAgent = isNamedByAgent
        self.folder = folder
        self.profile = profile
        self.prompt = prompt
        self.detail = detail
        self.frameLine = frameLine
        self.address = address
        self.due = due
        self.choices = choices.filter { $0 != .deny } + choices.filter { $0 == .deny }
        self.canReveal = canReveal
    }

    /// The content for `approval`, asked by `row`'s session: the folder from the home folder, the deadline as the menu's
    /// times read, the profile when a person named it.
    init(approval: SessionApprovalRow, row: SessionMenuRow, home: String?, locale: Locale, timeZone: TimeZone,
         strings: MenuStrings = MenuStrings()) {
        let folder = row.projectFolder.flatMap { $0.isEmpty ? nil : MenuText.homeRelative($0, home: home) }
        let named: String? = if let logins = row.profileLogins {
            logins.folder == nil ? logins.name : nil
        } else if let profile = row.profile, let folder = row.projectFolder,
                  profile != (folder as NSString).lastPathComponent {
            profile
        } else {
            nil
        }
        self.init(approvalID: approval.id, claudeSessionID: row.claudeSessionID, session: row.title, isNamedByAgent: row.isNamed,
                  folder: folder, profile: named, prompt: approval.prompt, detail: approval.detail, frameLine: approval.frameLine,
                  address: approval.address,
                  due: approval.deadline.map { strings.answerByLine(MenuText.time($0, locale: locale, timeZone: timeZone)) },
                  choices: approval.choices, canReveal: row.canReveal && row.claudeSessionID != nil)
    }
}

/// What the question window's controls do, which the coordinator points at the app.
@MainActor
struct QuestionWindowActions {
    /// The person's answer in the window: the question's id and the choice.
    var answer: @MainActor (Int, SessionApprovalRow.Choice) -> Void = { _, _ in }
    /// The person's Show Session: the session's Claude session id.
    var showSession: @MainActor (String) -> Void = { _ in }
}

/// The question window (ofs-gft): the person's own window, opened only by their click on the card's "?" or Show Full
/// Question…, that shows one question whole, wrapping: the question and its detail, the site's address in the session
/// window's origin style (the lock, or a warning and "Not Secure", the registrable domain semibold), the session's name
/// (in quotes and said to be the agent's words when the agent chose it), its folder or the profile a person named, the
/// frame line for a question from a frame of another site, and when it gives up. Its answers are the card's, in its
/// order, none the default button, Deny set apart, and asleep for `clickGuard` after the window shows or comes forward, so
/// a click meant for what was there before cannot answer. Show Session shows the session's page as the menu's row does.
///
/// Opening it reveals nothing and holds nothing: the agent waits on the question as before, and the menu and the
/// notifications answer it as before. An answer here is sent and the window closes. A question that ends by itself (an
/// answer elsewhere, its time out, its session gone) leaves the window open with its answers off under "This question
/// ended" (`showEnded`). Building it shows nothing; `PersonWindowCoordinator` presents it.
@MainActor
final class QuestionWindowController: NSObject, NSWindowDelegate {
    /// How long the answers stay asleep after the window shows or comes forward.
    static let clickGuard: Duration = .milliseconds(500)

    let window: PersonWindow
    let content: QuestionWindowContent
    /// True once the question ended by itself.
    private(set) var isEnded = false
    /// The views the tests read.
    let promptLabel: NSTextField
    let detailLabel: NSTextField?
    let frameLabel: NSTextField?
    let siteLabel: NSTextField?
    let sessionLabel: NSTextField
    let folderLabel: NSTextField?
    let profileLabel: NSTextField?
    let dueLabel: NSTextField
    let answers: RevealAnswerFlow
    let showSessionButton: NSButton?
    private let strings: MenuStrings
    private let actions: QuestionWindowActions
    private let schedule: @MainActor (Duration, @escaping @MainActor () -> Void) -> Void
    private let onClose: @MainActor () -> Void
    private var showSessionTarget: RevealClosureTarget?
    /// Counts the guards, so a guard that a later one replaced does not wake the answers early.
    private var guardGeneration = 0
    private var isClosing = false
    /// True once the person answered here: the question's end that follows is their answer, not news.
    private var isAnswered = false

    init(content: QuestionWindowContent, strings: MenuStrings = MenuStrings(), actions: QuestionWindowActions,
         schedule: @escaping @MainActor (Duration, @escaping @MainActor () -> Void) -> Void,
         onClose: @escaping @MainActor () -> Void) {
        self.content = content
        self.strings = strings
        self.actions = actions
        self.schedule = schedule
        self.onClose = onClose
        // A name the agent chose is its words inside Offstage's sentence: in quotes, as the session row below shows it.
        let titleName = content.isNamedByAgent ? strings.questionWindowSessionName(content.session) : content.session
        window = PersonWindowLayout.makeWindow(title: strings.questionWindowTitle(session: titleName))
        let width = PersonWindowLayout.contentWidth

        promptLabel = Self.wrapping(content.prompt, font: .preferredFont(forTextStyle: .headline), width: width)
        detailLabel = content.detail.map { Self.wrapping($0, font: .preferredFont(forTextStyle: .body), color: .secondaryLabelColor, width: width) }
        frameLabel = content.frameLine.map {
            Self.wrapping($0, font: .preferredFont(forTextStyle: .callout), color: .secondaryLabelColor, width: width)
        }
        let origin = content.address.map { RevealOrigin(url: $0) }.flatMap { $0.security == .hostless ? nil : $0 }
        siteLabel = origin.map { Self.siteLabel($0, strings: strings) }
        sessionLabel = Self.sessionLabel(content, strings: strings)
        folderLabel = content.folder.map { Self.fact($0, width: width - 80) }
        profileLabel = content.profile.map { Self.fact($0, width: width - 80) }
        dueLabel = Self.wrapping(content.due ?? "", font: .preferredFont(forTextStyle: .callout), color: .secondaryLabelColor, width: width)
        dueLabel.isHidden = content.due == nil

        var answerList: [RevealAnswer] = []
        let relay = QuestionAnswerRelay()
        for choice in content.choices {
            let title = strings.title(choice)
            answerList.append(RevealAnswer(
                id: choice.rawValue, title: title, toolTip: strings.toolTip(choice),
                accessibilityLabel: strings.answerLabel(choice: title, prompt: content.prompt, frameLine: content.frameLine),
                accessibilityHelp: strings.toolTip(choice), role: choice == .deny && answerList.count > 0 ? .setApart : .plain,
                action: { relay.controller?.choose(choice) }))
        }
        answers = RevealAnswerFlow(answerList)
        if content.canReveal, content.claudeSessionID != nil {
            let button = NSButton(title: strings.showSession, target: nil, action: nil)
            button.bezelStyle = .push
            button.keyEquivalent = ""
            button.toolTip = strings.showSessionToolTip
            button.setAccessibilityUserInputLabels([strings.showSession])
            button.identifier = NSUserInterfaceItemIdentifier("offstage.question.showSession") // l10n-ok: an identifier
            showSessionButton = button
        } else {
            showSessionButton = nil
        }
        super.init()
        relay.controller = self
        if let showSessionButton, let session = content.claudeSessionID {
            let target = RevealClosureTarget { [weak self] in self?.actions.showSession(session) }
            showSessionTarget = target
            showSessionButton.target = target
            showSessionButton.action = #selector(RevealClosureTarget.run(_:))
        }
        window.delegate = self
        install(width: width)
        armGuard()
    }

    // MARK: Layout

    private func install(width: CGFloat) {
        var rows: [NSView] = [promptLabel]
        if let detailLabel { rows.append(detailLabel) }
        if let frameLabel { rows.append(frameLabel) }
        rows.append(PersonWindowLayout.separator())
        var facts: [(String, NSView)] = []
        if let siteLabel { facts.append((strings.questionWindowSite, siteLabel)) }
        facts.append((strings.questionWindowSession, sessionLabel))
        if let folderLabel { facts.append((strings.questionWindowFolder, folderLabel)) }
        if let profileLabel { facts.append((strings.questionWindowProfile, profileLabel)) }
        let grid = NSGridView(views: facts.map { name, view in
            let label = NSTextField(labelWithString: name)
            label.textColor = .secondaryLabelColor
            label.alignment = .right
            // The value's own VoiceOver label names the fact.
            label.setAccessibilityElement(false)
            return [label, view]
        })
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 6
        grid.columnSpacing = 8
        rows.append(grid)
        rows.append(dueLabel)
        answers.widthAnchor.constraint(equalToConstant: width).isActive = true
        rows.append(answers)
        if let showSessionButton { rows.append(PersonWindowLayout.buttonRow([showSessionButton])) }
        PersonWindowLayout.install(rows, in: window)
        answers.layoutSubtreeIfNeeded()
        if let contentView = window.contentView { window.setContentSize(contentView.fittingSize) }
    }

    private static func wrapping(_ text: String, font: NSFont, color: NSColor = .labelColor, width: CGFloat) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = font
        field.textColor = color
        field.preferredMaxLayoutWidth = width
        field.isSelectable = true
        return field
    }

    /// A fact's value: one line, cut in the middle when it is too long, the whole of it in the tooltip.
    private static func fact(_ text: String, width: CGFloat) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = text
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
        return field
    }

    /// The widest the site's line is.
    static let siteWidth = PersonWindowLayout.contentWidth - 80

    /// The site as the session window's origin field shows it: the lock in gray, or the warning and "Not Secure" in red;
    /// the subdomain labels gray, the registrable domain semibold, the port gray. One line within `width`: as the origin
    /// field does (`RevealOrigin.fittingLabels`), the fewest subdomain labels are dropped from the left behind an ellipsis,
    /// so the glyph, "Not Secure", the registrable domain and the port always show. The whole address is in the tooltip.
    static func siteText(_ origin: RevealOrigin, strings: MenuStrings, width: CGFloat = siteWidth) -> NSAttributedString {
        let fitted = RevealOrigin.fittingLabels(origin.subdomainLabels, width: width) { labels, elided in
            ceil(siteText(origin, strings: strings, labels: labels, elided: elided).size().width)
        }
        return siteText(origin, strings: strings, labels: fitted.labels, elided: fitted.elided)
    }

    /// `siteText` with the subdomain labels `labels`, led by an ellipsis when `elided`.
    private static func siteText(_ origin: RevealOrigin, strings: MenuStrings, labels: [String], elided: Bool) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 13)
        // Past `width` only when the registrable domain alone is wider: cut in the middle then, keeping the glyph in front.
        let line = NSMutableParagraphStyle()
        line.lineBreakMode = .byTruncatingMiddle
        let gray: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: line]
        let result = NSMutableAttributedString()
        let secure = origin.security == .secure
        let glyph = NSImage(systemSymbolName: secure ? "lock.fill" : "exclamationmark.triangle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)
                .applying(.init(paletteColors: [secure ? .secondaryLabelColor : .systemRed])))
        if let glyph {
            let attachment = NSTextAttachment()
            attachment.image = glyph
            result.append(NSAttributedString(attachment: attachment))
            result.append(NSAttributedString(string: " ", attributes: gray)) // l10n-ok: the gap after the glyph
        }
        if !secure {
            result.append(NSAttributedString(string: strings.questionWindowNotSecure + " ", attributes: [ // l10n-ok: the gap before the host
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.systemRed, .paragraphStyle: line,
            ]))
        }
        if elided || !labels.isEmpty {
            result.append(NSAttributedString(string: (elided ? "\u{2026}" : "") + labels.map { $0 + "." }.joined(), attributes: gray))
        }
        result.append(NSAttributedString(string: origin.site ?? "", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor, .paragraphStyle: line,
        ]))
        if let port = origin.port { result.append(NSAttributedString(string: port, attributes: gray)) }
        return result
    }

    private static func siteLabel(_ origin: RevealOrigin, strings: MenuStrings) -> NSTextField {
        let field = NSTextField(labelWithAttributedString: siteText(origin, strings: strings))
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = origin.fullAddress
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.widthAnchor.constraint(lessThanOrEqualToConstant: siteWidth).isActive = true
        field.setAccessibilityLabel(strings.questionWindowSiteLabel(origin.host + (origin.port ?? ""), secure: origin.security == .secure))
        return field
    }

    /// The session's name, in quotes with a gray "named by the agent" when the agent chose it.
    private static func sessionLabel(_ content: QuestionWindowContent, strings: MenuStrings) -> NSTextField {
        let text = NSMutableAttributedString()
        let font = NSFont.systemFont(ofSize: 13)
        if content.isNamedByAgent {
            let note = strings.questionWindowNamedByAgent
            let line = strings.questionWindowSessionAndNote(strings.questionWindowSessionName(content.session), note: note)
            text.append(NSAttributedString(string: line, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            let range = (line as NSString).range(of: note, options: .backwards)
            if range.location != NSNotFound { text.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: range) }
        } else {
            text.append(NSAttributedString(string: content.session, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        }
        let field = NSTextField(labelWithAttributedString: text)
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = content.session
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.widthAnchor.constraint(lessThanOrEqualToConstant: PersonWindowLayout.contentWidth - 80).isActive = true
        field.setAccessibilityLabel(content.isNamedByAgent ? strings.questionWindowSessionLabel(content.session)
                                                           : strings.phrases(strings.questionWindowSession, content.session))
        return field
    }

    // MARK: The answers

    /// Puts the answers to sleep for `clickGuard`, then wakes them unless the question ended meanwhile. Run when the
    /// window is made and each time it comes forward again.
    func armGuard() {
        guardGeneration += 1
        let generation = guardGeneration
        answers.setAwake(false)
        schedule(Self.clickGuard) { [weak self] in
            guard let self, self.guardGeneration == generation, !self.isEnded else { return }
            self.answers.setAwake(true)
        }
    }

    /// Whether the answers take a click now.
    var answersAreAwake: Bool { answers.buttons.first?.isEnabled ?? false }

    /// The person chose `choice`: it is sent, and the window closes.
    func choose(_ choice: SessionApprovalRow.Choice) {
        guard !isEnded, !isClosing, !isAnswered, answersAreAwake else { return }
        isAnswered = true
        answers.setAwake(false)
        actions.answer(content.approvalID, choice)
        close()
    }

    /// The question ended by itself: the answers turn off for good, and the line under the facts says so.
    func showEnded() {
        guard !isEnded, !isAnswered else { return }
        isEnded = true
        guardGeneration += 1
        answers.setAwake(false)
        let note = strings.questionEnded
        let text = NSMutableAttributedString(string: note, attributes: [
            .font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.labelColor,
        ])
        text.append(NSAttributedString(string: "\n" + strings.questionWindowEndedDetail, attributes: [
            .font: NSFont.preferredFont(forTextStyle: .callout), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        dueLabel.attributedStringValue = text
        dueLabel.isHidden = false
        dueLabel.setAccessibilityLabel(strings.phrases(note, strings.questionWindowEndedDetail))
        if let contentView = window.contentView { window.setContentSize(contentView.fittingSize) }
        if window.isVisible {
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: note, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    /// Closes the window, which tells the coordinator once.
    func close() {
        guard !isClosing else { return }
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !isClosing else { return }
        isClosing = true
        onClose()
    }
}

/// Carries a click on an answer to the window's controller, which does not exist yet when its answers are made.
@MainActor
private final class QuestionAnswerRelay {
    weak var controller: QuestionWindowController?
}
