import CoreGraphics

/// Which displays a "window on a display" check measures against, shared by the product's `own_windows_on_display`
/// counter (HostShell) and the three dev checkers' window guards (ofs-coo).
///
/// The list is the online displays, asleep ones included. CGGetActiveDisplayList leaves a display out while it
/// sleeps, so a window of ours on it would go uncounted, yet it shows the moment the display wakes. The user is
/// often away while the gate, e2e and tests run, with their keep-awake letting the display sleep, so these checks
/// must not be blind then. Nothing here sleeps, wakes or moves anything: it reads the display configuration only.
public enum DisplayGeometry {
    /// Where the display ids and frames come from. Tests pass their own to model a display that is online but
    /// not active (asleep) without sleeping one.
    public struct Provider: Sendable {
        public var onlineIDs: @Sendable () -> [CGDirectDisplayID]
        public var activeIDs: @Sendable () -> [CGDirectDisplayID]
        public var frame: @Sendable (CGDirectDisplayID) -> CGRect

        public init(
            onlineIDs: @escaping @Sendable () -> [CGDirectDisplayID],
            activeIDs: @escaping @Sendable () -> [CGDirectDisplayID],
            frame: @escaping @Sendable (CGDirectDisplayID) -> CGRect
        ) {
            self.onlineIDs = onlineIDs
            self.activeIDs = activeIDs
            self.frame = frame
        }

        /// The window server's own lists.
        public static let system = Provider(
            onlineIDs: { systemList(CGGetOnlineDisplayList) },
            activeIDs: { systemList(CGGetActiveDisplayList) },
            frame: { CGDisplayBounds($0) })
    }

    /// The frames a window is tested against: every online display, asleep or not. A mirrored set lists the shared
    /// frame once per member; the window test below is unaffected by the duplicates.
    public static func frames(_ provider: Provider = .system) -> [CGRect] {
        provider.onlineIDs().map(provider.frame)
    }

    /// Whether a window frame meets any display frame. A frame with no area meets nothing.
    public static func isOnDisplay(_ window: CGRect, displays: [CGRect]) -> Bool {
        displays.contains { $0.intersects(window) }
    }

    private static func systemList(
        _ fill: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard fill(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard fill(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}
