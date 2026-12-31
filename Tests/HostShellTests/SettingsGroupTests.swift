import AppKit
import Foundation
import Testing

@testable import HostShell

extension PasswordsSettingsGroup {
    /// Whether + is enabled.
    var canAdd: Bool { addRemove.isEnabled(forSegment: Segment.add) }
    /// Whether − is enabled.
    var canRemove: Bool { addRemove.isEnabled(forSegment: Segment.remove) }

    /// What VoiceOver reads for a segment of + and −: the label of the segment's own accessibility element.
    func spokenLabel(ofSegment segment: Int) -> String? {
        let segments = addRemove.cell?.accessibilityChildren() ?? []
        guard segments.indices.contains(segment) else { return nil }
        return (segments[segment] as AnyObject).accessibilityLabel?() ?? nil
    }
}

/// A private state folder for one test, under the temporary directory: never the person's own.
private func groupScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-settings-group-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// A 1Password source with one made-up account; nothing contacts 1Password.
@MainActor
private func standInPasswords() -> SettingsPasswordsSource {
    SettingsPasswordsSource(
        accounts: { SettingsPasswords.Accounts(rows: [.init(account: "acct-one", label: "personal", fileIndex: 0)]) },
        saveAccounts: { _ in }, state: { _ in SettingsPasswords.State(kind: .needsApproval, detail: "no approval yet") },
        check: { _ in .listed(items: 0) }, accountProblem: { _ in nil }, labelProblem: { _ in nil })
}

/// Every text field in `view` that is not hidden (nor inside a hidden view), depth first.
@MainActor
private func shownFields(in view: NSView) -> [NSTextField] {
    guard !view.isHidden else { return [] }
    var found: [NSTextField] = []
    if let field = view as? NSTextField { found.append(field) }
    for subview in view.subviews { found += shownFields(in: subview) }
    return found
}

/// The height of one line of `field`'s font.
@MainActor
private func lineHeight(_ field: NSTextField) -> CGFloat {
    NSLayoutManager().defaultLineHeight(for: field.font ?? .systemFont(ofSize: NSFont.smallSystemFontSize))
}

/// The height of `field`'s text wrapped at its preferred width.
@MainActor
private func wrappedHeight(_ field: NSTextField) -> CGFloat {
    field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.preferredMaxLayoutWidth, height: 10_000)).height ?? 0
}

/// `view` laid out at its natural size, with no window.
@MainActor
private func laidOut(_ view: NSView) -> NSView {
    view.frame = NSRect(origin: .zero, size: view.fittingSize)
    view.layoutSubtreeIfNeeded()
    return view
}

@MainActor
@Suite("Settings: grouped rows, one-line notes and help popovers (ofs-d27)")
struct SettingsGroupTests {
    private func example(help: SettingsHelpButton? = nil) -> (group: SettingsGroup, toggle: NSSwitch, content: NSTextField) {
        let toggle = NSSwitch()
        let content = NSTextField(labelWithString: "Spanning content")
        let group = SettingsGroup(title: "Example", help: help, rows: [
            SettingsRow(title: "A setting", control: toggle, note: "One short line."),
            SettingsRow(content: content, note: "Under the content."),
            SettingsRow(title: "Another", control: NSPopUpButton()),
        ])
        return (group, toggle, content)
    }

    @Test("a group: its header, a rounded box in semantic colors, the rows in order with a separator between each two")
    func groupStructure() throws {
        let (group, toggle, content) = example()
        #expect(group.headerLabel?.stringValue == "Example")
        #expect(group.box.boxType == .custom && group.box.cornerRadius > 0)
        #expect(group.box.fillColor == .quaternarySystemFill && group.box.borderColor == .separatorColor)
        #expect(group.rows.map(\.title) == ["A setting", nil, "Another"])
        #expect(group.rows.map(\.kind) == [.setting, .content, .setting])
        #expect(group.separators.count == 2)
        let order = group.rowsStack.arrangedSubviews
        #expect(order.count == 5)
        #expect(order[0] === group.rows[0].view && order[2] === group.rows[1].view && order[4] === group.rows[2].view)
        #expect(order[1] === group.separators[0] && order[3] === group.separators[1])
        #expect(group.separators.allSatisfy { $0.boxType == .separator })
        #expect(group.rows[0].control === toggle && group.rows[1].control === content)
        #expect(group.rows[2].noteLabel == nil, "a note is optional")
        #expect(group.view.arrangedSubviews.last === group.box, "the header above the box")
    }

