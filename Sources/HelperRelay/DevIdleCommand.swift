import Foundation

extension HelperCommands {
    /// `--dev-idle <tier 1 s>[,<tier 2 s>[,<tier 3 s>]]|default|status|unload|cap=<sessions>|cap=default`: in a dev-signed app, gives
    /// the session named by this process's `CLAUDE_CODE_SESSION_ID` its own idle timeouts in seconds (ofs-3jg.4), so a test
    /// reaches a tier in seconds; a tier left out keeps the product's value. `default` puts the product's values back, and both
    /// start a new idle period; `status` only reads the session's idle state. `cap=<sessions>` sets the app's loaded-session
    /// cap (ofs-3jg.8) for every session, and `cap=default` puts the product's back. `unload` takes the session to idle tier 3
    /// at once, as the menu's Unload Now does (ofs-3jg.10). Prints the app's answer as JSON.
    public static func idleForTests(_ value: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard let command = idleCommand(value: value, sessionID: environment["CLAUDE_CODE_SESSION_ID"]) else {
            FileHandle.standardError.write(Data(("offstage-mcp: --dev-idle takes <tier 1 seconds>[,<tier 2 seconds>[,<tier 3 seconds>]], "
                + "default, status, unload, cap=<sessions> or cap=default, and needs CLAUDE_CODE_SESSION_ID in the environment\n").utf8))
            return 64
        }
        return AppStatusQuery.run(command: command)
    }

    /// The wire command for `--dev-idle`, or nil when the value is neither `default`, `status`, `unload`, `cap=default`, `cap=` and a
    /// positive whole number, nor one to three positive numbers separated by commas, or there is no session id. The app checks
    /// the values' limits and order.
    static func idleCommand(value: String, sessionID: String?) -> String? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        if ["default", "status", "cap=default", "unload"].contains(value) { return "dev-idle=\(value):\(sessionID)" }
        if value.hasPrefix("cap=") {
            guard let cap = Int(value.dropFirst("cap=".count)), cap > 0 else { return nil }
            return "dev-idle=cap=\(cap):\(sessionID)"
        }
        let parts = value.split(separator: ",", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ part in Double(part).map { $0.isFinite && $0 > 0 } ?? false }) else { return nil }
        return "dev-idle=\(value):\(sessionID)"
    }
}
