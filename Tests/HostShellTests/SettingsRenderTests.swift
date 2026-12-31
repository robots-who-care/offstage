import AppKit
import Foundation
import Testing

@testable import HostShell

// Renders each Settings pane to PNG files, for a person to look at the layout without opening the window. It does
// nothing unless OFFSTAGE_RENDER_PANES names a folder:
//
//     OFFSTAGE_RENDER_PANES=/path/to/folder scripts/swiftpm.zsh test --filter SettingsRenderTests
//
// Each pane is built with stand-in sources (made-up accounts and folders; nothing contacts 1Password and nothing reads
// the person's own settings), laid out at its natural size with no window, and drawn with cacheDisplay(in:to:) at 2x in
// the light (aqua) and dark (darkAqua) appearances: general-light.png, general-dark.png, profiles-…, advanced-…,
// about-… (and about-open-… with both disclosures open, advanced-long-… with a scrolling list), and the help popovers' content as general-help-… (1Password) and profiles-help-… (folders).

/// A private state folder for the render, under the temporary directory: never the person's own.
private func renderScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-settings-render-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// The stand-in accounts' states, which a Check changes.
@MainActor
private final class RenderStates {
    var byAccount: [String: SettingsPasswords.State] = [
        "team.example.com": SettingsPasswords.State(kind: .ready),
        "ABCDEFGH12345678": SettingsPasswords.State(kind: .needsApproval, detail: "no approval yet"),
    ]
}

/// Fills its bounds with the window background color, as the Settings window does behind a pane.
private final class WindowBackground: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

/// Every table in `view`, depth first.
@MainActor
private func tables(in view: NSView) -> [NSTableView] {
    ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables(in:))
}

/// Draws `view` at its natural size into a PNG at `url`, in `appearance`, at 2x. Nothing goes on screen: the view is in
/// no window.
@MainActor
private func render(_ view: NSView, appearance: NSAppearance.Name, to url: URL) throws {
    let host = WindowBackground()
    host.appearance = NSAppearance(named: appearance)
    view.translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(view)
    defer { view.removeFromSuperview() }
    NSLayoutConstraint.activate([
        view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        view.topAnchor.constraint(equalTo: host.topAnchor),
        view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
    ])
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    host.layoutSubtreeIfNeeded()
    // With no window a table does not prepare the rows it shows by itself: ask it to, now that it has its frame, then
    // lay out again at the size that gives.
    for table in tables(in: host) {
        table.prepareContent(in: table.bounds)
    }
    let size = host.fittingSize
    host.frame = NSRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    let scale: CGFloat = 2
    let rep = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width * scale)), pixelsHigh: Int(ceil(size.height * scale)),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
        bitsPerPixel: 0))
    rep.size = size
    host.effectiveAppearance.performAsCurrentDrawingAppearance {
        host.cacheDisplay(in: host.bounds, to: rep)
    }
    let png = try #require(rep.representation(using: .png, properties: [:]))
    try png.write(to: url)
}

