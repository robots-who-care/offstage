import AppKit

/// Whether the status menu's card draws as a card or as plain rows (ofs-l9d). The card is built from real menu items
/// either way; `cards` gives its text item and each answer item a view that only draws (a white card, hairlines, the
/// selection fill on the highlighted answer), and `plain` leaves the answers as standard rows under a text block without
/// the card. The plain rows are the fallback should a view item not take Return while highlighted, or a notification's
/// highlight not survive a still pointer. The app's `menuCardDrawing` default set to `plain` turns the drawing off; it is
/// read each time the menu is built or opens. While VoiceOver, Switch Control, Voice Control or Full Keyboard Access is
/// on, the menu is plain whatever the default says, so each answer is a standard item that they read and press through
/// AppKit's own element. The default set to `cards-always` keeps the card under Switch Control, Voice Control and Full
/// Keyboard Access (not under VoiceOver), so a person can check that their presses reach an answer drawn by a view.
public enum MenuCardDrawing: String, Sendable, CaseIterable {
    case cards
    case plain

    /// The app's default that picks the drawing.
    public static let defaultsKey = "menuCardDrawing"
    /// The default's value that keeps the card drawn while Switch Control, Voice Control or Full Keyboard Access is on.
    public static let cardsAlways = "cards-always"

    /// The drawing the default names: `plain` when it says so, `cards` when it is unset or says anything else.
    public static func chosen(by lookup: (String) -> Any?) -> MenuCardDrawing {
        (lookup(defaultsKey) as? String).flatMap(MenuCardDrawing.init(rawValue:)) ?? .cards
    }

    /// Whether the default asks for the card even while Switch Control, Voice Control or Full Keyboard Access is on.
    public static func keepsCardsForAssistiveTechnology(by lookup: (String) -> Any?) -> Bool {
        (lookup(defaultsKey) as? String) == cardsAlways
    }
}

/// Whether the pointer has moved since the status menu opened, or since the person's answer last swapped the card
/// (ofs-g0q, ofs-l9d, ofs-ly1). A click on an answer view is ignored until it has: a notification's click opens the menu
/// where the pointer already is, and a second click there must not answer a question the person has not read; after an
/// answer the next card comes to lie under the same resting pointer, so the guard is armed again (`rearm`). Keys, and a
/// press through the item's accessibility element, act at once on the first opening (after a swap `MenuAnswerGate` holds
/// them); this is for the mouse only. In the plain drawing the answers are standard rows, which a view cannot guard;
/// there the text block above them, as tall as the card's, keeps them 130 points or more below the menu's top, away from
/// where the notification's click left the pointer. Before any opening, and after the menu closes, clicks are allowed (a
/// view outside a menu, the tests).
@MainActor
final class MenuPointerGuard {
    /// How far, in points, the pointer may drift and still count as not moved.
    nonisolated static let tolerance: CGFloat = 4

    private let pointer: () -> CGPoint
    /// Where the pointer was when the menu opened; nil while the menu is closed.
    private(set) var origin: CGPoint?
    private(set) var hasMoved = true

    init(pointer: @escaping () -> CGPoint = { NSEvent.mouseLocation }) {
        self.pointer = pointer
    }

    /// The menu opened: the pointer's place now is where it has to move from.
    func menuOpened() {
        origin = pointer()
        hasMoved = false
    }

    func menuClosed() {
        origin = nil
        hasMoved = true
    }

    /// The person's answer swapped what lies under the pointer (ofs-ly1): the pointer's place now is where it has to move
    /// from again. Nothing changes while no opening is followed.
    func rearm() {
        guard origin != nil else { return }
        origin = pointer()
        hasMoved = false
    }

    /// Looks at the pointer now; once it has moved past the tolerance, it counts as moved until the menu closes.
    func sample() {
        guard !hasMoved, let origin else { return }
        if Self.distance(pointer(), origin) > Self.tolerance { hasMoved = true }
    }

    /// Whether a click counts: the pointer has moved since the menu opened, or no opening is being followed.
    func allowsClick() -> Bool {
        sample()
        return hasMoved
    }

    nonisolated static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }
}

