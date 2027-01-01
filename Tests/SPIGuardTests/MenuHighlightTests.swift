import AppKit
import SPIGuard
import Testing

/// The guarded menu highlighting (`menus.highlight-item`, ofs-4hx): what a notification's click uses to highlight the
/// waiting question's Allow item once the status menu tracks. Only menus that are never opened are built, so nothing is
/// shown, no window is made and no event is posted; highlighting a menu that is not tracking is a no-op in AppKit.
@MainActor
@Suite("Menu highlight", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct MenuHighlightTests {
    private func menu() -> (NSMenu, NSMenuItem) {
        _ = NSApplication.shared
        let menu = NSMenu(title: "test")
        menu.autoenablesItems = false
        menu.addItem(NSMenuItem(title: "Use?", action: nil, keyEquivalent: ""))
        let allow = NSMenuItem(title: "Allow for This Session", action: nil, keyEquivalent: "")
        menu.addItem(allow)
        return (menu, allow)
    }

    @Test("the highlighting is available on this macOS, and a guarded call on a closed menu leaves it closed and unhighlighted")
    func available() throws {
        #expect(SPIRegistry.isUsable(.menuHighlight))
        #expect(MenuHighlight.isUsable())
        let (menu, allow) = menu()
        let windows = NSApp.windows.count
        #expect(MenuHighlight.highlight(allow, in: menu))
        #expect(menu.highlightedItem == nil, "a menu that is not tracking has nothing highlighted")
        #expect(NSApp.windows.count == windows, "the call made a window")
    }

    @Test("a stubbed highlight selector makes the wrapper decline without calling AppKit, so the caller falls back")
    func stubbedDeclines() {
        // Stubbed in a view of this test's own, as the status menu's caller is given one.
        let features = RegistrySwap.ownFeatures()
        RegistrySwap.stub(disabling: .menuHighlight, in: features)
        #expect(!features.isUsable(.menuHighlight) && !MenuHighlight.isUsable(features: features))
        let (menu, allow) = menu()
        #expect(!MenuHighlight.highlight(allow, in: menu, features: features))
        #expect(SPIRegistry.isUsable(.menuHighlight), "the process-wide registry was left alone")
    }

    @Test("an item of another menu, a hidden item or a dimmed item is declined")
    func declinesItemsItCannotHighlight() {
        let features = RegistrySwap.ownFeatures()
        let (menu, allow) = menu()
        let (other, stranger) = self.menu()
        #expect(!MenuHighlight.highlight(stranger, in: menu, features: features))
        allow.isHidden = true
        #expect(!MenuHighlight.highlight(allow, in: menu, features: features))
        allow.isHidden = false
        allow.isEnabled = false
        #expect(!MenuHighlight.highlight(allow, in: menu, features: features))
        allow.isEnabled = true
        #expect(MenuHighlight.highlight(allow, in: menu, features: features))
        #expect(other.highlightedItem == nil && menu.highlightedItem == nil)
    }
}
