import Darwin
import Foundation
import SPIGuard

/// Memory the app answers for: its own physical footprint plus that of every process macOS holds
/// responsible-to-the-app, which is the number `footprint(1)` prints for the app's group.
public struct FootprintSummary: Sendable, Equatable {
    public struct Member: Sendable, Equatable {
        public let pid: Int
        public let name: String
        public let footprintBytes: UInt64

        public init(pid: Int, name: String, footprintBytes: UInt64) {
            self.pid = pid
            self.name = name
            self.footprintBytes = footprintBytes
        }
    }

    public let hostBytes: UInt64
    /// Every process other than the host whose responsible pid is the host.
    public let members: [Member]

    public init(hostBytes: UInt64, members: [Member]) {
        self.hostBytes = hostBytes
        self.members = members
    }

    public var totalBytes: UInt64 { hostBytes + members.reduce(0) { $0 + $1.footprintBytes } }
}

/// Reads physical footprints from the kernel and attributes processes to the app.
public enum ProcessFootprint {
    /// `ri_phys_footprint` of `pid`, or nil when the kernel refuses (the process ended, or belongs
    /// to another user).
    public static func bytes(ofProcess pid: pid_t) -> UInt64? {
        var usage = rusage_info_current()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
            }
        }
        return status == 0 ? usage.ri_phys_footprint : nil
    }

    /// The executable name of `pid`, or "?" when it is gone.
    public static func name(ofProcess pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return "?" }
        return String(cString: buffer)
    }

    /// The summary for `host`. Walks every process the user can see and asks which one macOS
    /// holds responsible for it, so it must run on the main actor (the SPI wrappers are
    /// main-actor isolated). With the responsibility SPI unavailable only the host is counted.
    @MainActor
    public static func summary(of host: pid_t = getpid()) -> FootprintSummary {
        let hostBytes = bytes(ofProcess: host) ?? 0
        let members = allProcessIDs().filter { $0 != host && isResponsible(host, for: $0) }.compactMap { pid -> FootprintSummary.Member? in
            bytes(ofProcess: pid).map { FootprintSummary.Member(pid: Int(pid), name: name(ofProcess: pid), footprintBytes: $0) }
        }
        return FootprintSummary(hostBytes: hostBytes, members: members.sorted { $0.footprintBytes > $1.footprintBytes })
    }

    @MainActor
    private static func isResponsible(_ host: pid_t, for pid: pid_t) -> Bool {
        (try? SPIProcesses.responsibleProcess(for: pid)) == host
    }

    private static func allProcessIDs() -> [pid_t] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 32)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return count > 0 ? pids.prefix(Int(count)).filter { $0 > 0 } : []
    }
}
