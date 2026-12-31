/// Every name Offstage registers with macOS, derived from one bundle id.
///
/// This is the one place these names are defined; docs/architecture.md lists them, and
/// `offstage-mcp --identifiers` prints them for scripts. The bundle id is final;
/// changing it here changes every derived name.
public enum OffstageIdentity {
    /// The app's bundle id and code-signing identifier.
    public static let bundleIdentifier = "io.github.robots-who-care.Offstage"

    /// The relay helper's code-signing identifier. The app's XPC peer check accepts only this.
    public static let helperIdentifier = bundleIdentifier + ".mcp"

    /// The Mach service the app listens on, declared in the launch agent plist.
    public static let machServiceName = bundleIdentifier + ".xpc"

    /// The launch agent's launchd label.
    public static let launchAgentLabel = bundleIdentifier + ".agent"

    /// The launch agent plist's file name in `Contents/Library/LaunchAgents`.
    public static let launchAgentPlistName = launchAgentLabel + ".plist"

    /// The app executable's name inside `Contents/MacOS`.
    public static let appExecutableName = "Offstage"

    /// The relay helper's executable name, also what Claude Code is registered to run.
    public static let helperExecutableName = "offstage-mcp"

    /// The unified-logging subsystem for both executables.
    public static let logSubsystem = bundleIdentifier

    /// The link scheme the app registers (`CFBundleURLTypes` in Info.plist): `offstage://reveal?session=...`,
    /// `offstage://settings` and `offstage://pause`, for Shortcuts' Open URL action and the like. No link resumes.
    public static let urlScheme = "offstage"

    /// The Keychain service of the passkeys Offstage keeps for the agent (ofs-0y0.19): one generic password item each, in
    /// the login keychain. Offstage reads and writes no other Keychain item.
    public static let passkeyKeychainService = bundleIdentifier + ".passkeys"

    /// All of the above by name, for `offstage-mcp --identifiers` and the docs.
    public static let all: KeyValuePairs<String, String> = [
        "bundleIdentifier": bundleIdentifier,
        "helperIdentifier": helperIdentifier,
        "machServiceName": machServiceName,
        "launchAgentLabel": launchAgentLabel,
        "launchAgentPlistName": launchAgentPlistName,
        "appExecutableName": appExecutableName,
        "helperExecutableName": helperExecutableName,
        "logSubsystem": logSubsystem,
        "urlScheme": urlScheme,
        "passkeyKeychainService": passkeyKeychainService,
    ]
}
