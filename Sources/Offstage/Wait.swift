/// The one place the app waits for a fixed time. Everything else waits on a condition: a
/// delegate callback, a KVO change or a stream (`rg Task.sleep Sources/Offstage` finds only here).
enum Wait {
    /// Lets the app run for `duration`, for reports that sample what the app does meanwhile.
    static func observing(for duration: Duration) async {
        try? await Task.sleep(for: duration)
    }
}
