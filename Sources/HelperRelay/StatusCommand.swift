import Foundation
import RelayWire

/// `offstage-mcp status [--json] [--windows]`: the per-session processes, footprints, state and
/// counters, as a listing or as JSON.
public enum StatusCommand {
    /// What the command line asked for.
    public struct Options: Equatable, Sendable {
        public var wantsJSON = false
        public var wantsWindows = false
    }

    /// Reads the arguments after `status`. Nil when one is not recognized.
    public static func parse(_ arguments: [String]) -> Options? {
        var options = Options()
        for argument in arguments {
            switch argument {
            case "--json": options.wantsJSON = true
            case "--windows": options.wantsWindows = true
            default: return nil
            }
        }
        return options
    }

    /// Asks the app for the report and prints it. Returns the exit code: 0, or 1 with the reason
    /// on stderr.
    public static func run(_ options: Options) -> Int32 {
        let command = options.wantsWindows ? StatusReportCommand.withWindows : StatusReportCommand.plain
        switch AppStatusQuery.fetch(command: command) {
        case .failure(let failure):
            return fail(failure.reason)
        case .success(let json):
            guard let report = try? StatusJSON.decode(StatusReport.self, from: json) else {
                return fail("the app answered with something that is not a status report: \(json.prefix(300))")
            }
            let text = options.wantsJSON ? report.jsonString() : StatusRenderer.render(report)
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
            return 0
        }
    }

    private static func fail(_ reason: String) -> Int32 {
        FileHandle.standardError.write(Data("offstage-mcp: \(reason)\n".utf8))
        return 1
    }
}
