import AppKit
import Foundation
import Testing

@testable import HostShell

/// Runs the main run loop in its default mode, a little at a time, until `done` or about a second has passed. The row
/// sends its action on the turn after a click ends the menu's tracking; nothing is shown.
@MainActor
private func turnRunLoop(until done: () -> Bool) {
    for _ in 0..<100 where !done() {
        _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
    }
}

/// A key-down event for ⌘ and `key`, made in memory and handed straight to a menu; nothing is posted.
private func commandKey(_ key: String, keyCode: UInt16) throws -> NSEvent {
    try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
        characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode))
}

/// Lets the changes the menu put off to the run loop's next turn happen, as its tracking loop would.
@MainActor
private func flush() {
    for _ in 0..<3 { _ = CFRunLoopRunInMode(.defaultMode, 0.001, true) }
}

/// The titles of the items a person sees, separators as "-".
@MainActor
private func visibleTitles(_ menu: StatusMenu) -> [String] {
    menu.menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.title }
}

/// An assistive technology monitor whose state changes with no announcement, as Voice Control's and Full Keyboard
/// Access's do.
@MainActor
private final class SilentAssistiveTechnologyMonitor: AssistiveTechnologyMonitoring {
    var running: Set<AssistiveTechnology> = []
    func onChange(_ handler: @escaping @MainActor () -> Void) {}
}

@MainActor
@Suite("Status menu: no name or version, Settings and Quit as an icon row (ofs-ml8.29)")
struct StatusMenuLayoutTests {
    @Test("the menu is the sessions, a separator, the icon row, then the hidden Pause Agents, Settings… and Quit Offstage")
    func layout() throws {
        let menu = StatusMenu()
        #expect(menu.titles == ["No sessions", "-", StatusMenuActionRow.itemTitle, "Pause Agents", "Settings…", "Quit Offstage"])
        menu.showSessions([
            SessionMenuRow(title: "Checkout", subtitle: nil, badge: .idle),
            SessionMenuRow(title: "Docs", subtitle: "Guide", badge: .driving),
        ])
        #expect(menu.titles == ["Sessions", "Checkout", "Docs", "-", StatusMenuActionRow.itemTitle, "Pause Agents", "Settings…", "Quit Offstage"])
        #expect(menu.menu.minimumWidth == 400 && !menu.menu.showsStateColumn, "a set width, no check-mark column at the top level")
        #expect(!menu.titles.contains { $0.hasPrefix("Offstage") }, "no app name or version heading")
        let rowItem = try #require(menu.menu.items.first { $0.view is StatusMenuActionRow })
        #expect(rowItem.view === menu.actionRow)
        #expect(!rowItem.isHidden && rowItem.action == nil)
        #expect(menu.menu.items.filter(\.isHidden).map(\.title) == ["Pause Agents", "Settings…", "Quit Offstage"])
        #expect(menu.actionRow.window == nil, "building the menu shows nothing")
    }

