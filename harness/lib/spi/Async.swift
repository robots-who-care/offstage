import Foundation

/// Waits for a callback-style operation, giving up after `timeout` seconds.
///
/// Returns nil on timeout. A hidden or suspended page can leave a WebKit
/// completion handler pending forever, so every page call in the spike goes
/// through this. Everything runs on the main queue, so the one-shot guard
/// needs no locking.
@MainActor
func awaitCallback<T>(timeout: TimeInterval, _ start: (@escaping (T) -> Void) -> Void) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        var isFinished = false
        let finish: (T?) -> Void = { value in
            guard !isFinished else { return }
            isFinished = true
            continuation.resume(returning: value)
        }
        start { value in finish(value) }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(nil) }
    }
}

/// Sleeps without blocking the main run loop, so AppKit and WebKit keep working.
func pause(milliseconds: Int) async {
    try? await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
}