    @Test("a setting's title is on the left and its control on the right; the note sits under the title, small and gray")
    func rowLayout() throws {
        let (group, toggle, _) = example()
        _ = laidOut(group.view)
        #expect(!group.view.hasAmbiguousLayout)
        let row = group.rows[0]
        let title = try #require(row.titleLabel)
        let note = try #require(row.noteLabel)
        let titleFrame = title.convert(title.bounds, to: row.view)
        let noteFrame = note.convert(note.bounds, to: row.view)
        let controlFrame = toggle.convert(toggle.bounds, to: row.view)
        #expect(titleFrame.minX < SettingsGroup.rowInsets.left + 1)
        #expect(abs(controlFrame.maxX - (row.view.bounds.width - SettingsGroup.rowInsets.right)) < 1, "the control at the right")
        #expect(titleFrame.maxX < controlFrame.minX && noteFrame.maxX <= controlFrame.minX)
        #expect(abs(noteFrame.minX - titleFrame.minX) < 1, "the note under the title")
        #expect(note.font?.pointSize == NSFont.smallSystemFontSize)
        #expect(note.textColor == .secondaryLabelColor && title.textColor == .labelColor)
        // Every row fills the box's width inside its edge.
        let inside = try #require(group.box.contentView).frame
        #expect(abs(inside.width - SettingsGroup.rowWidth()) < 0.5)
        for row in group.rows {
            let frame = row.view.convert(row.view.bounds, to: group.box)
            #expect(abs(frame.width - inside.width) < 0.5 && abs(frame.minX - inside.minX) < 0.5, "\(frame) in \(inside)")
            #expect(frame.minY >= inside.minY - 0.5 && frame.maxY <= inside.maxY + 0.5, "\(frame) in \(inside)")
        }
    }

    @Test("the help button is the standard round one, labeled for what it explains on the view and on its cell")
    func helpButton() throws {
        let help = SettingsHelpButton(topic: "examples", heading: "About examples", paragraphs: ["First.", "Second."])
        let (group, _, _) = example(help: help)
        #expect(help.bezelStyle == .helpButton)
        #expect(help.accessibilityLabel() == "Help for examples")
        #expect(help.cell?.accessibilityLabel() == "Help for examples")
        #expect(help.isDescendant(of: group.view) && !help.isDescendant(of: group.box), "in the header")
        #expect(group.helpButtons.count == 1 && group.helpButtons.first === help)
        #expect(help.target === help && help.action == #selector(SettingsHelpButton.showHelp(_:)))
    }

    @Test("a click builds the popover (never before), transient, with the heading and the paragraphs; nothing is shown")
    func helpPopover() throws {
        let help = SettingsHelpButton(topic: "examples", heading: "About examples", paragraphs: ["First.", "Second."])
        var presented: [(NSPopover, NSButton)] = []
        help.presentHelp = { presented.append(($0, $1)) }
        #expect(help.popover == nil, "nothing is built before the person asks")
        help.showHelp(help)
        let popover = try #require(help.popover)
        #expect(presented.count == 1 && presented[0].0 === popover && presented[0].1 === help)
        #expect(popover.behavior == .transient)
        #expect(!popover.isShown, "the stand-in showed nothing")
        let controller = try #require(help.helpController)
        #expect(controller.texts == ["About examples", "First.", "Second."])
        let body = try #require(controller.labels.last)
        #expect(body.preferredMaxLayoutWidth == SettingsHelpViewController.textWidth, "the paragraphs wrap")
        #expect(popover.contentSize == controller.preferredContentSize, "the popover takes the measured size")
        #expect(popover.contentSize.width > 0 && popover.contentSize.height > 0)
        help.showHelp(nil)
        #expect(presented.count == 2 && presented[1].0 === popover, "the same popover each time")
        help.closeHelp()
    }

