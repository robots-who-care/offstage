import Foundation

struct CheckOptions: Equatable, Sendable {
    var requestAccess = false
    var extraProcessIDs: Set<Int32> = []
    /// Seconds each ScreenCaptureKit call may take before the run is declared invalid.
    var timeoutSeconds: Double = 10
    /// Run with the `.accessory` activation policy (the shape the capture-exclusion spike measured
    /// capturing) instead of the default `.prohibited`. Never activated either way, and no windows.
    var accessoryPolicy = false

    static let usage = "usage: offstage-capture-check [--request] [--pid <pid>]... [--timeout <seconds>] [--accessory]"

    struct UsageError: Error, Equatable {
        let message: String
    }

    static func parse(_ arguments: [String]) throws(UsageError) -> CheckOptions {
        var options = CheckOptions()
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            switch argument {
            case "--request":
                options.requestAccess = true
            case "--accessory":
                options.accessoryPolicy = true
            case "--pid":
                guard let value = remaining.popFirst(), let pid = Int32(value), pid > 0 else {
                    throw UsageError(message: "offstage-capture-check: --pid needs a process id")
                }
                options.extraProcessIDs.insert(pid)
            case "--timeout":
                guard let value = remaining.popFirst(), let seconds = Double(value), seconds > 0, seconds <= 120 else {
                    throw UsageError(message: "offstage-capture-check: --timeout needs seconds between 0 and 120")
                }
                options.timeoutSeconds = seconds
            default:
                throw UsageError(message: usage)
            }
        }
        return options
    }
}

/// What to do before ScreenCaptureKit is touched, in this order: an app that is not running ends
/// the run (exit 4) before the access grant is even read, then a missing grant ends it (exit 3)
/// unless --request was passed. Nothing here captures or lists anything.
enum Preflight: Equatable {
    case notRunning
    case accessMissing
    case requestAccess
    case proceed

    /// `hasAccess` is only called when Offstage is running.
    static func decide(processIDs: Set<Int32>, requestAccess: Bool, hasAccess: () -> Bool) -> Preflight {
        guard !processIDs.isEmpty else { return .notRunning }
        if hasAccess() { return .proceed }
        return requestAccess ? .requestAccess : .accessMissing
    }
}
