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

@MainActor
@Suite("Status menu: no name or version, Settings and Quit as an icon row (ofs-ml8.29)")
struct StatusMenuLayoutTests {
    @Test("the menu is the sessions, a separator, Pause All Sessions, a separator, the icon row, then the hidden Settings… and Quit Offstage")
    func layout() throws {
        let menu = StatusMenu()
        #expect(menu.titles == ["No sessions", "-", "Pause All Sessions", "-", StatusMenuActionRow.itemTitle, "Settings…", "Quit Offstage"])
        menu.showSessions([
            SessionMenuRow(title: "Checkout", subtitle: nil, badge: .idle),
            SessionMenuRow(title: "Docs", subtitle: "Guide", badge: .driving),
        ])
        #expect(menu.titles == ["Checkout", "Docs", "-", "Pause All Sessions", "-", StatusMenuActionRow.itemTitle, "Settings…", "Quit Offstage"])
        #expect(!menu.titles.contains { $0.hasPrefix("Offstage") }, "no app name or version heading")
        let rowItem = try #require(menu.menu.items.first { $0.view != nil })
        #expect(rowItem.view === menu.actionRow)
        #expect(!rowItem.isHidden && rowItem.action == nil)
        #expect(menu.menu.items.filter(\.isHidden).map(\.title) == ["Settings…", "Quit Offstage"])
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

    @Test("the row has a gear and a circled ✕, each with its label, tooltip and template symbol in the secondary colour")
    func rowButtons() throws {
        let menu = StatusMenu()
        let row = menu.actionRow
        #expect(row.controls.map(\.action.symbolName) == ["gearshape", "xmark.circle"])
        #expect(row.controls.allSatisfy { NSImage(systemSymbolName: $0.action.symbolName, accessibilityDescription: nil) != nil })
        let buttons = row.controls.map(\.button)
        #expect(buttons.map { $0.accessibilityLabel() ?? "" } == ["Settings…", "Quit Offstage"])
        #expect(buttons.map { $0.toolTip ?? "" } == ["Settings… (⌘,)", "Quit Offstage (⌘Q)"])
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
        #expect(row.controls.map(\.item) == Array(menu.menu.items.suffix(2)))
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
            let gear = try #require(frames.first), quit = try #require(frames.last)
            #expect(abs(quit.maxX - (width - StatusMenuActionRow.edgeInset)) < 0.5, "Quit sits at the trailing edge at \(width)")
            #expect(gear.maxX <= quit.minX, "the gear comes first")
            #expect(gear.minX >= StatusMenuActionRow.edgeInset - 0.5, "the buttons fit at \(width)")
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
        let gear = try #require(menu.actionRow.controls.first?.button)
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

    @Test("the fallback window has no name or version, shows Pause All Sessions, Settings… and Quit as buttons, and no control for the row")
    func fallbackEntries() throws {
        let menu = StatusMenu()
        let entries = StatusMenuEntry.entries(of: menu.menu)
        #expect(entries.map(\.title) == [SessionMenuItems.emptyTitle, "", "Pause All Sessions", "", "Settings…", "Quit Offstage"])
        #expect(entries.map(\.kind) == [.text, .separator, .action, .separator, .action, .action])
        #expect(!entries.contains { $0.title == StatusMenuActionRow.itemTitle || $0.title.hasPrefix("Offstage") })
        let controller = FallbackMenuWindowController(menu: menu.menu) {}
        #expect(controller.shownEntries() == entries)
        #expect(controller.actionButtons.map(\.title) == ["Pause All Sessions", "Settings…", "Quit Offstage"])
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
@Suite("Status menu: Pause All Sessions (ofs-ml8.13)")
struct PauseMenuTests {
    @Test("one changeable item: Pause All Sessions, then Resume All Sessions while paused, its VoiceOver label and tooltip following the title")
    func titleAndLabel() throws {
        let menu = StatusMenu()
        let item = menu.pauseItem
        #expect(!menu.showsPaused)
        #expect(item.title == "Pause All Sessions" && item.accessibilityLabel() == "Pause All Sessions")
        #expect(item.toolTip == "Stop every agent from clicking, typing, navigating or running scripts until you resume. Agents can still read pages.")
        #expect(item.isEnabled && !item.isHidden && item.keyEquivalent.isEmpty && item.image == nil, "no shortcut and no icon in a group of one")
        menu.showPaused(true)
        #expect(menu.showsPaused)
        #expect(item.title == "Resume All Sessions" && item.accessibilityLabel() == "Resume All Sessions")
        #expect(item.toolTip == "Let every agent act on its pages again.")
        #expect(menu.titles.filter { $0.hasSuffix("All Sessions") } == ["Resume All Sessions"], "one item whose title changes, never two")
        menu.showPaused(false)
        #expect(item.title == "Pause All Sessions" && item.accessibilityLabel() == "Pause All Sessions")
        #expect(StatusMenu.pauseTitle == "Pause All Sessions" && StatusMenu.resumeTitle == "Resume All Sessions")
    }

    @Test("it sits in a group of its own between the sessions and the icon row, and keeps that place as the sessions change")
    func place() throws {
        let menu = StatusMenu()
        menu.showSessions([SessionMenuRow(title: "Checkout", subtitle: nil, badge: .idle)])
        let index = try #require(menu.menu.items.firstIndex { $0 === menu.pauseItem })
        #expect(menu.menu.items[index - 1].isSeparatorItem && menu.menu.items[index + 1].isSeparatorItem)
        #expect(menu.menu.items[index + 2].view === menu.actionRow)
        #expect(menu.menu.items[index - 2].title == "Checkout")
        menu.showSessions([])
        #expect(menu.menu.items.firstIndex { $0 === menu.pauseItem } == 2, "after No sessions and its separator")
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
        let pause = try #require(controller.actionButtons.first { $0.title == "Pause All Sessions" })
        #expect(NSApplication.shared.sendAction(try #require(pause.action), to: pause.target, from: pause))
        #expect(asked == [true])
        menu.showPaused(true)
        controller.update(menu: menu.menu)
        #expect(controller.shownEntries() == StatusMenuEntry.entries(of: menu.menu))
        let resume = try #require(controller.actionButtons.first { $0.title == "Resume All Sessions" })
        #expect(resume.toolTip == "Let every agent act on its pages again.")
        #expect(NSApplication.shared.sendAction(try #require(resume.action), to: resume.target, from: resume))
        #expect(asked == [true, false])
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
        withExtendedLifetime(menu) {}
    }
}
