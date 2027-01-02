import AppKit

/// What waits on the person in the toolbar layout (ofs-0rs): one bar under the toolbar, at most two rows. The first is
/// the session's question shown now, with a link to the next when more wait ("1 more question"); the second the first
/// other thing that waits (a handoff, a paused page, read-only, the held note). With nothing waiting the bar is hidden.
@MainActor
final class RevealBarController: NSTitlebarAccessoryViewController {
    private let stack = NSStackView()
    private(set) var rows: [RevealCardView] = []

    override init(nibName: NSNib.Name?, bundle: Bundle?) {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .bottom
        fullScreenMinHeight = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") } // l10n-ok: never shown

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 1))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        root.setAccessibilityElement(true)
        root.setAccessibilityRole(.group)
        view = root
    }

    /// Which items the bar shows: the question at `questionIndex` (wrapped) and the first item that is not a question.
    static func selection(_ items: [RevealItem], questionIndex: Int) -> (question: RevealItem?, other: RevealItem?, moreQuestions: Int) {
        let questions = items.filter(\.isQuestion)
        let question = questions.isEmpty ? nil : questions[((questionIndex % questions.count) + questions.count) % questions.count]
        let other = items.first { !$0.isQuestion }
        return (question, other, max(questions.count - 1, 0))
    }

    /// Shows `cards` (at most two), or hides the bar when there are none.
    func show(cards: [RevealCardView], label: String) {
        _ = view
        view.setAccessibilityLabel(label)
        if cards.count == rows.count, zip(cards, rows).allSatisfy({ $0 === $1 }) {
            isHidden = cards.isEmpty
            return
        }
        for row in rows where !cards.contains(where: { $0 === row }) {
            stack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        for view in stack.arrangedSubviews where view is NSBox {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, card) in cards.enumerated() {
            if index > 0 {
                let separator = NSBox()
                separator.boxType = .separator
                stack.insertArrangedSubview(separator, at: stack.arrangedSubviews.count)
                separator.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            if card.superview !== stack {
                stack.addArrangedSubview(card)
                card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            } else {
                stack.removeArrangedSubview(card)
                stack.addArrangedSubview(card)
            }
        }
        rows = cards
        isHidden = cards.isEmpty
    }
}
