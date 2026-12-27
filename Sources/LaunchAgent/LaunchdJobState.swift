import Foundation

/// What `launchctl print gui/<uid>/<label>` says about the agent's job.
///
/// Only the job's own lines (one tab of indentation) are read for fields: nested blocks such as
/// the coalitions have a `state` and `ID` of their own.
public struct LaunchdJobState: Codable, Equatable, Sendable {
    /// launchd's exit status for a job whose launch constraint no longer matches its binary.
    public static let launchConstraintExitCode: Int32 = 78  // EX_CONFIG

    /// `running`, `not running`, and so on.
    public let state: String?
    /// The process id while the job is running.
    public let processIdentifier: Int32?
    /// The exit status of the last run, nil when the job never exited.
    public let lastExitCode: Int32?
    /// The job's program, relative to its bundle.
    public let programIdentifier: String?
    /// launchd's own words for why it would not start the job, if it said any.
    public let launchFailureEvidence: String?

    /// True when launchd has a process for the job.
    public var isRunning: Bool { state == "running" && processIdentifier != nil }

    /// True when launchd refused to spawn the job: the signature changed under a stored launch
    /// constraint (spike 5a, an ad-hoc rebuild). Only meaningful while the job is not running.
    public var isLaunchRefused: Bool {
        guard !isRunning else { return false }
        return lastExitCode == Self.launchConstraintExitCode || launchFailureEvidence != nil
    }

    /// Parses the text `launchctl print` wrote.
    public init(printOutput: String) {
        var fields: [String: String] = [:]
        for line in printOutput.split(separator: "\n", omittingEmptySubsequences: true)
        where line.hasPrefix("\t") && !line.hasPrefix("\t\t") {
            guard let separator = line.range(of: " = ") else { continue }
            let key = line[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
            let value = line[separator.upperBound...].trimmingCharacters(in: .whitespaces)
            if fields[key] == nil { fields[key] = value }
        }
        state = fields["state"]
        processIdentifier = fields["pid"].flatMap { Int32($0) }
        lastExitCode = Self.leadingInteger(of: fields["last exit code"])
        programIdentifier = (fields["program identifier"] ?? fields["program"]).map(Self.removingModeSuffix)
        launchFailureEvidence = Self.failureMarkers.first { printOutput.localizedCaseInsensitiveContains($0) }
    }

    /// `Contents/MacOS/Offstage (mode: 2)` gives `Contents/MacOS/Offstage`.
    private static func removingModeSuffix(_ text: String) -> String {
        guard let suffix = text.range(of: " (mode: ") else { return text }
        return String(text[..<suffix.lowerBound])
    }

    /// Phrases launchd uses when a spawn is refused.
    private static let failureMarkers = ["needs LWCR update", "spawn failed", "OS_REASON_CODESIGNING"]

    /// `78: EX_CONFIG` gives 78; `(never exited)` gives nil.
    private static func leadingInteger(of text: String?) -> Int32? {
        guard let text else { return nil }
        return Int32(text.prefix { $0.isNumber || $0 == "-" })
    }
}
