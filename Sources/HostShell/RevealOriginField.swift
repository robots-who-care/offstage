import AppKit

/// The session window's origin field (ofs-0rs): a toolbar control at least 220 points wide that says where the page in
/// front is. A lock for https; a warning glyph and "Not Secure" in words otherwise; "Empty Page" and "Data Page" for pages
/// with no host; a "Popup" capsule for a page another page opened; the host with its registrable domain semibold and never
/// elided, the labels before it gray and given up from the left a whole label at a time, recomputed at every layout (a
/// resize) and every change of the page; a zoom capsule ("150%") while the page is not at actual size. A click (or ⌘L)
/// shows the full address: This Page in the sidebar, or a popover attached to the field.
final class RevealOriginField: NSControl {
    static let minimumWidth: CGFloat = 220
    static let height: CGFloat = 28

    private let text: RevealText
    private(set) var origin: RevealOrigin
    private(set) var zoom: CGFloat = 1
    /// Whether a click shows the full address in the sidebar (the tooltip says so) or in a popover.
    var showsAddressInSidebar = false { didSet { updateAccessibility() } }
    /// A click or the accessibility press.
    var onClick: @MainActor () -> Void = {}
    /// The zoom capsule's click.
    var onResetZoom: @MainActor () -> Void = {}

    private let glyph = NSImageView()
    private let notSecureLabel: NSTextField
    private let popupCapsule: NSTextField
    let hostLabel = NSTextField(labelWithString: "")
    /// A copy of the host label's cell, so each candidate is measured as the label draws it (its padding included).
    private let measuringCell: NSCell
    let zoomButton: NSButton
    private var zoomTarget: RevealClosureTarget?
    /// At least 220 points, and wide enough for the glyphs, the words and the site, which is never cut.
    private var minimumWidthConstraint: NSLayoutConstraint?
    /// The labels shown after the last layout, and whether an ellipsis led them.
    private(set) var shownLabels: [String] = []
    private(set) var isElided = false

