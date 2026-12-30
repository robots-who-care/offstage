import AppKit
import OffstageIdentity

// MARK: Credits

/// One piece of third-party software or data inside the app, as the About pane credits it (ofs-ml8.22). The list is the
/// same set `scripts/bundle.zsh` writes full license texts for in `Acknowledgments.txt`: the Swift packages it names in
/// `linked_packages`, every Go module of the 1Password bridge (`Sources/OnePasswordBridge/go/go.mod`) and Go itself, and
/// the notices it writes by hand (the public suffix list, the Lucide glyphs). The tests check it against those files and
/// `Package.resolved`, so a new dependency cannot ship uncredited.
struct AboutCredit: Equatable, Sendable {
    /// Where the software comes from, which is how the tests find it in the files above.
    enum Origin: Equatable, Sendable {
        /// A Swift package, by its identity in `Package.resolved`.
        case swiftPackage(String)
        /// A Go module compiled into the 1Password bridge, by its module path.
        case goModule(String)
        /// Go's standard library and runtime, compiled into the 1Password bridge.
        case goToolchain
        /// A notice `scripts/bundle.zsh` writes by hand, by the title it gives that notice.
        case bundledNotice(String)
    }

    /// The name the pane shows.
    var name: String
    /// The license by name; two names joined by "and" when both apply.
    var license: String
    /// Where it comes from, or what it is for: the row's tooltip.
    var detail: String
    var origin: Origin
}

enum AboutCredits {
    /// Every credit, in the order the pane lists them: the Swift packages, the 1Password bridge's Go modules and Go, then
    /// the data and artwork.
    static let all: [AboutCredit] = [
        AboutCredit(name: "MCP Swift SDK", license: "Apache License 2.0 and MIT License",
                    detail: "github.com/modelcontextprotocol/swift-sdk", origin: .swiftPackage("swift-sdk")),
        AboutCredit(name: "Swift Crypto", license: "Apache License 2.0",
                    detail: "github.com/apple/swift-crypto", origin: .swiftPackage("swift-crypto")),
        AboutCredit(name: "SwiftLog", license: "Apache License 2.0",
                    detail: "github.com/apple/swift-log", origin: .swiftPackage("swift-log")),
        AboutCredit(name: "Swift System", license: "Apache License 2.0",
                    detail: "github.com/apple/swift-system", origin: .swiftPackage("swift-system")),
        AboutCredit(name: "Yams", license: "MIT License",
                    detail: "github.com/jpsim/Yams", origin: .swiftPackage("yams")),
        AboutCredit(name: "1Password SDK for Go", license: "MIT License",
                    detail: "github.com/1password/onepassword-sdk-go", origin: .goModule("github.com/1password/onepassword-sdk-go")),
        AboutCredit(name: "Extism Go SDK", license: "BSD 3-Clause License",
                    detail: "github.com/extism/go-sdk", origin: .goModule("github.com/extism/go-sdk")),
        AboutCredit(name: "wazero", license: "Apache License 2.0",
                    detail: "github.com/tetratelabs/wazero", origin: .goModule("github.com/tetratelabs/wazero")),
        AboutCredit(name: "wabin", license: "Apache License 2.0",
                    detail: "github.com/tetratelabs/wabin", origin: .goModule("github.com/tetratelabs/wabin")),
        AboutCredit(name: "Observe SDK for Go", license: "Apache License 2.0",
                    detail: "github.com/dylibso/observe-sdk/go", origin: .goModule("github.com/dylibso/observe-sdk/go")),
        AboutCredit(name: "glob", license: "MIT License",
                    detail: "github.com/gobwas/glob", origin: .goModule("github.com/gobwas/glob")),
        AboutCredit(name: "demangle", license: "BSD 3-Clause License",
                    detail: "github.com/ianlancetaylor/demangle", origin: .goModule("github.com/ianlancetaylor/demangle")),
        AboutCredit(name: "OpenTelemetry Protocol for Go", license: "Apache License 2.0",
                    detail: "go.opentelemetry.io/proto/otlp", origin: .goModule("go.opentelemetry.io/proto/otlp")),
        AboutCredit(name: "Go x/sys", license: "BSD 3-Clause License",
                    detail: "golang.org/x/sys", origin: .goModule("golang.org/x/sys")),
        AboutCredit(name: "Go Protocol Buffers", license: "BSD 3-Clause License",
                    detail: "google.golang.org/protobuf", origin: .goModule("google.golang.org/protobuf")),
        AboutCredit(name: "Go standard library and runtime", license: "BSD 3-Clause License",
                    detail: "go.dev, in the 1Password bridge", origin: .goToolchain),
        AboutCredit(name: "Public Suffix List", license: "Mozilla Public License 2.0",
                    detail: "publicsuffix.org, for matching saved logins to sites", origin: .bundledNotice("Public Suffix List")),
        AboutCredit(name: "Lucide icons", license: "ISC License",
                    detail: "lucide.dev, the menu bar glyph", origin: .bundledNotice("Lucide icons")),
        AboutCredit(name: "Lucide Extended icons", license: "ISC License",
                    detail: "The filled menu bar glyph", origin: .bundledNotice("Lucide Extended icons")),
    ]

