import Foundation

/// Who started this process, as the first run needs to know (ofs-ml8.18). The app classifies its launch
/// (`LaunchOrigin.classify` in the Offstage target); the shell only acts on the answer.
public enum LaunchOrigin: String, Sendable, Equatable, CaseIterable {
    /// A person opened the app: Finder, Spotlight, the Dock, `open -a`, a double-click, or an `offstage://` link that
    /// Launch Services started the app for (ofs-ml8.28; `prepareFirstRun(openedByLink:)` says which).
    case person
    /// launchd started it on demand through the agent's Mach service, for a helper: every agent-driven path (the e2e
    /// suites, the gate, `--register`'s launch check).
    case agent
    /// A command-line mode: `--shell-report` (and `--capabilities`, which has no shell at all).
    case commandLine = "command-line"
    /// A launch that looks like a person's but asked to stay unseen (`OFFSTAGE_SKIP_FIRST_RUN`), as the host-shell
    /// acceptance script's `open -g` launch does.
    case suppressed
}

/// What `first-run.json` in the state folder says about the first run.
public struct FirstRunRecord: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable, CaseIterable {
        /// Written just before the window is shown, so a quit or a crash while it is up never shows it again.
        case shown
        /// The person chose Skip (or pressed Escape).
        case skipped
        /// The person closed the window with its close button.
        case closed
        /// The person chose Show Menu.
        case finished
    }

    public static let currentVersion = 1

    public var version: Int
    public var outcome: Outcome
    public var at: Date

    public init(outcome: Outcome, at: Date, version: Int = FirstRunRecord.currentVersion) {
        self.version = version
        self.outcome = outcome
        self.at = at
    }
}

/// The first-run record as read from the state folder.
public enum FirstRunReading: Equatable, Sendable {
    /// No record: the first run has never been shown.
    case none
    case record(FirstRunRecord)
    /// A record that cannot be read or decoded (or the state folder is unusable). Treated as seen: showing the
    /// window at every launch would be worse than never showing it.
    case unreadable(String)
}

/// Keeps the first run's state in the state folder, `first-run.json` (0600, written atomically by `StateDirectory`).
public struct FirstRunStore: Sendable {
    public static let fileName = "first-run.json"

    public let stateDirectory: StateDirectory

    public init(stateDirectory: StateDirectory) {
        self.stateDirectory = stateDirectory
    }

    public var fileURL: URL { stateDirectory.root.appending(path: Self.fileName) }

    public func read() -> FirstRunReading {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return .none }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return .record(try decoder.decode(FirstRunRecord.self, from: Data(contentsOf: url)))
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    /// Replaces the record with `outcome` at `date`.
    public func record(_ outcome: FirstRunRecord.Outcome, at date: Date = Date()) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try stateDirectory.write(try encoder.encode(FirstRunRecord(outcome: outcome, at: date)), named: Self.fileName)
    }
}

/// Whether this launch shows the first run.
public enum FirstRunDecision: Equatable, Sendable {
    case show
    case skip(String)
}

/// The first run's rule: shown once, on the first launch a person started, and
/// never again once it has been shown, whatever became of it. Never for a launchd launch, a command-line mode or a
/// suppressed launch.
public enum FirstRun {
    public static func decide(origin: LaunchOrigin, stored: FirstRunReading) -> FirstRunDecision {
        switch origin {
        case .agent: return .skip("launched by launchd for a helper")
        case .commandLine: return .skip("a command-line mode")
        case .suppressed: return .skip("OFFSTAGE_SKIP_FIRST_RUN is set")
        case .person: break
        }
        switch stored {
        case .none: return .show
        case .record(let record): return .skip("already \(record.outcome.rawValue) at \(record.at.ISO8601Format())")
        case .unreadable(let problem): return .skip("the first-run record is unusable: \(problem)")
        }
    }
}
