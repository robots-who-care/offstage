import AppKit
import CoreGraphics
import Darwin

/// What a case left behind after teardown: windows the window server still lists for this
/// process (offscreen ones included) and live AppKit windows. ofs-bls: a leaked host window
/// keeps its web view, and with it a WebContent process, alive for the rest of the run.
struct WindowAuditSnapshot {
    let windowServerWindows: Int
    /// Listed windows the size of a case's host window (the viewport): leftovers of earlier cases.
    let leftoverHostWindows: Int
    let appKitWindows: Int
    let childProcesses: Int

    var summary: String {
        "leftoverHostWindows=\(leftoverHostWindows) windowServerWindows=\(windowServerWindows) appKitWindows=\(appKitWindows) childProcesses=\(childProcesses)"
    }

    var isClean: Bool { leftoverHostWindows == 0 }
}

@MainActor
enum WindowAudit {
    static func snapshot() -> WindowAuditSnapshot {
        let listed = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        let ownWindows = listed.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == ownProcessID }
        let hostWindows = ownWindows.filter { info in
            guard let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo) else { return false }
            return bounds.size == viewportSize
        }
        return WindowAuditSnapshot(
            windowServerWindows: ownWindows.count,
            leftoverHostWindows: hostWindows.count,
            appKitWindows: NSApp.windows.filter { $0.isVisible || $0.contentView != nil }.count,
            childProcesses: childProcessCount())
    }

    static func dump() {
        let listed = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in listed where (info[kCGWindowOwnerPID as String] as? Int32) == getpid() {
            FileHandle.standardError.write(Data("  win \(info)\n".utf8))
        }
    }

    private static func childProcessCount() -> Int {
        let capacity = 1024
        var buffer = [pid_t](repeating: 0, count: capacity)
        let bytes = proc_listchildpids(getpid(), &buffer, Int32(capacity * MemoryLayout<pid_t>.size))
        return max(0, Int(bytes)) / MemoryLayout<pid_t>.size
    }
}