    /// Packages `Package.resolved` pins that put no code into the app or the helper (`scripts/check-acknowledgments.zsh`
    /// finds none of their symbols), so neither `Acknowledgments.txt` nor the pane credits them. The tests require every
    /// pin to be credited or listed here, and this list to be exactly the pins `scripts/bundle.zsh` leaves out.
    static let resolvedButNotLinked: Set<String> = ["swift-asn1", "swift-atomics", "swift-collections", "swift-nio"]
}

// MARK: What the pane reads from the bundle

/// The files the About pane reads from the app's `Contents/Resources`; `scripts/bundle.zsh` copies each one there.
enum AboutResources {
    /// The icon with its beam off, `assets/appicon/AppIconBeamOff.png` (made by `scripts/make-appicon.zsh`).
    static let beamOffIconName = "AppIconBeamOff"
    static let beamOffIconExtension = "png"
    /// Offstage's own license, a copy of the repository's `LICENSE`.
    static let licenseName = "LICENSE"
    static let licenseExtension = "txt"
    /// Every third-party license and notice in full, written at bundling.
    static let noticesName = "Acknowledgments"
    static let noticesExtension = "txt"
    /// The icon's name when the bundle's Info.plist does not give `CFBundleIconFile`.
    static let iconName = "AppIcon"
}

/// What the About pane shows from the app's bundle (ofs-ml8.22): the version and build, the icon with its beam on and
/// off, Offstage's license and the full third-party notices. Only Offstage's own bundle is read: any other (a test
/// runner's, a binary run outside the app) gives nothing, and the pane falls back to words that say so.
public struct SettingsAboutSource {
    /// `CFBundleShortVersionString`; nil outside the app bundle.
    public var version: String?
    /// `CFBundleVersion`; nil outside the app bundle.
    public var build: String?
    /// The app icon, the beam on.
    public var icon: NSImage?
    /// The same artwork with the beam off.
    public var beamOffIcon: NSImage?
    /// The text of Offstage's license.
    public var licenseText: String?
    /// The full third-party notices (`Acknowledgments.txt`).
    public var notices: String?
    /// Whether Reduce Motion is on now; read at each toggle of the beam.
    public var reducesMotion: @MainActor () -> Bool

    public init(
        version: String? = nil, build: String? = nil, icon: NSImage? = nil, beamOffIcon: NSImage? = nil,
        licenseText: String? = nil, notices: String? = nil,
        reducesMotion: @escaping @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    ) {
        self.version = version
        self.build = build
        self.icon = icon
        self.beamOffIcon = beamOffIcon
        self.licenseText = licenseText
        self.notices = notices
        self.reducesMotion = reducesMotion
    }

    /// The identifier a bundle must have for its contents to be read.
    static var offstageBundleIdentifier: String { OffstageIdentity.bundleIdentifier }

