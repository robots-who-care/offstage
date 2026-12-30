import Foundation

/// The first message a relay helper sends the app on every connection: who Claude Code is
/// running this helper for. The app uses it to name the session and to find its project.
///
/// Field names follow the environment variables they come from, so a log line reads the same as
/// the helper's environment. `CLAUDE_CODE_SESSION_ID` and `CLAUDE_PROJECT_DIR` are nil when the
/// helper was started outside Claude Code (a terminal, a test).
///
/// The two profile fields (ofs-5mq.1) carry what the helper was given, unchecked: the `--profile`
/// argument and `OFFSTAGE_PROFILE`. The app decides the profile from them, its profile map and the
/// project folder, in one place (`MCPHost.ProfileSelector`). Both are optional on the wire, so a
/// hello from an older helper still decodes; they are left out when the helper had none.
///
/// `OFFSTAGE_TEST_EPHEMERAL` (ofs-5mq.2) is passed the same way: the test harnesses set it to `1` so their sessions keep no
/// logins on disk, and the app decides what it means.
public struct HelperHello: Codable, Equatable, Sendable {
    public var claudeSessionID: String?
    public var claudeProjectDirectory: String?
    public var currentDirectory: String
    public var parentProcessID: Int
    public var helperProcessID: Int

    /// True when this helper already had a connection to an app that then went away (a crash or
    /// a restart), so the app counts the hello as a reattach even though it has never seen the
    /// session before.
    public var isReconnect: Bool

    /// The value of `offstage-mcp --profile <name>` as Claude Code passed it (the `claude mcp add`
    /// arguments); nil without the flag.
    public var profileFlag: String?
    /// `OFFSTAGE_PROFILE` from the helper's environment; nil when unset.
    public var profileEnvironment: String?
    /// `OFFSTAGE_TEST_EPHEMERAL` from the helper's environment, unchecked; nil when unset.
    public var testEphemeral: String?

    public init(
        claudeSessionID: String?,
        claudeProjectDirectory: String?,
        currentDirectory: String,
        parentProcessID: Int,
        helperProcessID: Int,
        isReconnect: Bool = false,
        profileFlag: String? = nil,
        profileEnvironment: String? = nil,
        testEphemeral: String? = nil
    ) {
        self.claudeSessionID = claudeSessionID
        self.claudeProjectDirectory = claudeProjectDirectory
        self.currentDirectory = currentDirectory
        self.parentProcessID = parentProcessID
        self.helperProcessID = helperProcessID
        self.isReconnect = isReconnect
        self.profileFlag = profileFlag
        self.profileEnvironment = profileEnvironment
        self.testEphemeral = testEphemeral
    }

    private enum CodingKeys: String, CodingKey {
        case claudeSessionID = "CLAUDE_CODE_SESSION_ID"
        case claudeProjectDirectory = "CLAUDE_PROJECT_DIR"
        case currentDirectory = "cwd"
        case parentProcessID = "ppid"
        case helperProcessID = "helper_pid"
        case isReconnect = "reconnect"
        case profileFlag = "profile_flag"
        case profileEnvironment = "OFFSTAGE_PROFILE"
        case testEphemeral = "OFFSTAGE_TEST_EPHEMERAL"
    }

    /// The environment variable the profile can come from.
    public static let profileEnvironmentVariable = "OFFSTAGE_PROFILE"

    /// The environment variable the test harnesses set to `1`, so that the sessions of their helpers keep no logins on
    /// disk (ofs-5mq.2).
    public static let testEphemeralVariable = "OFFSTAGE_TEST_EPHEMERAL"

    /// Reads the hello for the running process from its environment. `profileFlag` is the
    /// `--profile` value from the helper's arguments, if any.
    public static func forCurrentProcess(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        profileFlag: String? = nil,
        isReconnect: Bool = false
    ) -> HelperHello {
        HelperHello(
            claudeSessionID: environment["CLAUDE_CODE_SESSION_ID"],
            claudeProjectDirectory: environment["CLAUDE_PROJECT_DIR"],
            currentDirectory: FileManager.default.currentDirectoryPath,
            parentProcessID: Int(getppid()),
            helperProcessID: Int(getpid()),
            isReconnect: isReconnect,
            profileFlag: profileFlag,
            profileEnvironment: environment[profileEnvironmentVariable],
            testEphemeral: environment[testEphemeralVariable]
        )
    }
}

/// Whether the app had already seen the session behind a hello.
public enum AttachKind: String, Codable, Sendable {
    /// First time this app instance sees the session id, and the helper had no earlier connection.
    case new
    /// The session was attached before (its helper was replaced) or the helper lost its connection
    /// to an earlier app instance.
    case reattach
    /// The helper had no session id, so nothing can be matched.
    case anonymous
}

/// The app's reply to a hello.
public struct HelloAcknowledgment: Codable, Equatable, Sendable {
    public var appProcessID: Int
    public var attach: AttachKind

    public init(appProcessID: Int, attach: AttachKind) {
        self.appProcessID = appProcessID
        self.attach = attach
    }

    private enum CodingKeys: String, CodingKey {
        case appProcessID = "app_pid"
        case attach
    }
}
