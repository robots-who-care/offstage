import Darwin
import Foundation

/// The chain of parent processes above a process, nearest first.
enum ProcessAncestry {
    /// Most levels walked. A hook sits a few levels under Claude (`sh -c`, Claude itself); the cap
    /// only guards against a loop in a lookup that misbehaves.
    static let maximumDepth = 24

    /// The ancestors of `pid`, nearest first, stopping at launchd (pid 1) or when a lookup fails.
    /// `parentOf` is the system lookup by default and a table in tests.
    static func ancestors(
        of pid: Int32 = getpid(),
        parentOf: (Int32) -> Int32? = Self.systemParent(of:)
    ) -> [Int] {
        var chain: [Int] = []
        var current = pid
        while chain.count < maximumDepth, let parent = parentOf(current), parent > 1, !chain.contains(Int(parent)) {
            chain.append(Int(parent))
            current = parent
        }
        return chain
    }

    /// The parent pid the kernel reports for `pid`, or nil when the process is gone.
    static func systemParent(of pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}
