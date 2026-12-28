import AppKit
import ObjectiveC

// The driver compiles the product's popup suppression unchanged:
// Sources/WebKitEngine/NativePopupSuppression.swift and Sources/SPIGuard/PopupMenuGate.swift
// (build-driver.zsh gives `import SPIGuard` an empty module, and compiles the product's
// Sources/SPIGuard/InjectionScope.swift unchanged). These are the other SPIGuard names those files
// use. The product's SPIRegistry checks the header symbols at launch; this one checks the same three
// symbols by runtime lookup.
//
// FIXTURE_DISABLE_MENU_GATE=1 makes the gate unavailable: the product then has no menu route
// (clicks on a <select> are refused in the engine) and only its safety net remains, which the
// driver's own net (PopupSafetyNet) turns into an abort at the first menu sighting.

/// The product's marker for windows whose stray keys are swallowed silently
/// (Sources/SPIGuard/BeepReplacements.swift). The driver installs the harness's own beep
/// suppression (harness/lib/swift/AlertBeepSuppression.swift) instead, so here it is only a name.
public protocol SilentKeyWindow: NSWindow {}

public enum SPIFeature: String {
    case popupMenuGate = "popups.menu-gate"
}

public enum SPIError: Error {
    case unavailable(SPIFeature, reasons: [String])
    case webKitFailure(operation: String, message: String)
}

@MainActor
public enum SPIRegistry {
    public static func isUsable(_ feature: SPIFeature) -> Bool {
        menuGateProblems().isEmpty
    }

    public static func require(_ feature: SPIFeature) throws(SPIError) {
        let reasons = menuGateProblems()
        if !reasons.isEmpty { throw .unavailable(feature, reasons: reasons) }
    }

    private static func menuGateProblems() -> [String] {
        var reasons: [String] = []
        if ProcessInfo.processInfo.environment["FIXTURE_DISABLE_MENU_GATE"] == "1" {
            reasons.append("disabled by FIXTURE_DISABLE_MENU_GATE")
        }
        if !NSMenu.instancesRespond(to: NSSelectorFromString("_menuImpl")) {
            reasons.append("NSMenu has no menu implementation accessor")
        }
        let popUp = NSSelectorFromString("popUpMenu:atLocation:width:forView:withSelectedItem:withFont:withFlags:withOptions:")
        if let implementation = NSClassFromString("NSCocoaMenuImpl") {
            if !class_respondsToSelector(implementation, popUp) { reasons.append("menu implementation lacks the pop-up method") }
        } else {
            reasons.append("no menu implementation class")
        }
        return reasons
    }
}