    @Test("the hidden items keep ⌘, and ⌘Q and allow them while hidden; ⌘, handed to the menu opens Settings")
    func hiddenKeyEquivalents() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        let settings = try #require(menu.menu.items.first { $0.title == "Settings…" })
        let quit = try #require(menu.menu.items.last)
        #expect(quit.title == "Quit Offstage")
        for item in [settings, quit] {
            #expect(item.isHidden && item.allowsKeyEquivalentWhenHidden, "\(item.title)")
            #expect(item.keyEquivalentModifierMask == .command, "\(item.title)")
        }
        #expect(settings.keyEquivalent == "," && quit.keyEquivalent == "q")
        // ⌘, handed to the menu as an open menu gets it; ⌘Q is never sent, since it would end the test run. A menu that
        // is not tracking answers a hidden item's shortcut with the flag off as well (seen on macOS 27.3), so whether
        // the flag carries the shortcuts while the menu is open is a check in the live menu.
        var chosen = 0
        menu.onSettings = { chosen += 1 }
        let comma = try commandKey(",", keyCode: 43)
        #expect(menu.menu.performKeyEquivalent(with: comma))
        #expect(chosen == 1)
    }

    @Test("the row has a circled pause, a gear and a circled ✕, each with its label, tooltip and template symbol in the secondary color")
    func rowButtons() throws {
        let menu = StatusMenu()
        let row = menu.actionRow
        #expect(row.controls.map(\.action.symbolName) == ["pause.circle", "gearshape", "xmark.circle"])
        #expect(row.controls.allSatisfy { NSImage(systemSymbolName: $0.action.symbolName, accessibilityDescription: nil) != nil })
        let buttons = row.controls.map(\.button)
        #expect(buttons.map { $0.accessibilityLabel() ?? "" } == ["Pause Agents", "Settings…", "Quit Offstage"])
        #expect(buttons.map { $0.toolTip ?? "" } == ["Pause Agents (actions are refused until you resume; reading still works)",
                                                     "Settings… (⌘,)", "Quit Offstage (⌘Q)"])
        for button in buttons {
            let label = button.accessibilityLabel() ?? ""
            #expect(button.accessibilityRole() == .button, "\(label)")
            let image = try #require(button.image, "\(label) has its symbol")
            #expect(image.isTemplate && image.accessibilityDescription == label, "\(label)")
            #expect(button.imagePosition == .imageOnly, "\(label): \(button.imagePosition.rawValue)")
            #expect(button.title.isEmpty, "\(label): \(button.title)")
            #expect(button.contentTintColor == .secondaryLabelColor, "\(label)")
            #expect(button.isBordered && button.showsBorderOnlyWhileMouseInside, "\(label): a border only under the pointer")
        }
        // The buttons send the hidden items' actions.
        #expect(row.controls.map(\.item) == Array(menu.menu.items.suffix(3)))
        #expect(row.controls.first?.item === menu.pauseItem)
    }

    @Test("the row is a menu item's height, follows the menu's width, and keeps its buttons at the trailing edge")
    func rowLayout() throws {
        let row = StatusMenu().actionRow
        #expect(row.frame.height == StatusMenuActionRow.height)
        #expect(row.autoresizingMask.contains(.width))
        for width: CGFloat in [row.frame.width, 260] {
            row.setFrameSize(NSSize(width: width, height: StatusMenuActionRow.height))
            row.layoutSubtreeIfNeeded()
            #expect(!row.hasAmbiguousLayout)
            let frames = row.controls.map { row.convert($0.button.bounds, from: $0.button) }
            let pause = try #require(frames.first), gear = frames[1], quit = try #require(frames.last)
            #expect(abs(quit.maxX - (width - StatusMenuActionRow.edgeInset)) < 0.5, "Quit sits at the trailing edge at \(width)")
            #expect(pause.maxX <= gear.minX && gear.maxX <= quit.minX, "pause, then the gear, then Quit")
            #expect(pause.minX >= StatusMenuActionRow.edgeInset - 0.5, "the buttons fit at \(width)")
            for frame in frames {
                #expect(abs(frame.midY - StatusMenuActionRow.height / 2) < 0.5)
                #expect(frame.size == StatusMenuActionRow.buttonSize)
            }
        }
    }

    @Test("a click on the gear ends the menu's tracking, then opens Settings on the run loop's next turn")
    func gearOpensSettings() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        var chosen = 0
        menu.onSettings = { chosen += 1 }
        let gear = try #require(menu.actionRow.controls.first { $0.action == .settings }?.button)
        #expect(gear.target === menu.actionRow)
        // The selector is the row's own method, not NSObject's performSelector: (see MenuItemAction).
        #expect(gear.action.map(NSStringFromSelector) == "chooseControl:")
        #expect(menu.actionRow.enclosingMenuItem?.menu === menu.menu)
        // As a click does: the button's action to its target, through the application object.
        #expect(NSApplication.shared.sendAction(try #require(gear.action), to: gear.target, from: gear))
        #expect(chosen == 0, "not inside the menu's tracking")
        turnRunLoop { chosen > 0 }
        #expect(chosen == 1)
        withExtendedLifetime(menu) {}
    }

    @Test("the quit button sends the hidden Quit item's action, which runs the shell's person's Quit (ofs-aua), never terminate(_:) directly")
    func quitRunsPersonQuit() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        let quit = try #require(menu.actionRow.controls.last)
        #expect(quit.action == .quit)
        #expect(quit.button.target === menu.actionRow)
        #expect(quit.button.action.map(NSStringFromSelector) == "chooseControl:")
        #expect(quit.item === menu.menu.items.last)
        #expect(quit.item.action.map(NSStringFromSelector) == "runClosureAction:")
        #expect(quit.item.action != #selector(NSApplication.terminate(_:)))
        #expect(quit.item.target is MenuClosureAction && quit.item.target !== NSApp)
        #expect(quit.item.representedObject as AnyObject === quit.item.target as AnyObject, "the item keeps its target alive")
        // Unset, Quit does nothing; set, choosing it (or ⌘Q while the menu is open) runs the handler. Nothing terminates.
        menu.menu.performActionForItem(at: menu.menu.items.count - 1)
        var chosen = 0
        menu.onQuit = { chosen += 1 }
        menu.menu.performActionForItem(at: menu.menu.items.count - 1)
        #expect(chosen == 1)
        withExtendedLifetime(menu) {}
    }

    @Test("outside a menu a button sends its item's action at once, whatever that action is")
    func sendsTheItemsAction() throws {
        _ = NSApplication.shared
        let stand = MenuClosureAction()
        var sent = 0
        stand.body = { sent += 1 }
        let item = NSMenuItem(title: "Quit Offstage", action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "")
        item.target = stand
        let row = StatusMenuActionRow([(.quit, item)])
        #expect(row.enclosingMenuItem == nil)
        row.chooseControl(try #require(row.controls.first?.button))
        #expect(sent == 1)
        withExtendedLifetime(stand) {}
    }

    @Test("the fallback window has no name or version, shows Pause Agents, Settings… and Quit as buttons, and no control for the row")
    func fallbackEntries() throws {
        let menu = StatusMenu()
        let entries = StatusMenuEntry.entries(of: menu.menu)
        #expect(entries.map(\.title) == [SessionMenuItems.emptyTitle, "", "Pause Agents", "Settings…", "Quit Offstage"])
        #expect(entries.map(\.kind) == [.text, .separator, .action, .action, .action])
        #expect(entries.first?.subtitle == "Sessions appear when Claude Code uses Offstage's browser tools.",
                "the empty menu's drawn item is copied as its words (ofs-xjx)")
        #expect(!entries.contains { $0.title == StatusMenuActionRow.itemTitle || $0.title.hasPrefix("Offstage") })
        let controller = FallbackMenuWindowController(menu: menu.menu) {}
        #expect(controller.shownEntries() == entries)
        #expect(controller.actionButtons.map(\.title) == ["Pause Agents", "Settings…", "Quit Offstage"])
        #expect(controller.actionButtons.allSatisfy { !$0.isHidden && $0.isEnabled })
        var pending = [try #require(controller.window.contentView)]
        while let view = pending.popLast() {
            #expect(!(view is StatusMenuActionRow), "the window does not copy the row")
            pending.append(contentsOf: view.subviews)
        }
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }
}

