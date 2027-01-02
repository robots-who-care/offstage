import AppKit
import Foundation
import Testing

@testable import HostShell

/// The repository, for the files the About pane must agree with (Package.resolved, go.mod, LICENSE, scripts/bundle.zsh).
private let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func repositoryText(_ path: String) throws -> String {
    try String(contentsOf: repositoryRoot.appending(path: path), encoding: .utf8)
}

/// A private state folder for one test, under the temporary directory: never the person's own.
private func aboutScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-about-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

private let standInNotices = "Offstage uses the following open-source software and assets.\n\nStand-in notices for a test.\n"

/// A stand-in app bundle in a temporary folder: an Info.plist with `identifier`, `version` and `build`, and, when
/// `resources` is true, the icon, the beam-off picture and the license from the repository, as `scripts/bundle.zsh`
/// copies them, and a stand-in Acknowledgments.txt.
private func standInBundle(
    identifier: String = SettingsAboutSource.offstageBundleIdentifier, version: String? = "1.2.3", build: String? = "45",
    resources: Bool = true
) throws -> Bundle {
    let app = FileManager.default.temporaryDirectory.appending(path: "offstage-about-bundle-\(UUID().uuidString)/Offstage.app")
    let contents = app.appending(path: "Contents")
    let resourceFolder = contents.appending(path: "Resources")
    try FileManager.default.createDirectory(at: resourceFolder, withIntermediateDirectories: true)
    var info: [String: Any] = [
        "CFBundleIdentifier": identifier, "CFBundleName": "Offstage", "CFBundlePackageType": "APPL", "CFBundleIconFile": "AppIcon",
    ]
    if let version { info["CFBundleShortVersionString"] = version }
    if let build { info["CFBundleVersion"] = build }
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
    if resources {
        let copies = [
            ("assets/appicon/AppIcon.icns", "AppIcon.icns"),
            ("assets/appicon/AppIconBeamOff.png", "\(AboutResources.beamOffIconName).\(AboutResources.beamOffIconExtension)"),
            ("LICENSE", "\(AboutResources.licenseName).\(AboutResources.licenseExtension)"),
        ]
        for (from, to) in copies {
            try FileManager.default.copyItem(at: repositoryRoot.appending(path: from), to: resourceFolder.appending(path: to))
        }
        try Data(standInNotices.utf8).write(to: resourceFolder.appending(path: "\(AboutResources.noticesName).\(AboutResources.noticesExtension)"))
    }
    return try #require(Bundle(url: app))
}

/// What VoiceOver reads for each element of `view`, in the order it meets them: the view's accessibility children (the
/// controls' cells, with the stacks between them flattened and hidden views left out), each as its text, its label, or
/// for a scroll view the label of what it holds.
@MainActor
private func spokenOrder(in view: NSView) -> [String] {
    (view.accessibilityChildren() ?? []).map { child -> String in
        if let cell = child as? NSCell {
            if cell.accessibilityRole() == .staticText { return cell.accessibilityValue() as? String ?? "" }
            return cell.accessibilityLabel() ?? cell.accessibilityTitle() ?? ""
        }
        if let scroll = child as? NSScrollView { return scroll.documentView?.accessibilityLabel() ?? "" }
        return "\(type(of: child))"
    }
}

/// How bright `image` is at a point of the icon's 1024-point canvas (from its top left), drawn 128 pixels square.
@MainActor
private func brightness(of image: NSImage, x: CGFloat, y: CGFloat) throws -> CGFloat {
    let color = try sampled(image, x: x, y: y)
    return color.brightnessComponent * color.alphaComponent
}

private func saturation(of image: NSImage, x: CGFloat, y: CGFloat) throws -> CGFloat {
    try sampled(image, x: x, y: y).saturationComponent
}

/// The color at (`x`, `y`) in the 1024-point drawing, from a 128-pixel rendering (top-left origin).
private func sampled(_ image: NSImage, x: CGFloat, y: CGFloat) throws -> NSColor {
    let side = 128
    let rep = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
    NSGraphicsContext.restoreGraphicsState()
    return try #require(rep.colorAt(x: Int(x / 1024 * CGFloat(side)), y: Int(y / 1024 * CGFloat(side)))?.usingColorSpace(.deviceRGB))
}

