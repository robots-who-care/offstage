import AppKit
import OffstageSPI

/// Highlights an item of an open menu, as the arrow keys would, so Return then chooses it (ofs-4hx).
///
/// AppKit has no public way to do this. The status menu uses it when a click on a notification opens the menu at a
/// session: the waiting question's Allow item is highlighted. Private API (`menus.highlight-item`, `-[NSMenu
/// highlightItem:]`): the feature is checked, then the selector itself with `respondsToSelector:`, and the fallback is the
/// caller's (the session's rows come first, with nothing highlighted). It posts no event. On a menu that is not open it
/// changes nothing and shows nothing.
@MainActor
public enum MenuHighlight {
    /// Whether `highlight` can reach the private highlighting in `features`.
    public static func isUsable(features: SPIFeatures = .processWide) -> Bool {
        features.isUsable(.menuHighlight)
    }

    /// Highlights `item` in `menu`. False, touching nothing, when the feature is unavailable in `features`, the menu does
    /// not answer the selector, or `item` is not one of `menu`'s items, hidden or disabled (it could not be chosen).
    @discardableResult
    public static func highlight(_ item: NSMenuItem, in menu: NSMenu, features: SPIFeatures = .processWide) -> Bool {
        guard isUsable(features: features), item.menu === menu, !item.isHidden, item.isEnabled,
              menu.responds(to: #selector(NSMenu.offstageHighlightItem(_:))) else { return false }
        menu.offstageHighlightItem(item)
        return true
    }
}