@MainActor
@Suite("Status menu: Pause Agents (ofs-ml8.13, ofs-1q4)")
struct PauseMenuTests {
    @Test("one changeable item: Pause Agents, then Resume Agents while paused, its VoiceOver label and tooltip following the title")
    func titleAndLabel() throws {
        let menu = StatusMenu()
        let item = menu.pauseItem
        #expect(!menu.showsPaused)
        #expect(item.title == "Pause Agents" && item.accessibilityLabel() == "Pause Agents")
        #expect(item.toolTip == "Pause Agents (actions are refused until you resume; reading still works)")
        #expect(item.isEnabled && item.isHidden && item.keyEquivalent.isEmpty, "hidden behind the row's button, no shortcut")
        #expect(item.image != nil, "the design's pause icon (ofs-l9d)")
        menu.showPaused(true)
        #expect(menu.showsPaused)
        #expect(item.title == "Resume Agents" && item.accessibilityLabel() == "Resume Agents")
        #expect(item.toolTip == "Resume Agents")
        #expect(menu.titles.filter { ["Pause Agents", "Resume Agents"].contains($0) } == ["Resume Agents"], "one item whose title changes, never two")
        menu.showPaused(false)
        #expect(item.title == "Pause Agents" && item.accessibilityLabel() == "Pause Agents")
        #expect(StatusMenu.pauseTitle == "Pause Agents" && StatusMenu.resumeTitle == "Resume Agents")
    }