    /// Every help the panes show, plus a long heading and paragraph that need several lines.
    private static let allHelp: [(heading: String?, paragraphs: [String])] = [
        (GeneralSettingsPane.keepHelpHeading, GeneralSettingsPane.keepHelpParagraphs),
        (GeneralSettingsPane.quitWarningHelpHeading, GeneralSettingsPane.quitWarningHelpParagraphs),
        (PasswordsSettingsGroup.helpHeading, PasswordsSettingsGroup.helpParagraphs),
        (PasskeysSettingsGroup.helpHeading, PasskeysSettingsGroup.helpParagraphs),
        (ProfilesSettingsPane.foldersHelpHeading, ProfilesSettingsPane.foldersHelpParagraphs),
        (ProfilesSettingsPane.toolsHelpHeading, ProfilesSettingsPane.toolsHelpParagraphs),
        ("A heading long enough that it has to wrap onto a second line at the popover's width",
         [String(repeating: "A paragraph that runs on for a while. ", count: 12), "Short."]),
        (nil, ["No heading, one paragraph."]),
    ]

    @Test("every help popover holds its whole heading and every paragraph: fixed widths, wrapping heading, nothing clipped (ofs-xmo)")
    func helpNeverClips() throws {
        let width = SettingsHelpViewController.textWidth
        let inset = SettingsHelpViewController.inset
        for help in Self.allHelp {
            let controller = SettingsHelpViewController(heading: help.heading, paragraphs: help.paragraphs)
            let content = controller.view
            let size = controller.preferredContentSize
            #expect(size.width == width + 2 * inset, "the content is exactly the text width plus the insets")
            #expect(content.constraints.contains {
                $0.firstItem === content && $0.firstAttribute == .width && $0.priority == .required && $0.constant == size.width
            }, "a required width, so the popover cannot lay the text out narrower than it was measured")
            #expect(content.fittingSize == size, "the constraints alone give the measured size")
            #expect(controller.labels.count == help.paragraphs.count + (help.heading == nil ? 0 : 1))
            // Lay out at the size the popover is given, then check every label against its text.
            content.frame = NSRect(origin: .zero, size: size)
            content.layoutSubtreeIfNeeded()
            for label in controller.labels {
                let frame = label.convert(label.bounds, to: content)
                // The width constraint holds the alignment rectangle; a label's frame adds its cell's small side insets.
                let aligned = label.alignmentRect(forFrame: label.frame)
                #expect(abs(aligned.width - width) < 0.5, "\(label.stringValue.prefix(30)): wraps at the text width")
                #expect(content.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(label.stringValue.prefix(30)): inside the content")
                let cell = try #require(label.cell)
                let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: frame.width, height: .greatestFiniteMagnitude)).height
                #expect(needed <= frame.height + 0.5, "\(label.stringValue.prefix(30)): every line shows (needs \(needed), has \(frame.height))")
            }
            if let heading = help.heading {
                let field = try #require(controller.labels.first)
                #expect(field.stringValue == heading && field.lineBreakMode == .byWordWrapping, "the heading wraps too")
            }
        }
    }
}

@MainActor
@Suite("Settings: the General pane in groups of rows (ofs-d27)")
struct GeneralPaneGroupsTests {
    private func pane(passwords: SettingsPasswordsSource? = standInPasswords()) throws -> GeneralSettingsPane {
        GeneralSettingsPane(store: SettingsStore(stateDirectory: try groupScratchState()), passwords: passwords) { _ in }
    }

