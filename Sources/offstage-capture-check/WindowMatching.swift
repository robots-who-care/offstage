import CoreGraphics
import Foundation

/// The facts about one shareable window that the check needs, copied out of ScreenCaptureKit so the
/// matching and verdict rules can be tested without a screen-capture grant.
struct ListedWindow: Equatable, Sendable {
    let windowID: UInt32
    let title: String
    let ownerBundleIdentifier: String
    let ownerProcessID: Int32
    let isOnScreen: Bool
    let layer: Int
    /// In global display coordinates (origin at the top-left of the main display, y down), the same
    /// space as `CGDisplayBounds` and `SCDisplay.frame`.
    var frame: CGRect = .zero

    /// The same window without its title: other apps' windows are kept this way, so their titles
    /// can never be printed.
    var untitled: ListedWindow {
        ListedWindow(windowID: windowID, title: "", ownerBundleIdentifier: ownerBundleIdentifier,
                     ownerProcessID: ownerProcessID, isOnScreen: isOnScreen, layer: layer, frame: frame)
    }
}

/// Windows that belong to Offstage: the owning application has the Offstage bundle id, or the
/// owning process is one of the app's pids (a debug build may run without the bundle id).
func offstageWindows(in windows: [ListedWindow], bundleIdentifier: String, processIDs: Set<Int32>) -> [ListedWindow] {
    windows.filter { $0.ownerBundleIdentifier == bundleIdentifier || processIDs.contains($0.ownerProcessID) }
}

func describe(_ window: ListedWindow) -> String {
    let title = window.title.isEmpty ? "(no title)" : window.title
    return "window \(window.windowID) pid \(window.ownerProcessID) layer \(window.layer) "
        + "onScreen=\(window.isOnScreen) frame=\(describe(window.frame)) \(title)"
}

func describe(_ rect: CGRect) -> String {
    rect.isNull ? "null" : String(format: "(%.0f,%.0f %.0fx%.0f)", rect.origin.x, rect.origin.y, rect.width, rect.height)
}