    @Test("no row of its own: it follows the icon row, before Settings… and Quit Offstage, as the sessions change")
    func place() throws {
        let menu = StatusMenu()
        menu.showSessions([SessionMenuRow(title: "Checkout", subtitle: nil, badge: .idle)])
        let index = try #require(menu.menu.items.firstIndex { $0 === menu.pauseItem })
        #expect(menu.menu.items[index - 1].view === menu.actionRow)
        #expect(menu.menu.items[index - 2].isSeparatorItem && menu.menu.items[index - 3].title == "Checkout")
        #expect(Array(menu.menu.items.suffix(3)) == [menu.pauseItem, menu.settingsItem, menu.quitItem])
        #expect(menu.menu.items.filter(\.isSeparatorItem).count == 1, "no separator group of its own")
        menu.showSessions([])
        #expect(menu.menu.items.firstIndex { $0 === menu.pauseItem } == 3, "after the empty menu, its separator and the row")
    }

    @Test("the row's pause button becomes a tinted circled play reading Resume Agents while paused, and back")
    func rowButton() throws {
        let menu = StatusMenu()
        let row = menu.actionRow
        let control = try #require(row.controls.first)
        #expect(control.item === menu.pauseItem)
        #expect(control.action == .pause && control.button.accessibilityLabel() == "Pause Agents")
        #expect(control.button.contentTintColor == .secondaryLabelColor && control.button.showsBorderOnlyWhileMouseInside)
        #expect(menu.rowItem.title == "Pause, Settings and Quit")
        menu.showPaused(true)
        let paused = try #require(row.controls.first)
        #expect(paused.action == .resume && paused.action.symbolName == "play.circle" && paused.item === menu.pauseItem)
        #expect(paused.button.accessibilityLabel() == "Resume Agents" && paused.button.toolTip == "Resume Agents")
        #expect(paused.button.contentTintColor == .controlAccentColor, "tinted while paused")
        #expect(!paused.button.showsBorderOnlyWhileMouseInside, "its border shows all the time")
        #expect(paused.button.image?.accessibilityDescription == "Resume Agents")
        #expect(menu.rowItem.title == "Resume, Settings and Quit")
        #expect(row.controls.map(\.action.symbolName) == ["play.circle", "gearshape", "xmark.circle"], "the other two stay")
        menu.showPaused(false)
        #expect(row.controls.first?.action == .pause && row.controls.first?.button.contentTintColor == .secondaryLabelColor)
        #expect(menu.rowItem.title == "Pause, Settings and Quit")
    }