/// The card's geometry and colors, shared by its views (ofs-l9d). Semantic colors only, so Dark Mode and Increase
/// Contrast follow the system; the card is opaque, so Reduce Transparency changes nothing; nothing animates but the swap
/// after the person's answer (`CardTransition`, ofs-ly1). A highlighted
/// answer is filled with the system's selection color and its text drawn in the selected menu item's text color, as the
/// standard rows beneath the card are.
@MainActor
enum StatusMenuCard {
    /// The menu's width, set on the menu and on every card view.
    static let menuWidth: CGFloat = 400
    /// The card's inset from the menu's edges, and its corner radius.
    static let sideInset: CGFloat = 10
    static let cornerRadius: CGFloat = 10
    /// The padding of the card's text.
    static let textInset: CGFloat = 12
    /// The text block's inset from the menu's edges in the plain drawing, where there is no card: a standard row's.
    static let plainTextInset: CGFloat = 14
    /// The least height of the card's text block, in either drawing: with the section header above it, the first answer
    /// starts at least 130 points below the top of the menu, so nothing that acts sits where a notification's click left
    /// the pointer.
    static let minimumTextHeight: CGFloat = 108
    /// The space the menu gives its first item and a section header, for the 130-point check.
    static let menuTopPadding: CGFloat = 5
    static let sectionHeaderHeight: CGFloat = 20
    /// An answer row's height, the gap (with its hairline) before Deny, and the space after the last answer.
    static let answerHeight: CGFloat = 26
    static let denyGap: CGFloat = 9
    static let answersTopPadding: CGFloat = 4
    static let answersBottomPadding: CGFloat = 5
    static let cardBottomMargin: CGFloat = 4
    static let cardTopMargin: CGFloat = 4

    static var increasesContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    static var cardColor: NSColor { .controlBackgroundColor }
    static var edgeColor: NSColor { increasesContrast ? .secondaryLabelColor : .separatorColor }
    static var edgeWidth: CGFloat { increasesContrast ? 1 : 0.5 }
    static var hairlineColor: NSColor { increasesContrast ? .secondaryLabelColor : .separatorColor }
    static var secondaryText: NSColor { .secondaryLabelColor }
    static var warningColor: NSColor { .systemOrange }
    /// A highlighted answer's fill and its text and icon: the system's, as a standard row's highlight.
    static var selectionColor: NSColor { .selectedContentBackgroundColor }
    static var selectedTextColor: NSColor { .selectedMenuItemTextColor }

    static var promptFont: NSFont { .systemFont(ofSize: 13, weight: .semibold) }
    static var bodyFont: NSFont { .systemFont(ofSize: 13) }
    static var smallFont: NSFont { .systemFont(ofSize: 11) }
    static var smallBoldFont: NSFont { .systemFont(ofSize: 11, weight: .semibold) }

    /// The card's outline for a slice of it: a rounded rectangle whose top and bottom reach past `bounds` where the card
    /// goes on, so each view draws only its own part and the slices join into one card.
    static func cardPath(in bounds: NSRect, isTop: Bool, isBottom: Bool) -> NSBezierPath {
        let overhang: CGFloat = 30
        let top = isTop ? bounds.minY + cardTopMargin : bounds.minY - overhang
        let bottom = isBottom ? bounds.maxY - cardBottomMargin : bounds.maxY + overhang
        let rect = NSRect(x: bounds.minX + sideInset, y: top, width: bounds.width - 2 * sideInset, height: bottom - top)
        return NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
    }

    /// Fills and outlines a slice of the card.
    static func drawCard(in bounds: NSRect, isTop: Bool, isBottom: Bool) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: bounds).setClip()
        let path = cardPath(in: bounds, isTop: isTop, isBottom: isBottom)
        cardColor.setFill()
        path.fill()
        edgeColor.setStroke()
        path.lineWidth = edgeWidth
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A one-point line across the card at `y`, inset by `inset` from the card's edges.
    static func drawHairline(in bounds: NSRect, y: CGFloat, inset: CGFloat = 0) {
        hairlineColor.setFill()
        let height: CGFloat = increasesContrast ? 1 : 0.5
        NSRect(x: bounds.minX + sideInset + inset, y: y, width: bounds.width - 2 * (sideInset + inset), height: height).fill()
    }

    /// The symbol `name` at `pointSize` in `color`, for drawing; nil when the system has no such symbol.
    static func symbol(_ name: String, pointSize: CGFloat, color: NSColor) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .medium).applying(.init(paletteColors: [color])))
    }

    /// How tall `text` is in `font`, wrapped to `width`.
    static func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        ceil(text.boundingRect(with: NSSize(width: width, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
    }

    static func paragraph() -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        return style
    }
}