    @Test("a Sessions group (the keep time, then Ask before quitting), a 1Password group with the accounts table, then Agent passkeys")
    func groupsInOrder() throws {
        let pane = try pane()
        #expect(pane.groups.map(\.title) == ["Sessions", "1Password", "Agent passkeys"])
        let stack = try #require(pane.view as? NSStackView)
        let sessionsIndex = try #require(stack.arrangedSubviews.firstIndex { $0 === pane.sessions.view })
        let passwordsIndex = try #require(stack.arrangedSubviews.firstIndex { $0 === pane.passwords.view })
        let passkeysIndex = try #require(stack.arrangedSubviews.firstIndex { $0 === pane.passkeys.view })
        #expect(sessionsIndex < passwordsIndex && passwordsIndex < passkeysIndex)
        #expect(pane.sessions.rows.map(\.title) == ["Keep detached sessions", "Ask before quitting"])
        #expect(pane.sessions.rows[0].control === pane.keepPopUp && pane.sessions.rows[1].control === pane.quitWarningSwitch)
        #expect(pane.sessions.rows.map { $0.noteLabel?.stringValue } == [
            "How long tabs stay open after Claude Code disconnects.", "Only when sessions are connected.",
        ])
        #expect(pane.sessions.separators.count == 1)

        let passwords = pane.passwords.group
        #expect(passwords.rows.count == 1 && passwords.rows[0].kind == .content)
        #expect(passwords.rows[0].noteLabel?.stringValue == "Accounts are searched together.")
        #expect(passwords.help === pane.passwords.help)
        #expect(pane.passwords.table.tableColumns.map(\.title) == ["Email", "Short name", "Status"])
        #expect(pane.passwords.tableArea.isDescendant(of: passwords.box))
        // + and − below the table at the leading end, Check at the trailing end.
        #expect(pane.passwords.buttonsStrip.views(in: .leading) == [pane.passwords.addRemove])
        #expect(pane.passwords.buttonsStrip.views(in: .trailing) == [pane.passwords.checkButton])
        let content = try #require(passwords.rows[0].control as? NSStackView)
        let tableIndex = try #require(content.arrangedSubviews.firstIndex { $0 === pane.passwords.tableArea })
        let stripIndex = try #require(content.arrangedSubviews.firstIndex { $0 === pane.passwords.buttonsStrip })
        #expect(tableIndex < stripIndex)
        #expect(pane.passwords.addRemove.segmentCount == 2)
        #expect(pane.passwords.spokenLabel(ofSegment: PasswordsSettingsGroup.Segment.add) == "Add a 1Password account")
        #expect(pane.passwords.spokenLabel(ofSegment: PasswordsSettingsGroup.Segment.remove) == "Remove account 1", "the selected account")
    }

    @Test("each setting keeps one short gray line at most, and each line fits on one line")
    func oneLineNotes() throws {
        let controller = SettingsWindowController(source: SettingsWindowSource(
            store: SettingsStore(stateDirectory: try groupScratchState()), profiles: nil, passwords: standInPasswords(),
            capabilityRows: { [] })) {}
        controller.show(.general, remember: false)
        let pane = controller.general
        let content = try #require(controller.window.contentView)
        content.layoutSubtreeIfNeeded()
        let notes = pane.groups.flatMap(\.rows).compactMap(\.noteLabel)
        #expect(notes.map(\.stringValue) == [GeneralSettingsPane.keepNote, GeneralSettingsPane.quitWarningNote,
                                             PasswordsSettingsGroup.note, PasskeysSettingsGroup.note])
        for note in notes {
            #expect(note.textColor == .secondaryLabelColor && note.font?.pointSize == NSFont.smallSystemFontSize)
            #expect(note.preferredMaxLayoutWidth > 0)
            #expect(wrappedHeight(note) < 1.5 * lineHeight(note), "\(note.stringValue) wraps")
            #expect(note.frame.height < 1.5 * lineHeight(note), "\(note.stringValue) is laid out on more than one line")
        }
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }

    @Test("the old paragraphs are gone: no long explanation shows in the pane, and the setup steps only in help")
    func oldParagraphsGone() throws {
        let pane = try pane()
        let shown = shownFields(in: laidOut(pane.view)).map(\.stringValue)
        let joined = shown.joined(separator: "\n")
        for old in [
            "When Claude Code exits or disconnects", "so the agent finds its tabs again", "Quitting Offstage closes the pages",
            "Logging out, restarting and shutting down never ask", "Offstage fills sign-ins from every 1Password account",
            "Warn before quitting while sessions are connected", "Keep detached sessions for:", PasswordsSettingsGroup.whereEmailsShow,
            "approve Offstage, once for each account",
        ] {
            #expect(!joined.contains(old), "\(old)")
        }
        // Only short words show: titles, notes, column words, the account's own fields and its state line.
        #expect(shown.allSatisfy { $0.count <= 60 }, "\(shown.filter { $0.count > 60 })")
    }

    @Test("the 1Password help button: labeled for VoiceOver on the view and the cell; its popover holds the setup steps")
    func passwordsHelp() throws {
        let pane = try pane()
        let help = pane.passwords.help
        #expect(help.bezelStyle == .helpButton)
        #expect(help.accessibilityLabel() == "Help for 1Password accounts")
        #expect(help.cell?.accessibilityLabel() == "Help for 1Password accounts")
        #expect(help.isDescendant(of: pane.view))
        #expect(help.popover == nil)
        var presented = 0
        help.presentHelp = { _, _ in presented += 1 }
        help.showHelp(help)
        #expect(presented == 1)
        let texts = try #require(help.helpController?.texts)
        #expect(texts == [PasswordsSettingsGroup.helpHeading] + PasswordsSettingsGroup.helpParagraphs)
        let steps = texts.joined(separator: "\n")
        for words in ["Settings > Developer", "Integrate with 1Password SDKs", "Click +", "the account's email",
                      PasswordsSettingsGroup.whereEmailsShow, "Click Check", "approve Offstage, once for each account", "short name",
                      "sign-in choices"] {
            #expect(steps.contains(words), "\(words)")
        }
        for old in ["sidebar", "name or ID", "press Return"] {
            #expect(!steps.contains(old), "\(old)")
        }
        #expect(help.popover?.behavior == .transient && help.popover?.isShown == false)
        pane.closeHelp()
    }

    @Test("the keep time and the quit switch each have a help button on their row with the longer guidance")
    func sessionsHelp() throws {
        let pane = try pane()
        let keep = try #require(pane.keepRow.help)
        let quit = try #require(pane.quitWarningRow.help)
        #expect(pane.sessions.help == nil && pane.sessions.helpButtons.map(ObjectIdentifier.init) == [keep, quit].map(ObjectIdentifier.init))
        for (help, label) in [(keep, "Help for keeping detached sessions"), (quit, "Help for asking before quitting")] {
            #expect(help.bezelStyle == .helpButton && help.isDescendant(of: pane.sessions.box), "on the row, inside the box")
            #expect(help.accessibilityLabel() == label && help.cell?.accessibilityLabel() == label)
            #expect(help.popover == nil, "built only on a click")
            help.presentHelp = { _, _ in }
            help.showHelp(help)
        }
        #expect(keep.helpController?.texts == [GeneralSettingsPane.keepHelpHeading] + GeneralSettingsPane.keepHelpParagraphs)
        #expect(quit.helpController?.texts == [GeneralSettingsPane.quitWarningHelpHeading] + GeneralSettingsPane.quitWarningHelpParagraphs)
        let keepText = GeneralSettingsPane.keepHelpParagraphs.joined(separator: " ")
        // A change reaches the sessions detached already (the sweeper recomputes their end), so the help says so.
        for words in ["finds its tabs again", "the session ends", "applies at once", "already detached"] {
            #expect(keepText.contains(words), "\(words)")
        }
        let quitText = GeneralSettingsPane.quitWarningHelpParagraphs.joined(separator: " ")
        for words in ["closes the pages of every connected Claude Code session", "starts again on an agent's next browser call",
                      "Don't ask again", "Logging out, restarting and shutting down never ask"] {
            #expect(quitText.contains(words), "\(words)")
        }
        // The guidance stays out of the pane itself: only the two short notes show there.
        let shown = shownFields(in: laidOut(pane.view)).map(\.stringValue).joined(separator: "\n")
        for paragraph in GeneralSettingsPane.keepHelpParagraphs + GeneralSettingsPane.quitWarningHelpParagraphs {
            #expect(!shown.contains(paragraph), "\(paragraph)")
        }
        pane.closeHelp()
    }

    @Test("VoiceOver: the pop-up and the switch carry their row's words, with the note as help")
    func voiceOver() throws {
        let pane = try pane()
        #expect(pane.keepPopUp.accessibilityLabel() == "Keep detached sessions for")
        #expect(pane.keepPopUp.accessibilityHelp() == GeneralSettingsPane.keepNote)
        #expect(pane.quitWarningSwitch.accessibilityLabel() == "Ask before quitting")
        #expect(pane.quitWarningSwitch.accessibilityHelp() == GeneralSettingsPane.quitWarningNote)
        #expect(pane.quitWarningSwitch.accessibilityTitleUIElement() as? NSTextField === pane.quitWarningRow.titleLabel)
        #expect(pane.passwords.table.accessibilityLabel() == "1Password accounts")
    }

    @Test("without an account the empty table says how to add one; without the app's source the table is not offered")
    func emptyAndUnavailable() throws {
        let empty = try pane(passwords: SettingsPasswordsSource(
            accounts: { SettingsPasswords.Accounts(rows: []) }, saveAccounts: { _ in }, state: { _ in SettingsPasswords.State(kind: .notSetUp) },
            check: { _ in .listed(items: 0) }, accountProblem: { _ in nil }, labelProblem: { _ in nil }))
        #expect(!empty.passwords.noAccountsLabel.isHidden && empty.passwords.noAccountsLabel.isDescendant(of: empty.passwords.tableArea))
        #expect(empty.passwords.noAccountsLabel.stringValue == PasswordsSettingsGroup.noAccounts)
        #expect(!empty.passwords.canRemove && !empty.passwords.checkButton.isEnabled && empty.passwords.canAdd)

        let unavailable = try pane(passwords: nil)
        #expect(unavailable.passwords.tableArea.isHidden && unavailable.passwords.buttonsStrip.isHidden)
        #expect(!unavailable.passwords.problem.isHidden && unavailable.passwords.problem.stringValue == PasswordsSettingsGroup.unavailableText)
    }

    @Test("in the window the pane lays out unambiguously at the window's width, the groups the content width, never shown")
    func windowLayout() throws {
        let controller = SettingsWindowController(source: SettingsWindowSource(
            store: SettingsStore(stateDirectory: try groupScratchState()), profiles: nil, passwords: standInPasswords(),
            capabilityRows: { [] })) {}
        controller.show(.general, remember: false)
        let content = try #require(controller.window.contentView)
        content.layoutSubtreeIfNeeded()
        #expect(!content.hasAmbiguousLayout)
        for group in controller.general.groups {
            #expect(abs(group.box.frame.width - SettingsLayout.contentWidth) < 0.5, "\(group.title ?? "")")
        }
        let passwords = controller.general.passwords
        // The table is as tall as its header and its rows with the style's padding: nothing scrolls, nothing is cut off.
        #expect(passwords.tableScroll.documentVisibleRect.maxY >= passwords.table.intrinsicContentSize.height - 0.5)
        #expect(passwords.tableScroll.documentVisibleRect.maxY >= passwords.table.rect(ofRow: 0).maxY)
        // A Check line under a state line makes the row taller, and the table with it.
        let before = passwords.tableScroll.frame.height
        passwords.check(row: 0)
        content.layoutSubtreeIfNeeded()
        #expect(passwords.tableScroll.frame.height > before)
        #expect(passwords.tableScroll.documentVisibleRect.maxY >= passwords.table.intrinsicContentSize.height - 0.5)
        controller.show(.profiles, remember: false)
        controller.show(.general, remember: false)
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }
}