    @Test("'Agents paused' shows just before the Resume button while paused and sessions are listed, never in the empty menu")
    func pausedNote() throws {
        let menu = StatusMenu()
        let note = menu.actionRow.pausedNote
        #expect(note.stringValue == "Agents paused" && note.isHidden)
        #expect(!note.isAccessibilityElement(), "VoiceOver hears it in the button's label and the row's name")
        menu.showPaused(true)
        #expect(note.isHidden, "the empty menu says it itself")
        #expect(menu.sessionTitles == ["Agents are paused"])
        menu.showSessions([SessionMenuRow(title: "Checkout", subtitle: nil, badge: .paused)])
        #expect(!note.isHidden)
        let row = menu.actionRow
        row.setFrameSize(NSSize(width: StatusMenuCard.menuWidth, height: StatusMenuActionRow.height))
        row.layoutSubtreeIfNeeded()
        #expect(!row.hasAmbiguousLayout)
        // Auto Layout places the label's alignment rectangle, whose edge is its text's.
        let frame = note.alignmentRect(forFrame: note.frame)
        let pause = try #require(row.controls.first?.button)
        let resume = row.convert(pause.bounds, from: pause)
        #expect(abs(frame.maxX - (resume.minX - StatusMenuActionRow.noteGap)) < 0.5, "beside the Resume button: \(frame), \(resume)")
        #expect(frame.minX > StatusMenuCard.menuWidth / 2, "not at the row's leading edge: \(frame)")
        #expect(note.alignment == .right && note.lineBreakMode == .byTruncatingHead, "toward the button; a long note loses its start")
        #expect(note.textColor == .secondaryLabelColor)
        // Right to left, the row mirrors: the buttons at the left edge, the note on their right, still beside Resume.
        row.userInterfaceLayoutDirection = .rightToLeft
        row.layoutSubtreeIfNeeded()
        #expect(!row.hasAmbiguousLayout)
        let mirrored = note.alignmentRect(forFrame: note.frame)
        let buttons = row.controls.map { row.convert($0.button.bounds, from: $0.button) }
        let mirroredResume = try #require(buttons.first), quit = try #require(buttons.last)
        #expect(abs(quit.minX - StatusMenuActionRow.edgeInset) < 0.5, "Quit at the left edge: \(quit)")
        #expect(mirroredResume.minX > quit.maxX, "Resume is the rightmost button: \(buttons)")
        #expect(abs(mirrored.minX - (mirroredResume.maxX + StatusMenuActionRow.noteGap)) < 0.5, "on Resume's right: \(mirrored)")
        #expect(mirrored.maxX < StatusMenuCard.menuWidth / 2 && note.alignment == .left)
        row.userInterfaceLayoutDirection = .leftToRight
        row.layoutSubtreeIfNeeded()
        #expect(abs(note.alignmentRect(forFrame: note.frame).maxX - (resume.minX - StatusMenuActionRow.noteGap)) < 0.5)
        menu.showPaused(false)
        #expect(note.isHidden)
        menu.showPaused(true)
        #expect(!note.isHidden)
        menu.showSessions([])
        #expect(note.isHidden && menu.sessionTitles == ["Agents are paused"])
    }

