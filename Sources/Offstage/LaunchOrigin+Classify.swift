import HostShell

extension LaunchOrigin {
    /// Set to anything but empty or `0` to launch the app the way a person would without the first run
    /// (`open -g --env OFFSTAGE_SKIP_FIRST_RUN=1 Offstage.app`, as scripts/test-host-shell.zsh does). It skips the
    /// window for that launch and records nothing, so the person's own first launch still shows it.
    static let skipFirstRunVariable = "OFFSTAGE_SKIP_FIRST_RUN"

    /// Who started this process (ofs-ml8.18). A launch Launch Services made to open an `offstage://` link is a person's
    /// too (ofs-ml8.28): it comes from outside launchd, as a launch from Finder does. Only the app itself
    /// (`LaunchOptions.app`) can be a person's launch:
    /// `--shell-report` and `--capabilities` are command-line modes. A launchd launch through the agent
    /// (`AgentRegistrar.isLaunchedByAgent`, `XPC_SERVICE_NAME` is the agent's label) is a helper's, whatever else is set.
    static func classify(_ options: LaunchOptions, isLaunchedByAgent: Bool, environment: [String: String]) -> LaunchOrigin {
        guard options == .app else { return .commandLine }
        if isLaunchedByAgent { return .agent }
        if let value = environment[skipFirstRunVariable], !value.isEmpty, value != "0" { return .suppressed }
        return .person
    }
}