    init(text: RevealText, origin: RevealOrigin) {
        self.text = text
        self.origin = origin
        notSecureLabel = NSTextField(labelWithString: text.notSecure)
        popupCapsule = NSTextField(labelWithString: text.popup)
        zoomButton = NSButton(title: "", target: nil, action: nil)
        hostLabel.lineBreakMode = .byTruncatingHead
        hostLabel.usesSingleLineMode = true
        hostLabel.maximumNumberOfLines = 1
        hostLabel.cell?.truncatesLastVisibleLine = false
        measuringCell = (hostLabel.cell?.copy() as? NSCell) ?? NSTextFieldCell(textCell: "")
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.height))
        notSecureLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        notSecureLabel.textColor = .systemRed
        popupCapsule.font = .systemFont(ofSize: 11, weight: .semibold)
        popupCapsule.alignment = .center
        popupCapsule.wantsLayer = true
        popupCapsule.layer?.cornerRadius = 9
        popupCapsule.drawsBackground = true
        popupCapsule.backgroundColor = .quaternaryLabelColor
        glyph.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        let target = RevealClosureTarget { [weak self] in self?.onResetZoom() }
        zoomTarget = target
        zoomButton.target = target
        zoomButton.action = #selector(RevealClosureTarget.run(_:))
        zoomButton.bezelStyle = .push
        zoomButton.controlSize = .small
        zoomButton.toolTip = text.zoomTip
        for view in [glyph, notSecureLabel, popupCapsule, hostLabel, zoomButton] as [NSView] {
            addSubview(view)
            view.setAccessibilityElement(view === zoomButton)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        identifier = NSUserInterfaceItemIdentifier("offstage.reveal.origin") // l10n-ok: an identifier
        let minimum = widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumWidth)
        minimum.isActive = true
        minimumWidthConstraint = minimum
        show(origin, zoom: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") } // l10n-ok: never shown

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    /// Shows `origin` at `zoom`.
    func show(_ origin: RevealOrigin, zoom: CGFloat) {
        self.origin = origin
        self.zoom = zoom
        switch origin.security {
        case .secure:
            glyph.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
            glyph.contentTintColor = .secondaryLabelColor
        case .notSecure:
            glyph.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            glyph.contentTintColor = .systemRed
        case .hostless:
            glyph.image = nil
        }
        glyph.isHidden = glyph.image == nil
        notSecureLabel.isHidden = origin.security != .notSecure
        popupCapsule.isHidden = !origin.isPopup
        zoomButton.isHidden = RevealZoom.isActualSize(zoom)
        if !zoomButton.isHidden {
            let percent = text.percent(zoom)
            zoomButton.title = percent
            zoomButton.setAccessibilityLabel(text.zoomAccessibility(percent))
        }
        updateAccessibility()
        minimumWidthConstraint?.constant = max(Self.minimumWidth, minimumWidthForContent.rounded(.up))
        needsLayout = true
    }

    private func updateAccessibility() {
        let tip = origin.security == .notSecure ? text.originTipNotSecure : (showsAddressInSidebar ? text.originTipSidebar : text.originTip)
        toolTip = tip
        setAccessibilityHelp(tip)
        if let words = hostlessWords {
            setAccessibilityLabel(text.originAccessibilityHostless(words: words, address: origin.fullAddress))
            setAccessibilityValue(text.originValue(site: nil, secure: false, opener: nil))
        } else {
            setAccessibilityLabel(text.originAccessibility(origin.host + (origin.port ?? ""), encoded: origin.isEncoded))
            setAccessibilityValue(text.originValue(site: origin.site, secure: origin.security == .secure, opener: origin.openerHost))
        }
    }

    private var hostlessWords: String? {
        switch origin.words {
        case .emptyPage?: text.emptyPage
        case .dataPage?: text.dataPage
        case nil: nil
        }
    }

    // MARK: Layout

    /// The host as shown: an ellipsis when labels were dropped, the subdomain labels gray, the site semibold, the port. One
    /// line that never wraps: if it is ever too wide, its head is cut, never the site at its end.
    func hostString(labels: [String], elided: Bool) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 13)
        let line = NSMutableParagraphStyle()
        line.lineBreakMode = .byTruncatingHead
        let gray: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: line]
        let result = NSMutableAttributedString()
        if let words = hostlessWords {
            result.append(NSAttributedString(string: words, attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: line]))
            return result
        }
        if elided { result.append(NSAttributedString(string: "\u{2026}", attributes: gray)) }
        if !labels.isEmpty { result.append(NSAttributedString(string: labels.joined(separator: ".") + ".", attributes: gray)) }
        result.append(NSAttributedString(string: origin.site ?? "", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor, .paragraphStyle: line,
        ]))
        if let port = origin.port { result.append(NSAttributedString(string: port, attributes: gray)) }
        return result
    }

    /// The width the host label needs for `labels` as it draws them, its cell's padding included, rounded up to a point.
    func drawnWidth(labels: [String], elided: Bool) -> CGFloat {
        measuringCell.attributedStringValue = hostString(labels: labels, elided: elided)
        return measuringCell.cellSize.width.rounded(.up)
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        var x: CGFloat = 12
        var trailing = bounds.width - 10
        func place(_ view: NSView, width: CGFloat, height viewHeight: CGFloat) {
            view.frame = NSRect(x: x, y: ((height - viewHeight) / 2).rounded(), width: width, height: viewHeight)
            x += width + 5
        }
        if !glyph.isHidden { place(glyph, width: 12, height: 14) }
        if !notSecureLabel.isHidden {
            let size = notSecureLabel.fittingSize
            place(notSecureLabel, width: size.width, height: size.height)
        }
        if !popupCapsule.isHidden {
            let size = popupCapsule.fittingSize
            place(popupCapsule, width: size.width + 12, height: 18)
        }
        if !zoomButton.isHidden {
            let size = zoomButton.fittingSize
            zoomButton.frame = NSRect(x: trailing - size.width, y: ((height - size.height) / 2).rounded(), width: size.width, height: size.height)
            trailing -= size.width + 5
        }
        let available = max(trailing - x, 0)
        let fitted = RevealOrigin.fittingLabels(origin.subdomainLabels, width: available) { labels, elided in
            self.drawnWidth(labels: labels, elided: elided)
        }
        shownLabels = fitted.labels
        isElided = fitted.elided
        let string = hostString(labels: fitted.labels, elided: fitted.elided)
        hostLabel.attributedStringValue = string
        let size = hostLabel.fittingSize
        let width = min(max(size.width, drawnWidth(labels: fitted.labels, elided: fitted.elided)), available)
        hostLabel.frame = NSRect(x: x, y: ((height - size.height) / 2).rounded(), width: width, height: size.height)
    }

    /// The narrowest the field can be with its glyphs, words and site: the site is never cut, so a long one widens it.
    var minimumWidthForContent: CGFloat {
        var width: CGFloat = 22
        if origin.security != .hostless { width += 17 }
        if origin.security == .notSecure { width += notSecureLabel.fittingSize.width + 5 }
        if origin.isPopup { width += popupCapsule.fittingSize.width + 17 }
        if !RevealZoom.isActualSize(zoom) { width += zoomButton.fittingSize.width + 5 }
        return width + drawnWidth(labels: [], elided: !origin.subdomainLabels.isEmpty)
    }

    // MARK: Clicks and keys

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !zoomButton.isHidden, zoomButton.frame.contains(point) {
            super.mouseDown(with: event)
            return
        }
        onClick()
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " || event.keyCode == 36 { // l10n-ok: the space bar
            onClick()
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }
}
