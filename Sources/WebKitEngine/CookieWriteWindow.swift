import Foundation

/// The window in which a persistent cookie exists only in the network process's memory, and the
/// timeouts Offstage uses to close it (bugs ofs-1t4.22, ofs-9q7).
///
/// Measured on macOS 27.3 (WebKit 22626.1.17.11.6, spikes/07-persistence "Just-set cookie loss"):
/// - The network process writes a cookie change to disk 1.97-2.09 s after it happens, when the
///   store's previous write was more than about 10 s before. A change within about 10 s of the
///   store's previous write is written 10 s after it, whatever the jar's size: 10.006-10.193 s for
///   jars of 1, 50 and 250 cookies written 1-9.5 s before, 2.005-2.019 s at 10.5-12 s
///   (`CookieChangeFlushTests.ownWriteDelay`, 2026-12-26, ofs-6qy). So `writeDelay` covers only a
///   change more than about 10 s after the store's previous write.
/// - Quitting the app inside that window discards the change: the network process exits about
///   0.1 s after the app, without writing, with `exit(0)` and with `NSApp.terminate` alike.
/// - So does releasing a store object while its network process keeps running, and a SIGKILL of
///   the network process: loginwindow sends one at a logout or restart before it quits Offstage
///   (ofs-9q7); a crash or jetsam does the same.
/// - Ending the network process (`SPIConfiguration.terminateNetworkProcess`) writes the jar as the
///   process ends, so the hard unload itself never lost a cookie.
/// - The guarded flush (`persistence.cookie-flush`, `SPIConfiguration.flushCookiesToDisk`) writes
///   at once: 0.7-1.3 ms for a small jar, 24-26 ms for about 250 cookies in the probe; 0.6-11 ms,
///   mean 1.3-3.8 ms, asked and confirmed from the main thread in `CookieChangeFlushTests`.
///
/// The change flush (`CookieChangeFlush`, ofs-9q7) asks for that flush shortly after each change, so
/// a SIGKILL of the network process loses only the changes of the last moment: measured on
/// 2026-12-26 with these constants, WebKit confirmed the flush of a single change 50-61 ms after the
/// page's call returned (85 trials). In 248 SIGKILL trials the cookie survived exactly when that
/// flush had been confirmed before the kill: with the change flush, kept in all 82 killed 61 ms or
/// more after the write, in 3 of 22 killed 50-61 ms after, in none of 20 killed sooner. Without it:
/// lost in all 114 killed up to 1 s after, kept in 10 of 10 at 2.5 s.
enum CookieWriteWindow {
    /// How long after a change the network process can still be holding it unwritten: the
    /// measured 2.09 s, plus margin, for a change that came more than about 10 s after the store's
    /// previous write. One that came sooner is held 10 s (ofs-6qy); the quit's fallback does not
    /// wait for that, as its 4 s backstop leaves no room, so without the guarded flush such a change
    /// can be lost at a quit. macOS 27.3 has the guarded flush, which writes at once.
    static let writeDelay: Duration = .milliseconds(2500)

    /// How long `unload` waits for a session's cookie flush. The measured flush takes at most
    /// 26 ms; a store that has not confirmed in 2 s is not going to, and the hard unload's own
    /// network-process termination writes the jar anyway.
    static let unloadFlushTimeout: Duration = .seconds(2)

    /// How long a quit may wait, without the flush, for the newest change to be written:
    /// `writeDelay` and no more. Callers pass their own cap, at most this.
    static let longestWait = writeDelay

    /// The change flush's trailing quiet period (ofs-9q7, `CookieChangeFlush`): a change is flushed once no other change
    /// has come for this long. It is what a lone change waits, so it sets the usual window (50-61 ms measured, the rest
    /// being the timer, the main thread and the flush). Long enough to make a burst one flush: a script that set 100
    /// cookies in 1 ms (100 callbacks) cost 1 flush. It also bounds the flush rate, at worst one per quiet period, for a
    /// page whose changes come just further apart than it.
    static let changeFlushQuiet: Duration = .milliseconds(50)

    /// The change flush's longest delay: a change is flushed at most this long after the first change no flush has been
    /// asked for yet, however the changes keep coming, so a page that never stops changing cookies leaves at most this
    /// plus a flush unwritten. Measured: one cookie rewritten every 50 ms for 5 s cost 42-46 flushes (the gaps straddle
    /// the quiet period) and its newest value was on disk 50-69 ms after the last write.
    static let changeFlushLatency: Duration = .milliseconds(100)

    /// How long the change flush waits for WebKit to confirm a flush before it asks again for later changes: the unload's
    /// timeout, for a WebKit that does not answer (a network process that was killed mid-flush, say).
    static let changeFlushStall = unloadFlushTimeout

    /// How long to wait, without the flush, until the network process has written every change
    /// made up to `lastActivity`: zero when the newest is already `writeDelay` old, and never more
    /// than `cap`. `lastActivity` holds one instant per persistent store; an empty list (no store
    /// was ever used) needs no wait.
    static func remainingWait(
        lastActivity: [ContinuousClock.Instant], now: ContinuousClock.Instant,
        writeDelay: Duration = writeDelay, cap: Duration
    ) -> Duration {
        guard let newest = lastActivity.max() else { return .zero }
        let remaining = newest.advanced(by: writeDelay) - now
        return min(max(remaining, .zero), max(cap, .zero))
    }
}