    @Test("a click on the row's pause button ends the menu's tracking, then asks for the state it names")
    func rowButtonChooses() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        var asked: [Bool] = []
        menu.onSetPaused = { asked.append($0) }
        let pause = try #require(menu.actionRow.controls.first?.button)
        #expect(NSApplication.shared.sendAction(try #require(pause.action), to: pause.target, from: pause))
        #expect(asked.isEmpty, "not inside the menu's tracking")
        turnRunLoop { !asked.isEmpty }
        #expect(asked == [true])
        menu.showPaused(true)
        let resume = try #require(menu.actionRow.controls.first?.button)
        #expect(NSApplication.shared.sendAction(try #require(resume.action), to: resume.target, from: resume))
        turnRunLoop { asked.count > 1 }
        #expect(asked == [true, false])
        withExtendedLifetime(menu) {}
    }

    @Test("with VoiceOver the row is hidden and Pause Agents is a plain item with the other two")
    func plainItem() throws {
        let menu = StatusMenu(voiceOver: ManualVoiceOverMonitor(isRunning: true))
        #expect(menu.showsPlainItems && menu.rowItem.isHidden)
        let visible = menu.menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.title }
        #expect(visible == ["No sessions", "-", "Pause Agents", "Settings…", "Quit Offstage"])
        #expect(menu.pauseItem.image != nil && menu.pauseItem.toolTip == "Pause Agents (actions are refused until you resume; reading still works)")
        menu.showPaused(true)
        #expect(menu.menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.title }
                    == ["Agents are paused", "-", "Resume Agents", "Settings…", "Quit Offstage"])
        #expect(menu.pauseItem.accessibilityLabel() == "Resume Agents")
        menu.showPlainItems(false)
        #expect(menu.pauseItem.isHidden && !menu.rowItem.isHidden)
    }

    @Test("with Switch Control, Voice Control or Full Keyboard Access on, the row is hidden too and Pause Agents is a plain item with the other two")
    func plainItemUnderEachTechnology() throws {
        _ = NSApplication.shared
        for technology in AssistiveTechnology.allCases {
            let menu = StatusMenu(assistiveTechnology: ManualAssistiveTechnologyMonitor(running: [technology]))
            var asked: [Bool] = []
            menu.onSetPaused = { asked.append($0) }
            #expect(menu.showsPlainItems && menu.rowItem.isHidden, "\(technology)")
            #expect(visibleTitles(menu) == ["No sessions", "-", "Pause Agents", "Settings…", "Quit Offstage"], "\(technology)")
            menu.showPaused(true)
            #expect(visibleTitles(menu) == ["Agents are paused", "-", "Resume Agents", "Settings…", "Quit Offstage"], "\(technology)")
            // A press through the technology reaches the item's own action: Resume Agents asks to resume.
            menu.menu.performActionForItem(at: menu.menu.index(of: menu.pauseItem))
            #expect(asked == [false], "\(technology)")
            withExtendedLifetime(menu) {}
        }
    }

    @Test("Voice Control and Full Keyboard Access, which announce no change, are read again as the menu opens; Switch Control's change shows at once")
    func followsAssistiveTechnology() {
        let silent = SilentAssistiveTechnologyMonitor()
        let menu = StatusMenu(assistiveTechnology: silent)
        for technology in [AssistiveTechnology.voiceControl, .fullKeyboardAccess] {
            silent.running = [technology]
            #expect(!menu.showsPlainItems, "nothing announced: \(technology)")
            menu.menuWillOpen()
            #expect(menu.showsPlainItems && menu.rowItem.isHidden && !menu.pauseItem.isHidden, "read at the opening: \(technology)")
            menu.menuDidClose()
            silent.running = []
            menu.menuWillOpen()
            #expect(!menu.showsPlainItems && !menu.rowItem.isHidden && menu.pauseItem.isHidden, "off again: \(technology)")
            menu.menuDidClose()
        }
        let announcing = ManualAssistiveTechnologyMonitor()
        let followed = StatusMenu(assistiveTechnology: announcing)
        announcing.set([.switchControl])
        #expect(followed.showsPlainItems && followed.rowItem.isHidden && !followed.pauseItem.isHidden)
        announcing.set([])
        #expect(!followed.showsPlainItems && !followed.rowItem.isHidden && followed.pauseItem.isHidden)
    }

    @Test("choosing it asks for the state its title names: Pause asks to pause, Resume to resume; unset it does nothing")
    func choosing() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        let index = try #require(menu.menu.items.firstIndex { $0 === menu.pauseItem })
        menu.menu.performActionForItem(at: index)
        var asked: [Bool] = []
        menu.onSetPaused = { asked.append($0) }
        menu.menu.performActionForItem(at: index)
        #expect(asked == [true])
        // The title alone decides: until the shell shows the new state, choosing again asks for the same one.
        menu.menu.performActionForItem(at: index)
        #expect(asked == [true, true])
        menu.showPaused(true)
        menu.menu.performActionForItem(at: index)
        #expect(asked == [true, true, false])
        #expect(menu.pauseItem.representedObject as AnyObject === menu.pauseItem.target as AnyObject, "the item keeps its target alive")
        withExtendedLifetime(menu) {}
    }

    @Test("the fallback window's copy is a button that sends the item's own action, and follows the title")
    func fallbackButton() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        var asked: [Bool] = []
        menu.onSetPaused = { asked.append($0) }
        let controller = FallbackMenuWindowController(menu: menu.menu) {}
        let pause = try #require(controller.actionButtons.first { $0.title == "Pause Agents" })
        #expect(NSApplication.shared.sendAction(try #require(pause.action), to: pause.target, from: pause))
        #expect(asked == [true])
        menu.showPaused(true)
        controller.update(menu: menu.menu)
        #expect(controller.shownEntries() == StatusMenuEntry.entries(of: menu.menu))
        let resume = try #require(controller.actionButtons.first { $0.title == "Resume Agents" })
        #expect(resume.toolTip == "Resume Agents")
        #expect(NSApplication.shared.sendAction(try #require(resume.action), to: resume.target, from: resume))
        #expect(asked == [true, false])
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
        withExtendedLifetime(menu) {}
    }
}