    /// Reads `bundle` when it is Offstage's (its identifier is `OffstageIdentity.bundleIdentifier`); any other bundle
    /// gives an empty source.
    public init(
        bundle: Bundle,
        reducesMotion: @escaping @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    ) {
        self.init(reducesMotion: reducesMotion)
        guard bundle.bundleIdentifier == Self.offstageBundleIdentifier else { return }
        let info = bundle.infoDictionary ?? [:]
        version = Self.text(info["CFBundleShortVersionString"])
        build = Self.text(info["CFBundleVersion"])
        icon = bundle.image(forResource: Self.text(info["CFBundleIconFile"]) ?? AboutResources.iconName)
        beamOffIcon = bundle.url(forResource: AboutResources.beamOffIconName, withExtension: AboutResources.beamOffIconExtension)
            .flatMap(NSImage.init(contentsOf:))
        licenseText = Self.read(bundle, AboutResources.licenseName, AboutResources.licenseExtension)
        notices = Self.read(bundle, AboutResources.noticesName, AboutResources.noticesExtension)
    }

    /// A non-empty string value, trimmed.
    private static func text(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty else { return nil }
        return string
    }

    private static func read(_ bundle: Bundle, _ name: String, _ ext: String) -> String? {
        guard let url = bundle.url(forResource: name, withExtension: ext),
              let string = try? String(contentsOf: url, encoding: .utf8), !string.isEmpty
        else { return nil }
        return string
    }
}

// MARK: The beam toggle

/// The About pane's icon: a borderless button showing the app icon, whose click turns the beam off and on. With keyboard
/// focus, Space and Return click it too (AppKit's button answers Space only); either key with a modifier is left to the
/// window, as is every other key.
final class BeamToggleButton: NSButton {
    /// Space, Return and the keypad's Enter.
    static let clickKeys: Set<String> = [" ", "\r", "\u{3}"]

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard modifiers.isEmpty, let key = event.charactersIgnoringModifiers, Self.clickKeys.contains(key) else {
            super.keyDown(with: event)
            return
        }
        performClick(nil)
    }
}

// MARK: The pane

/// The About pane (ofs-ml8.22), in place of an About window, menu item or the standard About panel: the Spotlight icon,
/// which a click turns the beam off and on, the name, the version and build from the bundle, the stage line, Offstage's
/// license with its text behind a disclosure, and the credits (the third-party software inside the app, each with its
/// license) with every license text and notice behind a second disclosure. Standard controls, system fonts and colors
/// only. VoiceOver reads it top to bottom: the icon button, the name, the version, the stage line, the license, then
/// the credits.
///
/// The beam's state lives in the pane only: nothing is stored, so each new Settings window opens with the beam on.
@MainActor
final class AboutSettingsPane: NSObject, SettingsPaneContent, NSTableViewDataSource, NSTableViewDelegate {
    static let name = "Offstage"
    static let stageLine = "Works offstage, so you can stay on."
    static let unbundledVersion = "Version unknown (not running from the app bundle)"
    /// The license's name when the bundle has no license file; a test keeps it equal to the first line of `LICENSE`.
    static let fallbackLicenseName = "MIT License"
    static let licenseHeading = "License"
    static let licenseTextTitle = "License Text"
    static let missingLicenseText = "The license's full text ships inside the app as LICENSE.txt, a copy of the LICENSE "
        + "file in Offstage's source. This copy of Offstage is not running from its app bundle."
    static let creditsHeading = "Credits"
    static let creditsNote = "Offstage includes this third-party software and data, each under its own license."
    static let noticesTitle = "License Texts and Notices"
    static let missingNotices = "The full license texts and notices ship inside the app as Acknowledgments.txt. This "
        + "copy of Offstage is not running from its app bundle."
    static let iconLabel = "Offstage icon"
    static let iconHelp = "Turns the stage light's beam off and on."
    static let beamOnValue = "Beam on"
    static let beamOffValue = "Beam off"
    /// The icon's size, in points.
    static let iconSize = NSSize(width: 128, height: 128)
    /// How long the crossfade between the two pictures takes, unless Reduce Motion is on.
    static let fadeDuration: CFTimeInterval = 0.2

    enum Column {
        static let software = "software"
        static let license = "license"
    }