/// The card's text block (ofs-l9d): the view of one disabled menu item whose title names the session and the question
/// and whose subtitle is when it gives up and its detail, so the fallback window, VoiceOver and the tests read the same
/// words. It draws the eyebrow (a warning icon, the session's title cut in the middle to one line, and when the question
/// gives up), the question and its detail, wrapping; in the card drawing also the top of the card, in the plain drawing no
/// card at all. It is not an accessibility element of its own: the item is the one element, with its own label. The item
/// is disabled, so the menu never highlights it and the arrow keys pass it, and a click on its text does nothing. A
/// question that ends while the menu is open keeps its place: `showEnded` dims the text and puts a note in the eyebrow.
///
/// **Its height hugs its text (ofs-3e4).** The card drawing is as tall as the eyebrow, the wrapped question and details
/// and fixed insets (`fixedHeight`), nothing more. A question takes at most `promptLineLimit` lines and each detail
/// `detailLineLimit`; past that a detail's last line is cut at its end, and the question is cut so that the site it names
/// stays whole (`fittedPrompt`): the words before the site lose their middle, so a long login title never pushes the
/// origin's registrable domain and port off the card. Either cut sets `isCut`, and the "?" button in the card's top trailing
/// corner (`fullQuestionButton`, ofs-gft) chooses the card's Show Full Question… item, which opens the whole question in
/// a window. The button is for the pointer only (the item is the keyboard's and VoiceOver's way) and takes no click until
/// the pointer has moved since the menu opened or the last swap, as the icon row's buttons. The plain drawing, and a card
/// whose answers start as standard rows when a notification's click opened the menu, keep at least
/// `StatusMenuCard.minimumTextHeight`, so the first answer, which no pointer guard covers there, starts 130 points or more
/// below the menu's top, where a second click on the notification cannot reach it. A handoff's lines are not limited.
@MainActor
final class QuestionCardTextView: NSView, CardTransitionDrawing {
    struct Content: Equatable {
        /// The session's title.
        var session: String
        /// "answer by 9:59 AM", "take over by 10:12 AM", or nil when the deadline is unknown.
        var due: String?
        var prompt: String
        /// The lines beneath the question, each its own paragraph.
        var details: [String]
        /// The host of the site the question is about (a login's frame, a passkey's site), which a cut of the question
        /// never takes; nil when unknown.
        var site: String? = nil
    }

    /// The most lines the question, and each of its details, take on the card before the rest is cut.
    static let promptLineLimit = 3
    static let detailLineLimit = 3

    let content: Content
    /// Whether the text sits on the card (`cards`) or alone, as a standard row's text does (`plain`).
    let drawing: MenuCardDrawing
    /// How the eyebrow puts the session's name and the deadline side by side, in the menu's language.
    let strings: MenuStrings
    /// Whether the question and its details are held to their line limits (a question), or wrap whole (a handoff).
    let limitsLines: Bool
    /// Whether the question or a detail was cut at its line limit: the card then shows the "?" button and the Show Full
    /// Question… item.
    let isCut: Bool
    /// The session's title as the eyebrow shows it, cut in the middle to keep the eyebrow to one line.
    let shownSession: String
    /// The question as the card shows it: whole, or cut to its lines with the site it names kept (`fittedPrompt`).
    let shownPrompt: String
    /// The heights of the eyebrow's line, of the question and of each detail as drawn (cut at their limits).
    let eyebrowHeight: CGFloat
    let promptHeight: CGFloat
    let detailHeights: [CGFloat]
    /// The note that replaced the eyebrow's deadline once the question ended ("This question ended"), nil while it waits.
    private(set) var endedNote: String?
    /// Where the content draws during a swap (ofs-ly1); the "?" button hides while it moves.
    var transition = CardTransition.identity {
        didSet {
            guard transition != oldValue else { return }
            needsDisplay = true
            fullQuestionButton?.isHidden = transition != .identity
        }
    }
    /// Whether the card's outline closes under the text: its answers show as standard rows (the keys, ofs-a69), so no
    /// answer view closes it. The height stays as it is.
    var closesCard = false {
        didSet { if closesCard != oldValue { needsDisplay = true } }
    }
    /// The "?" button while the text is cut (ofs-gft); nil otherwise.
    private(set) var fullQuestionButton: NSButton?
    /// The card's Show Full Question… item, whose action the "?" button sends.
    weak var fullQuestionItem: NSMenuItem?
    /// Told whether the pointer has moved since the menu opened or the last swap; nil allows every click.
    weak var pointerGuard: MenuPointerGuard?
    /// How many clicks on the "?" button were ignored, for the tests.
    private(set) var ignoredClicks = 0
    private var textWidth: CGFloat { StatusMenuCard.menuWidth - 2 * Self.leftInset(drawing) }
    private static let eyebrowIconSize: CGFloat = 13
    private static let topPadding: CGFloat = 8
    private static let bottomPadding: CGFloat = 9
    /// The "?" button's size, and the room the eyebrow leaves for it.
    static let fullQuestionButtonSize: CGFloat = 18
    private static let fullQuestionRoom: CGFloat = 22