@MainActor
private func keyEvent(_ characters: String, keyCode: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
    try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
}

@MainActor
private func settingsWindow(store: SettingsStore, about: @escaping @MainActor () -> SettingsAboutSource) -> SettingsWindowController {
    SettingsWindowController(source: SettingsWindowSource(store: store, profiles: nil, capabilityRows: { [] }, about: about)) {}
}

@MainActor
@Suite("Settings: the About pane (ofs-ml8.22)")
struct SettingsAboutTests {
    @Test("About is the last pane: an info.circle toolbar item labeled About, after General, Profiles and Advanced")
    func paneOrder() throws {
        #expect(SettingsPane.allCases == [.general, .profiles, .advanced, .about])
        #expect(SettingsPane.about.title == "About" && SettingsPane.about.symbolName == "info.circle")
        let controller = settingsWindow(store: SettingsStore(stateDirectory: try aboutScratchState())) { SettingsAboutSource() }
        let identifiers = controller.toolbarDefaultItemIdentifiers(controller.toolbar)
        #expect(identifiers.last?.rawValue == "about")
        let item = try #require(controller.toolbar(controller.toolbar, itemForItemIdentifier: SettingsWindowController.itemIdentifier(.about),
                                                   willBeInsertedIntoToolbar: true))
        #expect(item.label == "About" && item.paletteLabel == "About" && item.toolTip == "About")
        #expect(item.image?.accessibilityDescription == "About", "the item's image carries its accessibility label")
        #expect(item.action == #selector(SettingsWindowController.paneChosen(_:)))
        controller.show(.about)
        #expect(controller.window.title == "About")
        #expect(controller.window.contentView === controller.about.view)
        let content = try #require(controller.window.contentView)
        content.layoutSubtreeIfNeeded()
        #expect(!content.hasAmbiguousLayout)
        #expect(controller.window.contentRect(forFrameRect: controller.window.frame).width == SettingsLayout.width)
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }

    @Test("from a stand-in bundle: the name, Version 1.2.3 (Build 45), the stage line as a secondary line, the license by name")
    func contentFromBundle() throws {
        let source = SettingsAboutSource(bundle: try standInBundle())
        #expect(source.version == "1.2.3" && source.build == "45")
        #expect(source.icon != nil && source.beamOffIcon != nil)
        let licenseText = try repositoryText("LICENSE")
        #expect(source.licenseText == licenseText)
        #expect(source.notices == standInNotices)
        let pane = AboutSettingsPane(source: source)
        #expect(pane.nameLabel.stringValue == "Offstage")
        #expect(pane.versionLabel.stringValue == "Version 1.2.3 (Build 45)")
        #expect(pane.versionLabel.isSelectable, "the version can be copied")
        #expect(pane.stageLabel.stringValue == "Works offstage, so you can stay on.")
        #expect(pane.stageLabel.textColor == .secondaryLabelColor, "the stage line is the quieter line")
        #expect(pane.nameLabel.textColor == .labelColor && pane.versionLabel.textColor == .labelColor)
        #expect(pane.licenseName == "MIT License")
        #expect(pane.licenseLabel.stringValue == "Offstage is released under the MIT License.")
        #expect(pane.licenseTextView.string == licenseText)
        #expect(pane.noticesTextView.string == standInNotices)
        for textView in [pane.licenseTextView, pane.noticesTextView] {
            #expect(!textView.isEditable && textView.isSelectable && !textView.isRichText)
        }
    }

    @Test("the version line says only what the bundle gives")
    func versionLine() {
        #expect(AboutSettingsPane.versionLine(version: "2.0", build: "7") == "Version 2.0 (Build 7)")
        #expect(AboutSettingsPane.versionLine(version: "2.0", build: nil) == "Version 2.0")
        #expect(AboutSettingsPane.versionLine(version: nil, build: "7") == "Build 7")
        #expect(AboutSettingsPane.versionLine(version: nil, build: nil) == AboutSettingsPane.unbundledVersion)
        #expect(AboutSettingsPane.licenseLine("The MIT License (MIT)") == "Offstage is released under the MIT License (MIT).")
    }

    @Test("outside the app bundle (the test runner's, or another app's) nothing is read and the pane says so")
    func unbundledFallback() throws {
        for bundle in [Bundle.main, try standInBundle(identifier: "com.example.other")] {
            let source = SettingsAboutSource(bundle: bundle)
            #expect(source.version == nil && source.build == nil && source.icon == nil && source.beamOffIcon == nil)
            #expect(source.licenseText == nil && source.notices == nil)
        }
        let pane = AboutSettingsPane(source: SettingsAboutSource(bundle: .main))
        #expect(pane.versionLabel.stringValue == AboutSettingsPane.unbundledVersion)
        #expect(pane.licenseName == AboutSettingsPane.fallbackLicenseName)
        #expect(pane.licenseLabel.stringValue == "Offstage is released under the MIT License.")
        #expect(pane.licenseTextView.string == AboutSettingsPane.missingLicenseText)
        #expect(pane.noticesTextView.string == AboutSettingsPane.missingNotices)
        #expect(pane.beamOnImage !== pane.beamOffImage, "the beam still toggles, with a dimmed picture")
        #expect(pane.beamOnImage.size == AboutSettingsPane.iconSize && pane.beamOffImage.size == AboutSettingsPane.iconSize)
        let bundled = AboutSettingsPane(source: SettingsAboutSource(bundle: try standInBundle(version: nil, build: nil)))
        #expect(bundled.versionLabel.stringValue == AboutSettingsPane.unbundledVersion, "a bundle without a version says so too")
    }

    @Test("the license named when the bundle has no LICENSE is the first line of the repository's LICENSE")
    func fallbackLicenseIsCurrent() throws {
        let licenseText = try repositoryText("LICENSE")
        #expect(AboutSettingsPane.licenseName(from: licenseText) == AboutSettingsPane.fallbackLicenseName)
    }

    @Test("VoiceOver meets the icon, then the name, version, stage line, license and credits, in that order")
    func readingOrder() throws {
        let pane = AboutSettingsPane(source: SettingsAboutSource(bundle: try standInBundle()))
        #expect(spokenOrder(in: pane.view) == [
            AboutSettingsPane.iconLabel, "Offstage", "Version 1.2.3 (Build 45)", AboutSettingsPane.stageLine,
            AboutSettingsPane.licenseHeading, "Offstage is released under the MIT License.", AboutSettingsPane.licenseTextTitle,
            AboutSettingsPane.creditsHeading, AboutSettingsPane.creditsNote, "Third-party software and licenses",
            AboutSettingsPane.noticesTitle,
        ])
        for field in [pane.nameLabel, pane.versionLabel, pane.stageLabel, pane.licenseLabel] {
            #expect(field.cell?.isAccessibilityElement() == true && field.cell?.accessibilityRole() == .staticText, "\(field.stringValue)")
        }
        #expect(pane.licenseTextView.accessibilityLabel() == "Text of the MIT License")
        // An opened disclosure puts its text in the order, right after its button.
        pane.showLicenseText(true)
        let opened = spokenOrder(in: pane.view)
        let button = try #require(opened.firstIndex(of: AboutSettingsPane.licenseTextTitle))
        #expect(opened.count == 12 && opened[button + 1] == "Text of the MIT License")
    }

    @Test("the credits table lists every credit with its license, the source in the tooltip")
    func creditsTable() throws {
        let pane = AboutSettingsPane(source: SettingsAboutSource())
        #expect(pane.numberOfRows(in: pane.creditsTable) == AboutCredits.all.count)
        for (row, credit) in AboutCredits.all.enumerated() {
            let software = try #require(pane.tableView(pane.creditsTable, viewFor: pane.creditsTable.tableColumns[0], row: row) as? NSTextField)
            let license = try #require(pane.tableView(pane.creditsTable, viewFor: pane.creditsTable.tableColumns[1], row: row) as? NSTextField)
            #expect(software.stringValue == credit.name && software.toolTip == credit.detail)
            #expect(license.stringValue == credit.license)
        }
        #expect(Set(AboutCredits.all.map(\.name)).count == AboutCredits.all.count, "no credit twice")
    }

    @Test("credits cover every package in Package.resolved that is linked, and only the pins bundle.zsh leaves out are not")
    func creditsCoverPackages() throws {
        let resolved = try #require(try JSONSerialization.jsonObject(with: Data(repositoryText("Package.resolved").utf8)) as? [String: Any])
        let pins = try #require(resolved["pins"] as? [[String: Any]])
        let identities = Set(pins.compactMap { ($0["identity"] as? String)?.lowercased() })
        #expect(identities.count == pins.count && !identities.isEmpty)
        let credited = Set(AboutCredits.all.compactMap { credit -> String? in
            if case .swiftPackage(let identity) = credit.origin { return identity } else { return nil }
        })
        for identity in identities {
            #expect(credited.contains(identity) != AboutCredits.resolvedButNotLinked.contains(identity),
                    "\(identity) must be credited or listed as not linked, not both")
        }
        #expect(credited.isSubset(of: identities), "a credited Swift package is not in Package.resolved")
        #expect(AboutCredits.resolvedButNotLinked.isSubset(of: identities))

        // The linked packages are exactly bundle.zsh's linked_packages, whose notices go into Acknowledgments.txt.
        let bundleScript = try repositoryText("scripts/bundle.zsh")
        let line = try #require(bundleScript.split(separator: "\n").first { $0.hasPrefix("linked_packages=(") })
        let linked = Set(line.dropFirst("linked_packages=(".count).prefix { $0 != ")" }.split(separator: " ").map { $0.lowercased() })
        #expect(credited == linked)
    }

    @Test("credits cover the 1Password bridge: every Go module in go.mod, Go itself, and the SDK first among them")
    func creditsCoverBridge() throws {
        var modules: Set<String> = []
        var inBlock = false
        for raw in try repositoryText("Sources/OnePasswordBridge/go/go.mod").split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "require (" { inBlock = true; continue }
            if inBlock, line == ")" { inBlock = false; continue }
            let words = line.split(separator: " ")
            if inBlock, let module = words.first { modules.insert(String(module)) }
            if !inBlock, words.first == "require", words.count >= 3 { modules.insert(String(words[1])) }
        }
        #expect(modules.contains("github.com/1password/onepassword-sdk-go"))
        let credited = AboutCredits.all.compactMap { credit -> String? in
            if case .goModule(let module) = credit.origin { return module } else { return nil }
        }
        #expect(Set(credited) == modules)
        #expect(credited.first == "github.com/1password/onepassword-sdk-go")
        #expect(AboutCredits.all.contains { $0.origin == .goToolchain })

        // When the bridge has been built, its notices name the same modules (those with code in the archive).
        let noticesURL = repositoryRoot.appending(path: "build/opbridge/notices.txt")
        if let notices = try? String(contentsOf: noticesURL, encoding: .utf8) {
            let headed = Set(notices.split(separator: "\n").compactMap { line -> String? in
                guard line.hasSuffix(": LICENSE"), !line.hasPrefix("Go go") else { return nil }
                return line.split(separator: " ").first.map(String.init)
            })
            #expect(headed.isSubset(of: modules), "a module in notices.txt is not credited")
        }
    }

    @Test("credits carry each notice bundle.zsh writes by hand, under the same license")
    func creditsCoverHandWrittenNotices() throws {
        let bundleScript = try repositoryText("scripts/bundle.zsh")
        let pattern = try Regex(#"^\s*print "([^"(]+) \([^)]*\), ([^"]+)"$"#).anchorsMatchLineEndings()
        let headings = bundleScript.matches(of: pattern).map { match in
            (String(match.output[1].substring ?? ""), String(match.output[2].substring ?? ""))
        }
        #expect(!headings.isEmpty, "Lucide, Lucide Extended and the public suffix list, today")
        for (title, license) in headings {
            let credit = AboutCredits.all.first { $0.origin == .bundledNotice(title) }
            #expect(credit?.name == title && credit?.license == license, "\(title)")
        }
        let creditedNotices = AboutCredits.all.filter { if case .bundledNotice = $0.origin { true } else { false } }
        #expect(creditedNotices.count == headings.count, "a credit names a notice bundle.zsh no longer writes")
    }

    @Test("each credited license matches the license text it ships with, where that text is on this Mac")
    func licensesMatchTexts() throws {
        let checkouts = repositoryRoot.appending(path: "build/swiftpm/checkouts")
        let resolved = try #require(try JSONSerialization.jsonObject(with: Data(repositoryText("Package.resolved").utf8)) as? [String: Any])
        var folders: [String: String] = [:]
        for pin in resolved["pins"] as? [[String: Any]] ?? [] {
            guard let identity = (pin["identity"] as? String)?.lowercased(), let location = pin["location"] as? String else { continue }
            var folder = location.hasSuffix("/") ? String(location.dropLast()) : location
            if folder.hasSuffix(".git") { folder = String(folder.dropLast(4)) }
            folders[identity] = folder.split(separator: "/").last.map(String.init)
        }
        let notices = (try? String(contentsOf: repositoryRoot.appending(path: "build/opbridge/notices.txt"), encoding: .utf8)) ?? ""
        let bundled = ["Lucide icons": "assets/menubar/LICENSE-lucide.txt", "Lucide Extended icons": "assets/menubar/LICENSE-lucide-extended.txt",
                       "Public Suffix List": "Sources/Credentials/PublicSuffixData/LICENSE"]
        var checked = 0
        for credit in AboutCredits.all {
            let text: String?
            switch credit.origin {
            case .swiftPackage(let identity):
                let folder = checkouts.appending(path: folders[identity] ?? identity)
                text = ["LICENSE", "LICENSE.txt", "LICENSE.md"].lazy
                    .compactMap { try? String(contentsOf: folder.appending(path: $0), encoding: .utf8) }.first
            case .goModule(let module):
                text = Self.section(of: notices, heading: "\(module) ")
            case .goToolchain:
                text = Self.section(of: notices, heading: "Go go")
            case .bundledNotice(let title):
                text = try bundled[title].map(repositoryText)
                #expect(text != nil, "no license file known for \(title)")
            }
            guard let text else { continue }
            checked += 1
            #expect(Self.licenseMatches(credit.license, text: text), "\(credit.name): \(credit.license)")
        }
        #expect(checked >= 3, "at least the licenses kept in the repository were checked")
    }

    /// The text of the first LICENSE section of notices.txt whose heading starts with `heading`.
    private static func section(of notices: String, heading: String) -> String? {
        let parts = notices.components(separatedBy: "================================================================\n")
        guard let index = parts.firstIndex(where: { $0.hasPrefix(heading) && $0.split(separator: "\n").first?.hasSuffix(": LICENSE") == true }),
              parts.indices.contains(index + 1)
        else { return nil }
        return parts[index + 1]
    }

    /// Whether `text` is each license `credited` names (two names joined by "and").
    private static func licenseMatches(_ credited: String, text: String) -> Bool {
        credited.components(separatedBy: " and ").allSatisfy { name in
            switch name {
            case "Apache License 2.0": text.contains("Apache License") && text.contains("Version 2.0")
            case "MIT License": text.contains("MIT License") || text.contains("Permission is hereby granted, free of charge")
            case "BSD 3-Clause License": text.contains("Redistribution and use in source and binary forms") && text.contains("Neither the name")
            case "ISC License": text.contains("ISC License") || text.contains("Permission to use, copy, modify, and/or distribute")
            case "Mozilla Public License 2.0": text.contains("Mozilla Public License Version 2.0")
            default: false
            }
        }
    }

    @Test("clicking the icon turns the beam off and on: the picture and the accessibility value follow")
    func beamToggle() throws {
        var reduceMotion = false
        var source = SettingsAboutSource(bundle: try standInBundle())
        source.reducesMotion = { reduceMotion }
        let pane = AboutSettingsPane(source: source)
        let button = pane.iconButton
        // VoiceOver meets the button's cell: the label, value and help must be there, not only on the view.
        let cell = try #require(button.cell)
        #expect(pane.isBeamOn && button.image === pane.beamOnImage)
        #expect(cell.accessibilityRole() == .button && cell.isAccessibilityElement())
        #expect(cell.accessibilityLabel() == "Offstage icon" && cell.accessibilityValue() as? String == "Beam on")
        #expect(cell.accessibilityHelp() == AboutSettingsPane.iconHelp)
        #expect(button.accessibilityLabel() == "Offstage icon" && button.accessibilityValue() as? String == "Beam on")
        #expect(button.target === pane && button.action == #selector(AboutSettingsPane.toggleBeam(_:)))
        #expect(!button.isBordered)

        // Inside the fan of light the orange tile is washed toward cream only while the beam is on (measured: saturation
        // about 0.7 lit, 0.9 unlit), and the lens is lit glass, then dark glass.
        for (x, y) in [(560.0, 600.0), (700.0, 560.0)] {
            let lit = try saturation(of: pane.beamOnImage, x: x, y: y), unlit = try saturation(of: pane.beamOffImage, x: x, y: y)
            #expect(lit < unlit - 0.12, "lit at \(x), \(y): \(lit) against \(unlit)")
        }
        #expect(try brightness(of: pane.beamOnImage, x: 490, y: 465) > 0.8, "the lens is lit")
        #expect(try brightness(of: pane.beamOffImage, x: 490, y: 465) < 0.35, "the lens is dark")
        // The lamp's body is the same picture in both.
        let lampOn = try brightness(of: pane.beamOnImage, x: 350, y: 303)
        let lampOff = try brightness(of: pane.beamOffImage, x: 350, y: 303)
        #expect(abs(lampOn - lampOff) < 0.05)

        pane.toggleBeam(button)
        #expect(!pane.isBeamOn && button.image === pane.beamOffImage)
        #expect(cell.accessibilityValue() as? String == "Beam off" && button.accessibilityValue() as? String == "Beam off")
        #expect(cell.accessibilityLabel() == "Offstage icon")
        #expect(pane.lastToggleWasAnimated == true, "a crossfade while Reduce Motion is off")
        reduceMotion = true
        pane.toggleBeam(button)
        #expect(pane.isBeamOn && button.image === pane.beamOnImage)
        #expect(cell.accessibilityValue() as? String == "Beam on")
        #expect(pane.lastToggleWasAnimated == false, "no animation under Reduce Motion")
    }

    @Test("with keyboard focus, Space, Return and Enter click the icon")
    func beamKeys() throws {
        let pane = AboutSettingsPane(source: SettingsAboutSource(reducesMotion: { true }))
        let button = pane.iconButton
        button.keyDown(with: try keyEvent(" ", keyCode: 49))
        #expect(!pane.isBeamOn && pane.beamValue == "Beam off")
        button.keyDown(with: try keyEvent("\r", keyCode: 36))
        #expect(pane.isBeamOn && pane.beamValue == "Beam on")
        button.keyDown(with: try keyEvent("\u{3}", keyCode: 76))
        #expect(!pane.isBeamOn && button.cell?.accessibilityValue() as? String == "Beam off")
    }

    @Test("the beam is never stored: settings.json is untouched and the next window opens with the beam on")
    func beamNotPersisted() throws {
        let store = SettingsStore(stateDirectory: try aboutScratchState())
        let first = settingsWindow(store: store) { SettingsAboutSource(reducesMotion: { true }) }
        first.show(.about)
        let before = try Data(contentsOf: store.fileURL)
        first.about.toggleBeam(nil)
        #expect(!first.about.isBeamOn)
        #expect(try Data(contentsOf: store.fileURL) == before, "nothing about the beam was written")
        first.show(.general)
        first.show(.about)
        #expect(!first.about.isBeamOn, "the open window keeps it while it stays open")
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        #expect(!written.keys.contains { $0.lowercased().contains("beam") })
        #expect(Set(written.keys) == Set(try #require(try JSONSerialization.jsonObject(with: before) as? [String: Any]).keys))
        let second = settingsWindow(store: store) { SettingsAboutSource(reducesMotion: { true }) }
        #expect(second.pane == .about, "the pane is restored, as every pane is")
        #expect(second.about.isBeamOn && second.about.iconButton.cell?.accessibilityValue() as? String == "Beam on")
        #expect(second.about.iconButton.image === second.about.beamOnImage)
    }

    @Test("the license text and the notices open in the pane behind disclosures, and the window fits them, never shown")
    func disclosures() throws {
        let bundle = try standInBundle()
        let controller = settingsWindow(store: SettingsStore(stateDirectory: try aboutScratchState())) { SettingsAboutSource(bundle: bundle) }
        controller.show(.about)
        let pane = controller.about
        let window = controller.window
        #expect(pane.licenseScroll.isHidden && pane.noticesScroll.isHidden)
        #expect(pane.licenseButton.bezelStyle == .disclosure && pane.noticesButton.bezelStyle == .disclosure)
        #expect(pane.licenseButton.cell?.accessibilityLabel() == "License Text")
        #expect(pane.noticesButton.cell?.accessibilityLabel() == "License Texts and Notices")
        #expect(pane.licenseButton.cell?.accessibilityRole() == .disclosureTriangle)
        let closed = window.frame.height
        let top = window.frame.maxY

        pane.licenseButton.state = .on
        pane.disclosureToggled(pane.licenseButton)
        #expect(!pane.licenseScroll.isHidden && pane.noticesScroll.isHidden)
        let licenseOpen = window.frame.height
        #expect(licenseOpen > closed + 100, "the window grew to show the license text")
        #expect(window.frame.maxY == top, "its top edge stays put")
        pane.showNotices(true)
        #expect(window.frame.height > licenseOpen + 150)
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        #expect(!content.hasAmbiguousLayout)
        #expect(pane.noticesTextView.string == standInNotices)
        pane.showLicenseText(false)
        pane.showNotices(false)
        #expect(pane.licenseScroll.isHidden && pane.noticesScroll.isHidden)
        #expect(window.frame.height == closed)
        #expect(!window.isVisible && window.windowNumber <= 0)
    }

    @Test("each disclosure shows its title as visible text beside the triangle, and a click on the title works the triangle")
    func disclosureTitles() throws {
        let pane = AboutSettingsPane(source: SettingsAboutSource(bundle: try standInBundle()))
        let content = pane.view
        let host = NSView(frame: NSRect(origin: .zero, size: content.fittingSize))
        host.addSubview(content)
        host.layoutSubtreeIfNeeded()
        for (button, label, title) in [(pane.licenseButton, pane.licenseTitleLabel, "License Text"),
                                       (pane.noticesButton, pane.noticesTitleLabel, "License Texts and Notices")] {
            #expect(label.stringValue == title)
            #expect(label.isDescendant(of: content) && !label.isHidden && label.frame.width > 0 && label.frame.height > 0,
                    "\(title) is laid out and visible")
            #expect(label.textColor == .labelColor && label.font != nil)
            #expect(button.title.isEmpty && button.bezelStyle == .disclosure, "the triangle carries no text of its own")
            #expect(label.frame.minX >= button.frame.maxX - 0.5, "the title sits beside the triangle, after it")
            #expect(label.superview === button.superview, "in the same row")
            // VoiceOver reads the title once: the triangle's cell carries it and the label is out of the order.
            #expect(button.cell?.accessibilityLabel() == title && !label.isAccessibilityElement() && label.cell?.isAccessibilityElement() == false)
        }
        // The title is a click target too.
        #expect(pane.licenseTitleLabel.gestureRecognizers.contains { $0 is NSClickGestureRecognizer })
        #expect(pane.noticesTitleLabel.gestureRecognizers.contains { $0 is NSClickGestureRecognizer })
        pane.disclosureTitleClicked(try #require(pane.licenseTitleLabel.gestureRecognizers.first as? NSClickGestureRecognizer))
        #expect(pane.licenseButton.state == .on && !pane.licenseScroll.isHidden && pane.noticesScroll.isHidden)
        pane.disclosureTitleClicked(try #require(pane.licenseTitleLabel.gestureRecognizers.first as? NSClickGestureRecognizer))
        #expect(pane.licenseButton.state == .off && pane.licenseScroll.isHidden)
    }

    @Test("the credits table shows ten rows at once with a scroller that stays visible, and scrolls to the rest")
    func creditsListScrolls() throws {
        let pane = AboutSettingsPane(source: SettingsAboutSource(bundle: try standInBundle()))
        let scroll = try #require(pane.creditsTable.enclosingScrollView)
        let host = NSView(frame: NSRect(origin: .zero, size: pane.view.fittingSize))
        host.addSubview(pane.view)
        host.layoutSubtreeIfNeeded()
        let visible = scroll.contentView.bounds.height / (pane.creditsTable.rowHeight + pane.creditsTable.intercellSpacing.height)
        #expect(AboutSettingsPane.creditsVisibleRows == 10 && visible >= 9.5, "at least ten rows' worth of height: \(visible)")
        // Exactly ten whole rows under the header: the tenth ends at the bottom of what the scroll view shows.
        let tenth = pane.creditsTable.rect(ofRow: AboutSettingsPane.creditsVisibleRows - 1)
        #expect(abs(scroll.contentView.bounds.maxY - tenth.maxY) < 0.5, "shown to \(scroll.contentView.bounds.maxY), tenth row ends at \(tenth.maxY)")
        #expect(AboutCredits.all.count > AboutSettingsPane.creditsVisibleRows, "so the scroller is needed")
        #expect(scroll.hasVerticalScroller && !scroll.autohidesScrollers && scroll.scrollerStyle == .legacy)
    }

    @Test("every name and license shows whole: the License column fills what the Software column leaves, and nothing follows it")
    func creditsColumnsFit() throws {
        let pane = AboutSettingsPane(source: SettingsAboutSource())
        let table = pane.creditsTable
        let scroll = try #require(table.enclosingScrollView)
        let host = NSView(frame: NSRect(origin: .zero, size: pane.view.fittingSize))
        host.addSubview(pane.view)
        host.layoutSubtreeIfNeeded()
        #expect(table.style == .fullWidth)
        #expect(table.tableColumns[0].width == AboutSettingsPane.softwareColumnWidth)
        // The table is as wide as what the scroll view shows beside its legacy scroller: nothing scrolls sideways.
        let shown = scroll.contentView.bounds.width
        #expect(shown < SettingsLayout.contentWidth - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) + 0.5)
        #expect(abs(table.frame.width - shown) < 0.5, "table \(table.frame.width), shown \(shown)")
        // The last column runs to the table's trailing edge, so the header has no empty space (or divider) after it.
        let license = table.rect(ofColumn: 1)
        #expect(abs(license.maxX - table.bounds.width) < 0.5, "License ends at \(license.maxX) of \(table.bounds.width)")
        for row in 0..<pane.numberOfRows(in: table) {
            for column in 0..<2 {
                let field = try #require(pane.tableView(table, viewFor: table.tableColumns[column], row: row) as? NSTextField)
                let room = table.frameOfCell(atColumn: column, row: row).width
                #expect(field.intrinsicContentSize.width <= room, "\"\(field.stringValue)\" needs \(field.intrinsicContentSize.width), has \(room)")
            }
        }
    }

    @Test("nothing in the status menu or the fallback window names the app's version or offers About; no standard About panel")
    func nothingInTheMenu() throws {
        let menu = StatusMenu()
        menu.showSessions([SessionMenuRow(title: "Checkout", subtitle: "Cart", badge: .idle)])
        let fallback = FallbackMenuWindowController(menu: menu.menu) {}
        let titles = menu.titles + fallback.shownEntries().map(\.title) + fallback.actionButtons.map(\.title)
            + menu.menu.items.compactMap(\.toolTip)
        let versionPattern = try Regex(#"\d+\.\d+"#)
        for title in titles {
            #expect(!title.hasPrefix("About"), "\(title)")
            #expect(title != "Offstage", "no bare name row")
            #expect(!title.localizedCaseInsensitiveContains("version") && title.firstMatch(of: versionPattern) == nil, "\(title)")
        }
        #expect(!fallback.window.isVisible && fallback.window.windowNumber <= 0)
        // The standard About panel is never asked for, anywhere in the app's sources.
        let sources = repositoryRoot.appending(path: "Sources")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(!text.contains("orderFrontStandardAboutPanel"), "\(url.lastPathComponent)")
        }
    }
}
