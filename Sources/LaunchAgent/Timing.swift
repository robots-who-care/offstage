import Foundation

/// Time and sleeping, injectable so tests need no real waiting.
public struct Timing: Sendable {
    public var now: @Sendable () -> Date
    public var pause: @Sendable (TimeInterval) -> Void

    public init(now: @escaping @Sendable () -> Date, pause: @escaping @Sendable (TimeInterval) -> Void) {
        self.now = now
        self.pause = pause
    }

    public static let real = Timing(now: { Date() }, pause: { Thread.sleep(forTimeInterval: $0) })
}