@MainActor
@Suite("Settings panes rendered to PNG files for review, only when OFFSTAGE_RENDER_PANES names a folder (ofs-d27)")
struct SettingsRenderTests {
    @Test("each pane at its natural size, off-screen with no window, in the light and dark appearances")
    func renderPanes() async throws {
        guard let folder = ProcessInfo.processInfo.environment["OFFSTAGE_RENDER_PANES"], !folder.isEmpty else { return }
        let output = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let states = RenderStates()
        let passwords = SettingsPasswordsSource(
            accounts: {
                SettingsPasswords.Accounts(rows: [.init(account: "team.example.com", label: "work", fileIndex: 0),
                                                  .init(account: "ABCDEFGH12345678", label: "personal", fileIndex: 1)])
            },
            saveAccounts: { _ in }, state: { states.byAccount[$0] ?? SettingsPasswords.State(kind: .notSetUp) },
            check: { account in
                states.byAccount[account] = SettingsPasswords.State(kind: .ready)
                return .listed(items: 12)
            },
            accountProblem: { _ in nil }, labelProblem: { _ in nil })
        let profiles = SettingsProfilesSource(
            map: {
                SettingsProfiles.Map(rows: [.init(folder: "~/Projects/site", profile: "site"),
                                            .init(folder: "~/Clients/example", profile: "example")], problems: [])
            },
            saveMap: { _ in },
            profiles: {
                [.init(storeKey: "name:site", name: "site", detail: "Named in the profile map", isUsedBySession: true),
                 .init(storeKey: "name:example", name: "example", detail: "Named in the profile map")]
            },
            validateName: { $0 }, nameRule: "the rule", storeKey: { "name:" + $0 }, chooseFolder: { _, chosen in chosen(nil) })
        let capabilities = [
            CapabilityMenuRow(title: "2 of 3 features usable", mark: .unavailable, detail: "Features built on private WebKit interfaces"),
            CapabilityMenuRow(title: "input.click", mark: .available, detail: "clicks"),
            CapabilityMenuRow(title: "input.hover", mark: .unprobed, detail: "hovers"),
            CapabilityMenuRow(title: "reader.extract (unavailable)", mark: .unavailable, detail: "missing"),
        ]
        let store = SettingsStore(stateDirectory: try renderScratchState())

        let general = GeneralSettingsPane(store: store, passwords: passwords) { _ in }
        // A finished Check, so the render shows a status with its Check line.
        general.passwords.table.selectRowIndexes([1], byExtendingSelection: false)
        general.passwords.check(row: 1)
        await general.passwords.lastCheck?.value
        // The panes are kept for the whole render: their tables' data sources are weak.
        let profilesPane = ProfilesSettingsPane(store: store, source: profiles) { _ in }
        let advanced = AdvancedSettingsPane(rows: { capabilities })
        let about = AboutSettingsPane(source: SettingsAboutSource())
        let help = SettingsHelpViewController(heading: PasswordsSettingsGroup.helpHeading, paragraphs: PasswordsSettingsGroup.helpParagraphs)
        let profilesHelp = SettingsHelpViewController(heading: ProfilesSettingsPane.foldersHelpHeading, paragraphs: ProfilesSettingsPane.foldersHelpParagraphs)
        let keepHelp = SettingsHelpViewController(heading: GeneralSettingsPane.keepHelpHeading, paragraphs: GeneralSettingsPane.keepHelpParagraphs)
        // A second About pane with both disclosures open, and an Advanced pane with a list long enough to scroll.
        let aboutOpen = AboutSettingsPane(source: SettingsAboutSource(licenseText: "MIT License\n\nPermission is hereby granted.", notices: "Notices\n\nThird-party texts."))
        aboutOpen.showLicenseText(true)
        aboutOpen.showNotices(true)
        let longList = [capabilities[0]] + (1...24).map { CapabilityMenuRow(title: "feature.\($0)", mark: $0 % 7 == 0 ? .unavailable : .available, detail: "d") }
        let advancedLong = AdvancedSettingsPane(rows: { longList })
        let panes: [(name: String, view: NSView)] = [
            ("general", general.view), ("profiles", profilesPane.view), ("advanced", advanced.view), ("about", about.view),
            ("about-open", aboutOpen.view), ("advanced-long", advancedLong.view),
            ("general-help", help.view), ("profiles-help", profilesHelp.view), ("keep-help", keepHelp.view),
        ]
        defer { withExtendedLifetime((general, profilesPane, advanced, about, help, profilesHelp, keepHelp, aboutOpen, advancedLong)) {} }
        for (name, view) in panes {
            for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let url = output.appending(path: "\(name)-\(suffix).png")
                try render(view, appearance: appearance, to: url)
                #expect(FileManager.default.fileExists(atPath: url.path))
            }
        }
    }
}
