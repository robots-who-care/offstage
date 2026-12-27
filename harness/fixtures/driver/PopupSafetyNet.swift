import AppKit

/// Backstop for cases that could open native UI, installed before any view exists. The
/// suppression under test (NativePopupSuppression) is installed on every web view first; this
/// only acts if it failed:
///
/// - a menu that begins tracking is cancelled at once, and the run exits 5;
/// - a popover that is about to show is closed, and the run exits 5;
/// - a visible shared color panel is ordered out, and the run exits 5.
///
/// The 10 ms window-server poll (VisibleWindowWatch) stays the last line: it exits 5 the
/// moment any window of this process is visible. The net stops at the first sighting on every
/// run, FIXTURE_DISABLE_MENU_GATE=1 included (ofs-b29): without the gate there is no safe menu
/// route to measure.
@MainActor
enum PopupSafetyNet {
    /// One line per menu the net cancelled, for the case report.
    private(set) static var cancelledMenus: [String] = []
    private static var observers: [NSObjectProtocol] = []
    private static var colorPanelTimer: Timer?

    static func install() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let menu = note.object as? NSMenu
            MainActor.assumeIsolated { cancel(menu) }
        })
        observers.append(center.addObserver(forName: NSPopover.willShowNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let popover = note.object as? NSPopover
            MainActor.assumeIsolated { close(popover) }
        })
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated { closeColorPanel() }
        }
        RunLoop.main.add(timer, forMode: .common)
        colorPanelTimer = timer
    }

    private static func cancel(_ menu: NSMenu?) {
        guard let menu else { return }
        menu.cancelTrackingWithoutAnimation()
        let titles = menu.items.prefix(4).map(\.title).joined(separator: "|")
        cancelledMenus.append("\(menu.items.count) items: \(titles)")
        abort("a menu began tracking (\(titles))")
    }

    private static func close(_ popover: NSPopover?) {
        popover?.close()
        abort("a popover was about to show")
    }

    private static func closeColorPanel() {
        guard NSColorPanel.sharedColorPanelExists, NSColorPanel.shared.isVisible else { return }
        NSColorPanel.shared.orderOut(nil)
        abort("the color panel became visible")
    }

    private static func abort(_ reason: String) -> Never {
        FileHandle.standardError.write(Data("fixture-driver: safety net: \(reason); aborting\n".utf8))
        exit(5)
    }
}