    let view: NSView
    let iconButton = BeamToggleButton(title: "", target: nil, action: nil)
    let nameLabel = NSTextField(labelWithString: AboutSettingsPane.name)
    let versionLabel = NSTextField(labelWithString: "")
    let stageLabel = NSTextField(labelWithString: AboutSettingsPane.stageLine)
    let licenseLabel = NSTextField(wrappingLabelWithString: "")
    /// The disclosure triangles, each with its title in the label beside it (a triangle alone says nothing about what it
    /// opens), as Finder's Get Info sections do.
    let licenseButton = NSButton(title: "", target: nil, action: nil)
    let licenseTitleLabel = NSTextField(labelWithString: AboutSettingsPane.licenseTextTitle)
    let licenseScroll: NSScrollView
    let licenseTextView: NSTextView
    /// The License column starts at the content width and gives way to fill what the Software column leaves of the
    /// visible width (`creditsScroll(_:)`).
    let creditsTable = SettingsLayout.table(columns: [
        (Column.software, "Software", AboutSettingsPane.softwareColumnWidth), (Column.license, "License", SettingsLayout.contentWidth),
    ])
    let noticesButton = NSButton(title: "", target: nil, action: nil)
    let noticesTitleLabel = NSTextField(labelWithString: AboutSettingsPane.noticesTitle)
    let noticesScroll: NSScrollView
    let noticesTextView: NSTextView
    let credits = AboutCredits.all
    /// The license the pane names: the first line of the bundled license, else `fallbackLicenseName`.
    let licenseName: String
    /// The two pictures the icon swaps between, at `iconSize`.
    let beamOnImage: NSImage
    let beamOffImage: NSImage
    /// Whether the beam shows on now. Starts on, and is never stored.
    private(set) var isBeamOn = true
    /// Whether the last toggle crossfaded (false under Reduce Motion), for tests.
    private(set) var lastToggleWasAnimated: Bool?
    /// Called when the pane's height changed (a disclosure opened or closed), so the window can fit it.
    var onLayoutChange: (@MainActor () -> Void)?

    private let reducesMotion: @MainActor () -> Bool

