// e2e-probe: what the window server and NSWorkspace say, for the e2e runner's invisibility invariants.
//
// Prints one JSON object per sample on stdout, every `--interval` seconds (default 0.05), until it
// is killed or `--count N` samples were printed:
//
//   {"t": <monotonic seconds>, "frontmost": {"pid": 123, "bundle": "com.apple.finder"},
//    "windows": [{"pid": 456, "number": 78, "layer": 0, "alpha": 1.0}, ...]}
//
// `windows` lists the on-screen windows whose owner name is the one given with `--owner`
// (default "Offstage"), skipping the status bar level and above (layer >= 25: the status item and
// its menus). It creates no window and no NSApplication, so it can never show anything or take focus.
// Build: swiftc -O harness/lib/swift/E2EProbe.swift -o build/harness/e2e-probe

import AppKit
import CoreGraphics
import Foundation

struct Options {
    var owner = "Offstage"
    var interval = 0.05
    var count: Int?
    /// With `--all-windows-of <pid>`: print every window that process has listed, on screen or not.
    var allWindowsOfPID: Int32?

    init(_ arguments: [String]) {
        var remaining = arguments[...]
        while let flag = remaining.popFirst() {
            switch flag {
            case "--owner": owner = remaining.popFirst() ?? owner
            case "--interval": interval = remaining.popFirst().flatMap(Double.init) ?? interval
            case "--count": count = remaining.popFirst().flatMap(Int.init)
            case "--all-windows-of": allWindowsOfPID = remaining.popFirst().flatMap(Int32.init)
            default: FileHandle.standardError.write(Data("e2e-probe: unknown flag \(flag)\n".utf8)); exit(64)
            }
        }
    }
}

/// The status bar window level: windows at or above it are the status item and its menus.
let statusBarLevel = 25

func windows(ownedBy owner: String) -> [[String: Any]] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { window in
        guard window[kCGWindowOwnerName as String] as? String == owner,
              let layer = window[kCGWindowLayer as String] as? Int, layer < statusBarLevel,
              let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0 else { return nil }
        return [
            "pid": window[kCGWindowOwnerPID as String] as? Int ?? 0,
            "number": window[kCGWindowNumber as String] as? Int ?? 0,
            "layer": layer, "alpha": alpha,
        ]
    }
}

func frontmost() -> [String: Any] {
    let application = NSWorkspace.shared.frontmostApplication
    return ["pid": Int(application?.processIdentifier ?? 0), "bundle": application?.bundleIdentifier ?? ""]
}

func printSample(_ options: Options) {
    let sample: [String: Any] = [
        "t": ProcessInfo.processInfo.systemUptime, "frontmost": frontmost(), "windows": windows(ownedBy: options.owner),
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: sample, options: [.sortedKeys]) else { return }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

/// Every window the window server lists for `pid`, including ones that are not on screen: a
/// window AppKit closed but the server still lists shows up here (ofs-bls). One object, then exit:
/// {"pid": 456, "count": 3, "windows": [{"number": 78, "layer": 0, "alpha": 0.0, "onscreen": false}, ...]}
func printAllWindows(of pid: Int32) {
    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    let owned: [[String: Any]] = list.compactMap { window in
        guard window[kCGWindowOwnerPID as String] as? Int32 == pid else { return nil }
        return [
            "number": window[kCGWindowNumber as String] as? Int ?? 0,
            "layer": window[kCGWindowLayer as String] as? Int ?? 0,
            "alpha": window[kCGWindowAlpha as String] as? Double ?? 0,
            "onscreen": window[kCGWindowIsOnscreen as String] as? Bool ?? false,
        ]
    }
    let report: [String: Any] = ["pid": Int(pid), "count": owned.count, "windows": owned]
    guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { exit(1) }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

let options = Options(Array(CommandLine.arguments.dropFirst()))
if let pid = options.allWindowsOfPID {
    printAllWindows(of: pid)
    exit(0)
}
var printed = 0
while options.count.map({ printed < $0 }) ?? true {
    printSample(options)
    printed += 1
    Thread.sleep(forTimeInterval: options.interval)
}
