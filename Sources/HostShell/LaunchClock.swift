import Darwin
import Foundation
import OffstageIdentity
import os

/// Times the app's launch: from the moment the kernel started the process to the moment the XPC
/// listener accepts helpers (`harness/bench.zsh --target app` reports it as `launch_ms`).
///
/// An `os_signpost` interval named `launch` (category `launch`) opens when `begin()` runs, the
/// first statement of `main.swift`, and closes in `markListening()`. The interval alone would miss
/// the time dyld and the runtime spend before `main`, so the reported figure counts from the
/// process start time the kernel recorded (`p_starttime`, set when the process is created, which
/// is a few hundred microseconds before exec) and the signpost carries the split.
public enum LaunchClock {
    /// Milliseconds from process start to the listener accepting; nil until `markListening()`.
    public nonisolated(unsafe) private(set) static var launchMilliseconds: Double?

    private static let signposter = OSSignposter(subsystem: OffstageIdentity.logSubsystem, category: "launch")
    private nonisolated(unsafe) static var interval: OSSignpostIntervalState?
    private nonisolated(unsafe) static var millisecondsBeforeMain: Double?

    /// Opens the signpost interval. Call once, first thing in `main.swift`.
    public static func begin() {
        millisecondsBeforeMain = millisecondsSinceProcessStart()
        interval = signposter.beginInterval("launch")
    }

    /// Marks a step of the launch inside the interval: a signpost event named `phase` whose message is the step's name and
    /// the milliseconds since process start, so `log stream --signpost` shows where a slow launch spent its time. After
    /// `markListening()` it marks nothing.
    public static func mark(_ step: StaticString) {
        guard launchMilliseconds == nil, interval != nil else { return }
        let elapsed = millisecondsSinceProcessStart() ?? 0
        signposter.emitEvent("phase", "\(step, privacy: .public) \(elapsed, format: .fixed(precision: 1)) ms")
    }

    /// Closes the interval and records the launch time. Later calls change nothing, so a restart
    /// of the listener never rewrites it.
    public static func markListening() {
        guard launchMilliseconds == nil, let interval else { return }
        let total = millisecondsSinceProcessStart() ?? 0
        launchMilliseconds = total
        let beforeMain = millisecondsBeforeMain ?? 0
        signposter.endInterval(
            "launch", interval,
            "total \(total, format: .fixed(precision: 1)) ms, before main \(beforeMain, format: .fixed(precision: 1)) ms")
    }

    /// Milliseconds since the kernel created this process, or nil when it cannot be read.
    static func millisecondsSinceProcessStart() -> Double? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride else {
            return nil
        }
        let started = info.kp_proc.p_un.__p_starttime
        let startedSeconds = Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000
        return max(0, (Date().timeIntervalSince1970 - startedSeconds) * 1000)
    }
}