    /// - Parameter minimumHeight: the least height; nil takes the drawing's (at least `minimumTextHeight` plain, none on
    ///   the card).
    init(content: Content, drawing: MenuCardDrawing = .cards, strings: MenuStrings = MenuStrings(), limitsLines: Bool = true,
         minimumHeight: CGFloat? = nil) {
        self.content = content
        self.drawing = drawing
        self.strings = strings
        self.limitsLines = limitsLines
        let width = StatusMenuCard.menuWidth - 2 * Self.leftInset(drawing)
        let shown = limitsLines ? Self.fittedPrompt(content.prompt, site: content.site, width: width) : content.prompt
        shownPrompt = shown
        let prompt = Self.measured(Self.prompt(shown, ended: false), width: width, limit: limitsLines ? Self.promptLineLimit : nil)
        let details = Self.details(content, ended: false).map {
            Self.measured($0, width: width, limit: limitsLines ? Self.detailLineLimit : nil)
        }
        isCut = shown != content.prompt || prompt.cut || details.contains { $0.cut }
        promptHeight = prompt.height
        detailHeights = details.map(\.height)
        let eyebrowWidth = width - Self.eyebrowIconSize - 5 - (isCut ? Self.fullQuestionRoom : 0)
        let session = MenuText.fitted(content.session) { candidate in
            Self.eyebrow(content, endedNote: nil, strings: strings, session: candidate).size().width <= eyebrowWidth
        }
        shownSession = session
        eyebrowHeight = max(StatusMenuCard.height(of: Self.eyebrow(content, endedNote: nil, strings: strings, session: session),
                                                  width: 100_000), 15)
        super.init(frame: .zero)
        let natural = Self.fixedHeight(drawing: drawing, details: content.details.count) + eyebrowHeight + promptHeight
            + detailHeights.reduce(0, +)
        let least = minimumHeight ?? (drawing == .plain ? StatusMenuCard.minimumTextHeight : 0)
        setFrameSize(NSSize(width: StatusMenuCard.menuWidth, height: max(ceil(natural), least)))
        autoresizingMask = [.width]
        setAccessibilityElement(false)
        if isCut { addFullQuestionButton() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used") // l10n-ok: never shown
    }

    override var isFlipped: Bool { true }

    /// The height the card's text block has besides its text: the card's top margin (card drawing), the padding above and
    /// below, the gap under the eyebrow and 2 points above each detail.
    static func fixedHeight(drawing: MenuCardDrawing, details: Int) -> CGFloat {
        (drawing == .cards ? StatusMenuCard.cardTopMargin : 0) + topPadding + 4 + bottomPadding + 2 * CGFloat(details)
    }

    /// The height of `text` wrapped to `width`, held to `limit` lines, and whether it was cut to fit them.
    static func measured(_ text: NSAttributedString, width: CGFloat, limit: Int?) -> (height: CGFloat, cut: Bool) {
        let full = StatusMenuCard.height(of: text, width: width)
        guard let limit, text.length > 0 else { return (full, false) }
        let most = linesHeight(limit, attributes: text.attributes(at: 0, effectiveRange: nil), width: width)
        return full > most + 0.5 ? (most, true) : (full, false)
    }

    /// The height of `lines` lines of text with `attributes`.
    private static func linesHeight(_ lines: Int, attributes: [NSAttributedString.Key: Any], width: CGFloat) -> CGFloat {
        let sample = NSAttributedString(string: Array(repeating: "X", count: lines).joined(separator: "\n"), // l10n-ok: a measuring sample
                                        attributes: attributes)
        return StatusMenuCard.height(of: sample, width: width)
    }

    /// `prompt` as the card shows it in `promptLineLimit` lines of `width`: whole when it fits. Past that, the site it
    /// names is never cut: the word that holds the last mention of `site` (with the scheme, the port and the question mark
    /// around it) and the words after it stay whole, and the words before it are cut in the middle, so a long login title
    /// loses its middle and the origin stays (`Use the login "Shared Ope…(ADMIN)" on https://host.example.com:8443?`).
    /// When the site's word and the words after it take more than the lines alone, the site's word loses its front,
    /// so its end (the registrable domain and the port) stays. With no site known, or none named, the question is cut in
    /// the middle, which keeps its end too.
    static func fittedPrompt(_ prompt: String, site: String?, width: CGFloat) -> String {
        let most = linesHeight(promptLineLimit, attributes: [.font: StatusMenuCard.promptFont, .paragraphStyle: StatusMenuCard.paragraph()],
                               width: width)
        let fits = { (text: String) in StatusMenuCard.height(of: Self.prompt(text, ended: false), width: width) <= most + 0.5 }
        guard !fits(prompt) else { return prompt }
        guard let word = siteWordRange(in: prompt, site: site) else { return MenuText.fitted(prompt, fits: fits) }
        let head = String(prompt[..<word.lowerBound]), kept = String(prompt[word]), tail = String(prompt[word.upperBound...])
        if !head.isEmpty {
            let cut = MenuText.fitted(head, fits: { fits($0 + kept + tail) })
            if fits(cut + kept + tail) { return cut + kept + tail }
        }
        let ellipsis = "\u{2026}"
        guard fits(ellipsis + tail) else { return MenuText.fitted(prompt, cut: .end, fits: fits) }
        // The longest end of the site's word that fits with the words after it: the width grows with the characters kept.
        var low = 0, high = kept.count
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(ellipsis + String(kept.suffix(middle)) + tail) { low = middle } else { high = middle - 1 }
        }
        return ellipsis + String(kept.suffix(low)) + tail
    }