@MainActor
@Suite("Status menu: the keyboard reaches Pause and Resume without an assistive technology (ofs-1q4)")
struct PauseKeyboardTests {
    init() { _ = NSApplication.shared }

    @Test("the keys' first move: a highlight onto an item with the pointer still since the last, no button down, after the settling; once until the menu closes")
    func detection() {
        var keys = MenuKeyboardNavigation()
        let start = Date(timeIntervalSince1970: 0)
        let late = start.addingTimeInterval(MenuKeyboardNavigation.settling)
        let moved = CGPoint(x: 1, y: 0)
        // One highlight handed to the detector; whether it was the keys' first move.
        func highlight(item: Bool = true, _ pointer: CGPoint, at now: Date, buttonDown: Bool = false) -> Bool {
            keys.highlighted(item: item, pointer: pointer, now: now, mouseButtonDown: buttonDown)
        }
        var first = highlight(.zero, at: late)
        #expect(!first, "a closed menu: nothing")
        keys.menuOpened(pointer: .zero, now: start)
        first = highlight(.zero, at: start.addingTimeInterval(0.1))
        #expect(!first, "AppKit highlighting what lies under the resting pointer as the menu settles")
        first = highlight(moved, at: late)
        #expect(!first, "the pointer moved the highlight")
        first = highlight(moved, at: late, buttonDown: true)
        #expect(!first, "AppKit highlighting the item under a click")
        first = highlight(item: false, moved, at: late)
        #expect(!first && !keys.isDetected, "nothing highlighted")
        first = highlight(moved, at: late)
        #expect(first && keys.isDetected, "the keys")
        first = highlight(moved, at: late)
        #expect(!first && keys.isDetected, "told once")
        keys.menuClosed()
        #expect(!keys.isDetected && keys.settlingSince == nil)
        keys.menuOpened(pointer: .zero, now: start)
        let swapped = CGPoint(x: 5, y: 5)
        keys.itemsChanged(pointer: swapped, now: late)
        first = highlight(swapped, at: late.addingTimeInterval(0.1))
        #expect(!first, "items changed under the pointer: AppKit settles again")
        first = highlight(swapped, at: late.addingTimeInterval(MenuKeyboardNavigation.settling))
        #expect(first)
    }

    @Test("the keys' first move in the open menu shows the plain Resume Agents under the row, which Return chooses; it hides once the menu closes")
    func returnResumes() throws {
        var now = Date(timeIntervalSince1970: 0)
        let menu = StatusMenu(pointer: { CGPoint(x: 500, y: 800) }, now: { now })
        menu.mouseButtonDown = { false }
        var asked: [Bool] = []
        menu.onSetPaused = { asked.append($0) }
        menu.showSessions([SessionMenuRow(title: "Checkout", subtitle: nil, badge: .paused)])
        menu.showPaused(true)
        let before = visibleTitles(menu)
        #expect(before == ["Sessions", "Checkout", "-", "Resume, Settings and Quit"], "a pointer user sees the row alone")
        menu.menuWillOpen()
        let checkout = try #require(menu.menu.items.first { $0.title == "Checkout" })
        menu.itemWillHighlight(checkout)
        flush()
        #expect(menu.pauseItem.isHidden && !menu.showsPauseItemForKeys, "AppKit's own highlight as the menu settles")
        // The Up arrow from nothing highlights the last item, the row, with the pointer where it was.
        now = now.addingTimeInterval(MenuKeyboardNavigation.settling + 0.1)
        menu.itemWillHighlight(menu.rowItem)
        #expect(menu.pauseItem.isHidden, "not inside AppKit's highlighting")
        flush()
        #expect(menu.showsPauseItemForKeys && !menu.pauseItem.isHidden && !menu.rowItem.isHidden)
        #expect(visibleTitles(menu) == before + ["Resume Agents"], "under the row, so nothing above it moves; ⌘, and ⌘Q keep Settings and Quit")
        #expect(menu.pauseItem.view == nil && menu.pauseItem.isEnabled && menu.pauseItem.keyEquivalent.isEmpty, "a standard item, no new shortcut")
        // Down, then Return: AppKit closes the menu, then sends the item's action.
        menu.itemWillHighlight(menu.pauseItem)
        menu.menuDidClose()
        menu.menu.performActionForItem(at: menu.menu.index(of: menu.pauseItem))
        #expect(asked == [false], "Resume Agents asks to resume")
        flush()
        #expect(menu.pauseItem.isHidden && !menu.showsPauseItemForKeys, "hidden again once the menu has closed")
        menu.menuWillOpen()
        #expect(visibleTitles(menu) == before, "the next opening shows the row alone until the keys move")
        menu.menuDidClose()
        withExtendedLifetime(menu) {}
    }

