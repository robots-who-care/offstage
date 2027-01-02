import Darwin
import Foundation

/// Whether the Offstage app is running, asked without touching its Mach service: connecting to the service makes launchd
/// start the app. `session-event` asks it so that a hook never brings back an app the user quit while a session's relay
/// stands down. It does not keep the app from starting in projects that never use it: the user-scope MCP entry starts a
/// relay in every Claude project, and the relay connects at once.
public enum AppRunningCheck {
    /// The tail of the app's executable path in any bundle location (keg, build folder or Applications).
    static let executableSuffix = "/Offstage.app/Contents/MacOS/Offstage"

    /// True when a process of this user runs the app's executable.
    public static func isRunning() -> Bool {
        isRunning(among: processPaths())
    }

    static func isRunning(among paths: [String]) -> Bool {
        paths.contains { $0.hasSuffix(executableSuffix) }
    }

    /// Executable paths of this user's processes.
    static func processPaths() -> [String] {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(getuid())]
        var size = 0
        guard sysctl(&name, UInt32(name.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 16)
        size = buffer.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&name, UInt32(name.count), &buffer, &size, nil, 0) == 0 else { return [] }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var paths: [String] = []
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for index in 0..<count {
            let pid = buffer[index].kp_proc.p_pid
            guard pid > 0, proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            paths.append(String(cString: path))
        }
        return paths
    }
}