    init(source: SettingsAboutSource) {
        reducesMotion = source.reducesMotion
        let on = Self.sized(source.icon ?? NSImage(named: NSImage.applicationIconName) ?? NSImage(size: Self.iconSize))
        beamOnImage = on
        beamOffImage = source.beamOffIcon.map(Self.sized) ?? Self.dimmed(on)
        licenseName = Self.licenseName(from: source.licenseText) ?? Self.fallbackLicenseName
        let license = Self.textScroll(source.licenseText ?? Self.missingLicenseText, height: 150, label: "Text of the \(licenseName)")
        licenseScroll = license.scroll
        licenseTextView = license.textView
        let notices = Self.textScroll(source.notices ?? Self.missingNotices, height: 200, label: "Third-party license texts and notices")
        noticesScroll = notices.scroll
        noticesTextView = notices.textView

        nameLabel.font = .boldSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .title1).pointSize)
        versionLabel.stringValue = Self.versionLine(version: source.version, build: source.build)
        versionLabel.font = .preferredFont(forTextStyle: .body)
        versionLabel.isSelectable = true
        stageLabel.font = .preferredFont(forTextStyle: .body)
        stageLabel.textColor = .secondaryLabelColor
        let words = NSStackView(views: [nameLabel, versionLabel, stageLabel])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 4
        let top = NSStackView(views: [iconButton, words])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 16

        licenseLabel.stringValue = Self.licenseLine(licenseName)
        licenseLabel.preferredMaxLayoutWidth = SettingsLayout.contentWidth
        licenseLabel.font = .preferredFont(forTextStyle: .body)
        let licenseGroup = Self.disclosureGroup(licenseButton, licenseTitleLabel, licenseScroll)
        let creditsScroll = Self.creditsScroll(creditsTable)
        view = SettingsLayout.stack([
            top,
            PersonWindowLayout.heading(Self.licenseHeading), licenseLabel, licenseGroup,
            PersonWindowLayout.heading(Self.creditsHeading), SettingsLayout.note(Self.creditsNote), creditsScroll,
            Self.disclosureGroup(noticesButton, noticesTitleLabel, noticesScroll),
        ])
        super.init()
        if let stack = view as? NSStackView {
            stack.setCustomSpacing(20, after: top)
            stack.setCustomSpacing(20, after: licenseGroup)
        }

        iconButton.image = beamOnImage
        iconButton.imagePosition = .imageOnly
        iconButton.imageScaling = .scaleProportionallyUpOrDown
        iconButton.isBordered = false
        iconButton.wantsLayer = true
        iconButton.translatesAutoresizingMaskIntoConstraints = false
        iconButton.widthAnchor.constraint(equalToConstant: Self.iconSize.width).isActive = true
        iconButton.heightAnchor.constraint(equalToConstant: Self.iconSize.height).isActive = true
        iconButton.target = self
        iconButton.action = #selector(toggleBeam(_:))
        Self.setAccessibility(of: iconButton, label: Self.iconLabel, value: Self.beamOnValue)
        iconButton.setAccessibilityHelp(Self.iconHelp)

        for (button, label, scroll) in [(licenseButton, licenseTitleLabel, licenseScroll), (noticesButton, noticesTitleLabel, noticesScroll)] {
            button.bezelStyle = .disclosure
            button.setButtonType(.pushOnPushOff)
            button.title = ""
            button.state = .off
            button.target = self
            button.action = #selector(disclosureToggled(_:))
            // The triangle has no title of its own for VoiceOver, so the label's text is its label; the label beside it is
            // left out of VoiceOver's order, so the title is not read twice. A click on the label works the triangle.
            SettingsAccessibility.set(label.stringValue, for: button)
            label.font = .preferredFont(forTextStyle: .body)
            label.textColor = .labelColor
            label.setAccessibilityElement(false)
            label.cell?.setAccessibilityElement(false)
            label.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(disclosureTitleClicked(_:))))
            scroll.isHidden = true
        }

        creditsTable.setAccessibilityLabel("Third-party software and licenses")
        creditsTable.allowsEmptySelection = true
        creditsTable.dataSource = self
        creditsTable.delegate = self
        creditsTable.reloadData()
    }

    /// The bundle does not change while Offstage runs, and the beam keeps its state while the window is open.
    func refresh() {}

    // MARK: Words

    /// "Version 1.2 (Build 34)" from the bundle; only the part the bundle gives, or `unbundledVersion` for neither.
    static func versionLine(version: String?, build: String?) -> String {
        switch (version, build) {
        case let (version?, build?): "Version \(version) (Build \(build))"
        case let (version?, nil): "Version \(version)"
        case let (nil, build?): "Build \(build)"
        case (nil, nil): unbundledVersion
        }
    }

    /// The license's name: the first line of its text that is not empty.
    static func licenseName(from text: String?) -> String? {
        text?.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }

    static func licenseLine(_ name: String) -> String {
        let bare = name.hasPrefix("The ") ? String(name.dropFirst(4)) : name
        return "Offstage is released under the \(bare)."
    }

    // MARK: The beam

    @objc func toggleBeam(_ sender: Any?) {
        isBeamOn.toggle()
        let animated = !reducesMotion()
        lastToggleWasAnimated = animated
        if animated {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = Self.fadeDuration
            iconButton.layer?.add(fade, forKey: "beam")
        }
        iconButton.image = isBeamOn ? beamOnImage : beamOffImage
        Self.setAccessibility(of: iconButton, label: Self.iconLabel, value: beamValue)
        NSAccessibility.post(element: iconButton.cell ?? iconButton, notification: .valueChanged)
    }

    /// The icon button's accessibility value now.
    var beamValue: String { isBeamOn ? Self.beamOnValue : Self.beamOffValue }

    // MARK: Disclosures

    @objc func disclosureToggled(_ sender: NSButton) {
        let scroll = sender === licenseButton ? licenseScroll : noticesScroll
        scroll.isHidden = sender.state != .on
        onLayoutChange?()
    }

    /// A click on a disclosure's title does what a click on its triangle does.
    @objc func disclosureTitleClicked(_ sender: NSClickGestureRecognizer) {
        let button = sender.view === licenseTitleLabel ? licenseButton : noticesButton
        button.state = button.state == .on ? .off : .on
        disclosureToggled(button)
    }

    /// Opens or closes the license text, as its disclosure button would.
    func showLicenseText(_ shown: Bool) {
        licenseButton.state = shown ? .on : .off
        disclosureToggled(licenseButton)
    }

    /// Opens or closes the full notices, as their disclosure button would.
    func showNotices(_ shown: Bool) {
        noticesButton.state = shown ? .on : .off
        disclosureToggled(noticesButton)
    }

    // MARK: Credits table

    func numberOfRows(in tableView: NSTableView) -> Int { credits.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let credit = credits[row]
        switch tableColumn?.identifier.rawValue {
        case Column.software?: return SettingsLayout.label(credit.name, toolTip: credit.detail)
        case Column.license?: return SettingsLayout.label(credit.license, toolTip: credit.license)
        default: return nil
        }
    }

    // MARK: Building

    /// Sets what VoiceOver reads for a control. A button's cell is the accessibility element VoiceOver meets, and a label
    /// or value set on the control alone does not reach it (nor does the picture's own description give way), so the
    /// cell gets them too.
    private static func setAccessibility(of control: NSControl, label: String, value: String? = nil) {
        SettingsAccessibility.set(label, for: control)
        guard let value else { return }
        control.setAccessibilityValue(value)
        control.cell?.setAccessibilityValue(value)
    }

    /// A copy of `image` at the icon's size.
    private static func sized(_ image: NSImage) -> NSImage {
        let copy = (image.copy() as? NSImage) ?? image
        copy.size = iconSize
        return copy
    }

    /// `image` drawn at reduced opacity: the beam-off picture when the bundle has none (outside the app bundle).
    private static func dimmed(_ image: NSImage) -> NSImage {
        NSImage(size: iconSize, flipped: false) { rect in
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.4)
            return true
        }
    }

    /// A disclosure triangle with its title beside it and the text it opens under them; the text takes no room while it
    /// is closed.
    private static func disclosureGroup(_ button: NSButton, _ title: NSTextField, _ scroll: NSScrollView) -> NSStackView {
        let header = NSStackView(views: [button, title])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 4
        let group = NSStackView(views: [header, scroll])
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 8
        return group
    }

    /// How many credits the table shows before it scrolls.
    static let creditsVisibleRows = 10

    /// The Software column's width: room for the longest name ("Go standard library and runtime") with some to spare,
    /// and leaves the License column room for the longest license ("Apache License 2.0 and MIT License").
    static let softwareColumnWidth: CGFloat = 240

    /// The credits table in its scroll view, `creditsVisibleRows` rows tall. The scroller stays visible (legacy style) so
    /// the list plainly scrolls to the rest of the credits. The table has the full-width style: the inset style keeps a
    /// strip after the last column, which beside the legacy scroller's corner reads as an empty column in the header.
    /// The table is as wide as what the scroll view shows of it (the content width less the border and the scroller),
    /// and the License column takes whatever the Software column leaves, so no license is cut off; the table keeps it
    /// filling that width when it is resized.
    static func creditsScroll(_ table: NSTableView) -> NSScrollView {
        table.style = .fullWidth
        let height = creditsHeight(table: table)
        let scroll = SettingsLayout.scrolled(table, height: height)
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = false
        let visible = NSScrollView.contentSize(
            forFrameSize: NSSize(width: SettingsLayout.contentWidth, height: height),
            horizontalScrollerClass: nil, verticalScrollerClass: NSScroller.self, borderType: scroll.borderType,
            controlSize: .regular, scrollerStyle: scroll.scrollerStyle)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.tableColumns.last?.resizingMask = [.autoresizingMask, .userResizingMask]
        table.frame.size.width = visible.width
        table.sizeLastColumnToFit()
        return scroll
    }

    /// The scroll view's height that shows the header and exactly `creditsVisibleRows` whole rows inside its border (the
    /// full-width style puts no padding above the first row).
    static func creditsHeight(table: NSTableView) -> CGFloat {
        let header = table.headerView?.frame.height ?? 0
        let rows = CGFloat(creditsVisibleRows) * (table.rowHeight + table.intercellSpacing.height)
        return NSScrollView.frameSize(
            forContentSize: NSSize(width: SettingsLayout.contentWidth, height: ceil(header + rows)), horizontalScrollerClass: nil,
            verticalScrollerClass: NSScroller.self, borderType: .bezelBorder, controlSize: .regular, scrollerStyle: .legacy).height
    }

    /// A read-only, selectable text view in a bordered scroll view of the content width and `height`.
    private static func textScroll(_ text: String, height: CGFloat, label: String) -> (scroll: NSScrollView, textView: NSTextView) {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: SettingsLayout.contentWidth).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        let textView = (scroll.documentView as? NSTextView) ?? NSTextView()
        if scroll.documentView !== textView { scroll.documentView = textView }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.string = text
        textView.setAccessibilityLabel(label)
        return (scroll, textView)
    }
}
