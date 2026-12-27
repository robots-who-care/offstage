import AppKit
import SPIGuard
import Testing

/// The app-side popup gates (bug ofs-vhe.24). Nothing here can reach the screen: the menu gate
/// is only installed, and the popover is anchored to a view in no window, which AppKit cannot
/// place. The fixture suite (harness/fixtures, `popup-*` cases) proves the gates against WebKit.
@MainActor
@Suite(.registryIsolated, .timeLimit(.hangBackstop)) struct PopupGateTests {
    @Test func menuGateIsAvailableOnThisMacOS() {
        #expect(SPIRegistry.isUsable(.popupMenuGate))
    }

    @Test func menuGateInstallsOnceAndAcceptsANewPredicate() throws {
        try PopupMenuGate.install(suppressingMenusFor: { _ in false })
        try PopupMenuGate.install(suppressingMenusFor: { _ in false })
        #expect(PopupMenuGate.isInstalled)
    }

    @Test func popoverGateSwallowsAClaimedPopoverAndReportsItClosed() {
        let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        PopoverGate.install(suppressingPopoversFor: { $0 === anchor })
        let popover = NSPopover()
        popover.contentViewController = NSViewController(nibName: nil, bundle: nil)
        popover.contentViewController?.view = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        let delegate = ClosingDelegate()
        popover.delegate = delegate
        let before = PopoverGate.suppressedPopoverCount

        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)

        #expect(PopoverGate.suppressedPopoverCount == before + 1)
        #expect(delegate.closeCount == 1)
        #expect(!popover.isShown)
    }
}

@MainActor
private final class ClosingDelegate: NSObject, NSPopoverDelegate {
    var closeCount = 0
    func popoverDidClose(_ notification: Notification) { closeCount += 1 }
}