    @Test("the pointer moving the highlight, a click's highlight, nothing highlighted and the menu's own highlight of a notification's answer never show it")
    func pointerHighlights() throws {
        var now = Date(timeIntervalSince1970: 0)
        var pointer = CGPoint(x: 500, y: 800)
        var buttonDown = false
        let menu = StatusMenu(pointer: { pointer }, now: { now })
        menu.mouseButtonDown = { buttonDown }
        menu.showSessions([SessionMenuRow(title: "Checkout", subtitle: nil, badge: .idle), SessionMenuRow(title: "Docs", subtitle: nil, badge: .idle)])
        menu.menuWillOpen()
        now = now.addingTimeInterval(MenuKeyboardNavigation.settling + 0.1)
        let checkout = try #require(menu.menu.items.first { $0.title == "Checkout" })
        let docs = try #require(menu.menu.items.first { $0.title == "Docs" })
        for item in [checkout, docs, menu.rowItem] {
            pointer.y -= 22
            menu.itemWillHighlight(item)
        }
        menu.itemWillHighlight(nil)
        buttonDown = true
        menu.itemWillHighlight(docs)
        buttonDown = false
        // A notification's click highlights its answer through the menu, and AppKit tells the delegate as for the keys.
        checkout.identifier = NSUserInterfaceItemIdentifier("offstage.test.checkout")
        #expect(menu.highlightItem(try #require(checkout.identifier)) { item, _ in
            menu.itemWillHighlight(item)
            return true
        })
        flush()
        #expect(menu.pauseItem.isHidden && !menu.showsPauseItemForKeys)
        // The keys, at last: the same still pointer, no button, a highlight of the person's own.
        menu.itemWillHighlight(docs)
        flush()
        #expect(menu.showsPauseItemForKeys && !menu.pauseItem.isHidden && menu.pauseItem.title == "Pause Agents")
        menu.menuDidClose()
        flush()
        #expect(menu.pauseItem.isHidden)
    }

    @Test("under an assistive technology the plain items show already, and the keys change nothing")
    func underAssistiveTechnology() {
        var now = Date(timeIntervalSince1970: 0)
        let menu = StatusMenu(assistiveTechnology: ManualAssistiveTechnologyMonitor(running: [.fullKeyboardAccess]),
                              pointer: { CGPoint(x: 500, y: 800) }, now: { now })
        menu.mouseButtonDown = { false }
        menu.menuWillOpen()
        now = now.addingTimeInterval(MenuKeyboardNavigation.settling + 0.1)
        menu.itemWillHighlight(menu.settingsItem)
        flush()
        #expect(!menu.showsPauseItemForKeys && menu.showsPlainItems && !menu.pauseItem.isHidden && menu.rowItem.isHidden)
        menu.menuDidClose()
        flush()
        #expect(!menu.pauseItem.isHidden, "still plain after the close")
    }
}