    /// The range of the word (between white space) that holds the last mention of `site` in `prompt`, matched without
    /// case; nil without a site or a mention.
    static func siteWordRange(in prompt: String, site: String?) -> Range<String.Index>? {
        guard let site, !site.isEmpty, let found = prompt.range(of: site, options: [.caseInsensitive, .backwards]) else { return nil }
        var lower = found.lowerBound, upper = found.upperBound
        while lower > prompt.startIndex, !prompt[prompt.index(before: lower)].isWhitespace { lower = prompt.index(before: lower) }
        while upper < prompt.endIndex, !prompt[upper].isWhitespace { upper = prompt.index(after: upper) }
        return lower..<upper
    }

    /// The question ended while the menu was open: the text stays where it is, dimmed, under `note`.
    func showEnded(_ note: String) {
        endedNote = note
        needsDisplay = true
    }

    private static func leftInset(_ drawing: MenuCardDrawing) -> CGFloat {
        drawing == .cards ? StatusMenuCard.sideInset + StatusMenuCard.textInset : StatusMenuCard.plainTextInset
    }

    /// The eyebrow: the session's name (`session`, else the content's) in bold and when the question gives up, side by side
    /// as the language puts them (`MenuStrings.join`); once it ended, the note in bold and the name.
    static func eyebrow(_ content: Content, endedNote: String?, strings: MenuStrings, session: String? = nil) -> NSAttributedString {
        let session = session ?? content.session
        let secondary: [NSAttributedString.Key: Any] = [.font: StatusMenuCard.smallFont, .foregroundColor: StatusMenuCard.secondaryText]
        let bold: [NSAttributedString.Key: Any] = [.font: StatusMenuCard.smallBoldFont, .foregroundColor: StatusMenuCard.secondaryText]
        let (text, emphasis): (String, String) = if let endedNote {
            (strings.join(endedNote, session), endedNote)
        } else if let due = content.due {
            (strings.join(session, due), session)
        } else {
            (session, session)
        }
        let line = NSMutableAttributedString(string: text, attributes: secondary)
        let range = (text as NSString).range(of: emphasis)
        if range.location != NSNotFound { line.setAttributes(bold, range: range) }
        line.addAttribute(.paragraphStyle, value: StatusMenuCard.paragraph(), range: NSRange(location: 0, length: line.length))
        return line
    }

