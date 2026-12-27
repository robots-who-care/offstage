import AppKit
import WebKit

/// One window the app owns, with the properties that keep it out of the user's way.
public struct OwnedWindow: Sendable, Equatable {
    public let number: Int
    public let windowClass: String
    public let isVisible: Bool
    public let sharingType: String
    public let collectionBehaviorRaw: UInt
    public let collectionBehavior: [String]
    public let level: Int
    /// x, y, width, height in screen coordinates.
    public let frame: [Double]
    /// The web views directly in the window's content (a session window holds every live page of its session, ofs-ml8.2);
    /// 0 for a window with none.
    public let webViews: Int
}

/// Lists `NSApp.windows` for `status --windows`.
@MainActor
public enum WindowInventory {
    public static func windows(in application: NSApplication = .shared) -> [OwnedWindow] {
        application.windows.map(describe)
    }

    private static func describe(_ window: NSWindow) -> OwnedWindow {
        let frame = window.frame
        return OwnedWindow(
            number: window.windowNumber, windowClass: String(describing: type(of: window)), isVisible: window.isVisible,
            sharingType: name(of: window.sharingType), collectionBehaviorRaw: window.collectionBehavior.rawValue,
            collectionBehavior: names(of: window.collectionBehavior), level: window.level.rawValue,
            frame: [frame.origin.x, frame.origin.y, frame.size.width, frame.size.height].map { Double($0) },
            webViews: webViewCount(in: window))
    }

    /// The content view when it is a web view, else its subviews that are (a session window's stage, ofs-ml8.2).
    private static func webViewCount(in window: NSWindow) -> Int {
        guard let content = window.contentView else { return 0 }
        if content is WKWebView { return 1 }
        return content.subviews.filter { $0 is WKWebView }.count
    }

    private static func name(of sharingType: NSWindow.SharingType) -> String {
        switch sharingType {
        case .none: "none"
        case .readOnly: "readOnly"
        case .readWrite: "readWrite"
        @unknown default: "unknown(\(sharingType.rawValue))"
        }
    }

    private static let behaviorNames: [(NSWindow.CollectionBehavior, String)] = [
        (.canJoinAllSpaces, "canJoinAllSpaces"), (.moveToActiveSpace, "moveToActiveSpace"),
        (.managed, "managed"), (.transient, "transient"), (.stationary, "stationary"),
        (.participatesInCycle, "participatesInCycle"), (.ignoresCycle, "ignoresCycle"),
        (.fullScreenPrimary, "fullScreenPrimary"), (.fullScreenAuxiliary, "fullScreenAuxiliary"),
        (.fullScreenNone, "fullScreenNone"), (.fullScreenAllowsTiling, "fullScreenAllowsTiling"),
        (.fullScreenDisallowsTiling, "fullScreenDisallowsTiling"),
    ]

    private static func names(of behavior: NSWindow.CollectionBehavior) -> [String] {
        behaviorNames.filter { behavior.contains($0.0) && $0.0.rawValue != 0 }.map(\.1)
    }
}