    private static func prompt(_ text: String, ended: Bool) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: StatusMenuCard.promptFont, .foregroundColor: ended ? NSColor.tertiaryLabelColor : NSColor.labelColor,
            .paragraphStyle: StatusMenuCard.paragraph(),
        ])
    }

    private static func details(_ content: Content, ended: Bool) -> [NSAttributedString] {
        content.details.map {
            NSAttributedString(string: $0, attributes: [
                .font: StatusMenuCard.smallFont, .foregroundColor: ended ? NSColor.tertiaryLabelColor : StatusMenuCard.secondaryText,
                .paragraphStyle: StatusMenuCard.paragraph(),
            ])
        }
    }

    // MARK: The "?" button (ofs-gft)

    /// The "?" in the card's top trailing corner: a borderless symbol button in the secondary label color, with its
    /// tooltip. It is not an accessibility element: the Show Full Question… item is VoiceOver's and the keyboard's way.
    private func addFullQuestionButton() {
        let size = Self.fullQuestionButtonSize
        let button = NSButton(frame: NSRect(x: bounds.maxX - Self.leftInset(drawing) - size + 3,
                                            y: (drawing == .cards ? StatusMenuCard.cardTopMargin : 0) + Self.topPadding - 2,
                                            width: size, height: size))
        button.image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.title = ""
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = strings.fullQuestionToolTip
        button.target = self
        button.action = #selector(chooseFullQuestion(_:))
        button.autoresizingMask = [.minXMargin]
        button.setAccessibilityElement(false)
        addSubview(button)
        fullQuestionButton = button
    }

    /// A click on the "?" button: ignored until the pointer has moved since the menu opened or the last swap, else as
    /// `showFullQuestion()`. (Not `perform(_:)`; see `MenuItemAction`.)
    @objc(chooseFullQuestion:) func chooseFullQuestion(_ sender: NSButton) {
        guard pointerGuard?.allowsClick() ?? true else {
            ignoredClicks += 1
            return
        }
        showFullQuestion()
    }

    /// Chooses the card's Show Full Question… item: ends the menu's tracking, then sends the item's action once the
    /// tracking loop has ended (the run loop's next turn in its default or modal mode), as choosing the item does, so the
    /// menu is gone before the window shows. Outside a menu it sends the action at once.
    func showFullQuestion() {
        guard let item = fullQuestionItem, item.action != nil else { return }
        guard let menu = enclosingMenuItem?.menu else {
            MenuItemAction(item: item).sendItemAction(self)
            return
        }
        menu.cancelTracking()
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated { self.sendFullQuestionAction() }
        }
    }

    private func sendFullQuestionAction() {
        guard let item = fullQuestionItem else { return }
        MenuItemAction(item: item).sendItemAction(self)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        transition.apply(drawContent)
    }

    private func drawContent() {
        let ended = endedNote != nil
        if drawing == .cards { StatusMenuCard.drawCard(in: bounds, isTop: true, isBottom: closesCard) }
        let left = bounds.minX + Self.leftInset(drawing)
        var y = bounds.minY + (drawing == .cards ? StatusMenuCard.cardTopMargin : 0) + Self.topPadding
        let iconSize = Self.eyebrowIconSize
        StatusMenuCard.symbol(ended ? "xmark.circle" : "exclamationmark.circle", pointSize: 11,
                              color: ended ? .tertiaryLabelColor : StatusMenuCard.warningColor)?
            .draw(in: NSRect(x: left, y: y + 1, width: iconSize, height: iconSize))
        let eyebrowWidth = textWidth - iconSize - 5 - (isCut ? Self.fullQuestionRoom : 0)
        // One line, as tall as it was while the question waited, so nothing beneath it moves once it ends.
        Self.eyebrow(content, endedNote: endedNote, strings: strings, session: shownSession).draw(
            with: NSRect(x: left + iconSize + 5, y: y, width: eyebrowWidth, height: eyebrowHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
        y += eyebrowHeight + 4
        // Held to its lines: the question was cut to fit them (`fittedPrompt`); a detail's last visible line ends with an
        // ellipsis when the text goes on.
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        Self.prompt(shownPrompt, ended: ended).draw(with: NSRect(x: left, y: y, width: textWidth, height: promptHeight), options: options)
        y += promptHeight
        for (detail, height) in zip(Self.details(content, ended: ended), detailHeights) {
            y += 2
            detail.draw(with: NSRect(x: left, y: y, width: textWidth, height: height), options: options)
            y += height
        }
    }

    // A click on the text does nothing, and the menu stays open.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
}

/// The card's frame line (ofs-l9d): the view of one disabled menu item, the sentence saying that a frame embedded in
/// another site asked. It draws a pale warning panel inside the card with a triangle and the sentence, wrapping, never cut.
/// It is not an accessibility element of its own.
@MainActor
final class QuestionCardFrameView: NSView, CardTransitionDrawing {
    let text: String
    var transition = CardTransition.identity {
        didSet { if transition != oldValue { needsDisplay = true } }
    }
    private let line: NSAttributedString
    private static let panelInset: CGFloat = 8
    private static let iconSize: CGFloat = 12

    private var lineWidth: CGFloat {
        StatusMenuCard.menuWidth - 2 * (StatusMenuCard.sideInset + StatusMenuCard.textInset + Self.panelInset) - Self.iconSize - 6
    }

    init(text: String) {
        self.text = text
        line = NSAttributedString(string: text, attributes: [
            .font: StatusMenuCard.smallFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: StatusMenuCard.paragraph(),
        ])
        super.init(frame: .zero)
        let height = StatusMenuCard.height(of: line, width: lineWidth) + 10 + 8
        setFrameSize(NSSize(width: StatusMenuCard.menuWidth, height: max(ceil(height), 28)))
        autoresizingMask = [.width]
        // The item is the one accessibility element, with its own label.
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used") // l10n-ok: never shown
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        transition.apply(drawContent)
    }

    private func drawContent() {
        StatusMenuCard.drawCard(in: bounds, isTop: false, isBottom: false)
        let panel = NSRect(x: bounds.minX + StatusMenuCard.sideInset + StatusMenuCard.textInset, y: bounds.minY,
                           width: bounds.width - 2 * (StatusMenuCard.sideInset + StatusMenuCard.textInset), height: bounds.height - 8)
        let path = NSBezierPath(roundedRect: panel, xRadius: 6, yRadius: 6)
        StatusMenuCard.warningColor.withAlphaComponent(0.12).setFill()
        path.fill()
        if StatusMenuCard.increasesContrast {
            StatusMenuCard.edgeColor.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        let x = panel.minX + Self.panelInset
        StatusMenuCard.symbol("exclamationmark.triangle", pointSize: 10, color: StatusMenuCard.warningColor)?
            .draw(in: NSRect(x: x, y: panel.minY + 6, width: Self.iconSize, height: Self.iconSize))
        let height = StatusMenuCard.height(of: line, width: lineWidth)
        line.draw(with: NSRect(x: x + Self.iconSize + 6, y: panel.minY + 5, width: lineWidth, height: height),
                  options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
}

/// One answer of the card (ofs-l9d), or of a question in a session's submenu (ofs-ly1): the view of a real menu item
/// (title, image, identifier, VoiceOver label, tooltip, action). On the card (`Style.card`) it draws its slice of the card:
/// the first answer draws the hairline under the text block, Deny a hairline in the gap before it, the last closes the
/// card. In a submenu (`Style.row`) it draws a standard row's look without a card. Either way it draws, only while the
/// menu highlights the item, the system's selection fill behind the answer. The view is not an accessibility element: the
/// item is the one element, so Switch Control scans it once, Voice Control numbers it once, and a press from either goes
/// to AppKit's element for the item. The menu keeps hover, the arrow keys, type-select and the highlight.
///
/// A view item's click reaches the view, which ignores it until the pointer has moved since the menu opened or since the
/// person's last answer swapped the card (`MenuPointerGuard`). An answer (`keepsMenuOpen`) then sends the item's action at
/// once, inside the menu's tracking, so the menu stays open and follows the answer in place (`StatusMenu`, ofs-ly1). An item
/// that shows a window (the handoff card's Show Session) ends the menu's tracking first and sends its action once the
/// tracking loop has ended, as `StatusMenuActionRow` does, so the menu is gone before the window shows.
@MainActor
final class QuestionCardAnswerView: NSView, CardTransitionDrawing {
    struct Layout: Equatable {
        var isFirst: Bool
        var gapBefore: Bool
        var isLast: Bool
    }

    /// On the card, or a standard row's look in a session's submenu.
    enum Style: Equatable {
        case card
        case row
    }

    let layout: Layout
    let style: Style
    let symbolName: String?
    /// Told whether the pointer has moved since the menu opened; nil allows every click.
    weak var pointerGuard: MenuPointerGuard?
    /// Whether a click sends the item's action with the menu still open (an answer, ofs-ly1), rather than closing it first.
    let keepsMenuOpen: Bool
    /// How many clicks the view took and ignored, for the tests.
    private(set) var ignoredClicks = 0
    /// Where the content draws during a swap (ofs-ly1).
    var transition = CardTransition.identity {
        didSet { if transition != oldValue { needsDisplay = true } }
    }
    /// True while a view sends its item's action for a click the pointer guard let through (ofs-ly1), with the menu still
    /// open or once its tracking ended: the status menu tells such an answer from one AppKit sends after it closed the
    /// menu, and its answer gate leaves the click to the guard.
    private(set) static var isSendingClick = false

    /// A submenu answer's height, and the least width it starts at (the submenu widens it to its own width).
    static let rowHeight: CGFloat = 24
    static let rowMinimumWidth: CGFloat = 200

    init(symbolName: String?, layout: Layout, pointerGuard: MenuPointerGuard?, style: Style = .card, keepsMenuOpen: Bool = false) {
        self.layout = layout
        self.style = style
        self.symbolName = symbolName
        self.pointerGuard = pointerGuard
        self.keepsMenuOpen = keepsMenuOpen
        super.init(frame: .zero)
        switch style {
        case .card:
            var height = StatusMenuCard.answerHeight
            if layout.isFirst { height += StatusMenuCard.answersTopPadding }
            if layout.gapBefore { height += StatusMenuCard.denyGap }
            if layout.isLast { height += StatusMenuCard.answersBottomPadding + StatusMenuCard.cardBottomMargin }
            setFrameSize(NSSize(width: StatusMenuCard.menuWidth, height: height))
        case .row:
            setFrameSize(NSSize(width: Self.rowMinimumWidth, height: Self.rowHeight))
        }
        autoresizingMask = [.width]
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used") // l10n-ok: never shown
    }

    override var isFlipped: Bool { true }

    /// The menu item this view draws; the tooltip follows it.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        toolTip = enclosingMenuItem?.toolTip
    }

    /// The rectangle of the answer itself: the row under the padding and the gap.
    var answerRect: NSRect {
        switch style {
        case .card:
            var top = bounds.minY
            if layout.isFirst { top += StatusMenuCard.answersTopPadding }
            if layout.gapBefore { top += StatusMenuCard.denyGap }
            return NSRect(x: bounds.minX + StatusMenuCard.sideInset + 6, y: top,
                          width: bounds.width - 2 * (StatusMenuCard.sideInset + 6), height: StatusMenuCard.answerHeight)
        case .row:
            return NSRect(x: bounds.minX + 5, y: bounds.minY, width: bounds.width - 10, height: Self.rowHeight)
        }
    }

    var isHighlighted: Bool { (enclosingMenuItem?.isHighlighted ?? false) && (enclosingMenuItem?.isEnabled ?? false) }

    /// The colors of the answer's text and icon for its state: the selected menu item's text color while highlighted.
    static func colors(highlighted: Bool, enabled: Bool) -> (text: NSColor, icon: NSColor) {
        if highlighted { return (StatusMenuCard.selectedTextColor, StatusMenuCard.selectedTextColor) }
        return enabled ? (.labelColor, .secondaryLabelColor) : (.tertiaryLabelColor, .tertiaryLabelColor)
    }

    override func draw(_ dirtyRect: NSRect) {
        transition.apply(drawContent)
    }

    private func drawContent() {
        if style == .card {
            StatusMenuCard.drawCard(in: bounds, isTop: false, isBottom: layout.isLast)
            if layout.isFirst { StatusMenuCard.drawHairline(in: bounds, y: bounds.minY) }
            if layout.gapBefore {
                let top = bounds.minY + (layout.isFirst ? StatusMenuCard.answersTopPadding : 0)
                StatusMenuCard.drawHairline(in: bounds, y: top + floor(StatusMenuCard.denyGap / 2), inset: 8)
            }
        }
        let row = answerRect
        let highlighted = isHighlighted
        let enabled = enclosingMenuItem?.isEnabled ?? true
        if highlighted {
            StatusMenuCard.selectionColor.setFill()
            NSBezierPath(roundedRect: row, xRadius: 6, yRadius: 6).fill()
        }
        let (textColor, iconColor) = Self.colors(highlighted: highlighted, enabled: enabled)
        var x = row.minX + (style == .card ? 8 : 9)
        if let symbolName, let image = StatusMenuCard.symbol(symbolName, pointSize: 12, color: iconColor) {
            image.draw(in: NSRect(x: x, y: row.midY - 7, width: 14, height: 14))
            x += 14 + 8
        }
        let font = style == .card ? StatusMenuCard.bodyFont : NSFont.menuFont(ofSize: 0)
        let title = NSAttributedString(string: enclosingMenuItem?.title ?? "", attributes: [.font: font, .foregroundColor: textColor])
        let size = title.size()
        title.draw(at: NSPoint(x: x, y: row.midY - size.height / 2))
    }

    override func mouseDown(with event: NSEvent) {}

    /// A click: ignored until the pointer has moved since the menu opened (or the last swap); then the item is chosen.
    override func mouseUp(with event: NSEvent) {
        guard pointerGuard?.allowsClick() ?? true else {
            ignoredClicks += 1
            return
        }
        choose()
    }

    /// Chooses the item. An answer sends its action at once, the menu staying open; outside a menu every item sends it at
    /// once. Any other item ends the menu's tracking, then sends its action on the run loop's next turn in its default or
    /// modal mode (which a menu's tracking mode is not), as choosing a standard item does.
    func choose() {
        guard let item = enclosingMenuItem, item.isEnabled, item.action != nil else { return }
        guard let menu = item.menu else {
            MenuItemAction(item: item).sendItemAction(self)
            return
        }
        if keepsMenuOpen {
            Self.isSendingClick = true
            defer { Self.isSendingClick = false }
            MenuItemAction(item: item).sendItemAction(self)
            return
        }
        menu.cancelTracking()
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated { self.sendChosenAction() }
        }
    }

    /// Sends the item's action as the menu sends a chosen item's; when the menu was rebuilt meanwhile and no longer holds
    /// the item, straight to its target, which the item keeps alive, so the choice still goes. An item dimmed meanwhile
    /// (its wait ended) sends nothing.
    private func sendChosenAction() {
        guard let item = enclosingMenuItem, item.isEnabled else { return }
        Self.isSendingClick = true
        defer { Self.isSendingClick = false }
        if let menu = item.menu, case let index = menu.index(of: item), index >= 0 {
            menu.performActionForItem(at: index)
        } else {
            MenuItemAction(item: item).sendItemAction(self)
        }
    }
}
