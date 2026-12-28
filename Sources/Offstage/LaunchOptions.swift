/// What the Offstage executable was asked to do.
enum LaunchOptions: Equatable {
    /// Run as the LSUIElement agent app (what launchd starts).
    case app
    /// Run the launch sequence, print the capability report as JSON on stdout, and exit.
    /// `runsProbe` is false with `--no-probe`.
    case capabilities(runsProbe: Bool)
    /// Manage the launch agent from the command line, print JSON on stdout, and exit.
    case agent(AgentCommand)
    /// Run the app's shell for `seconds` (status item, counters, state folder), then print what it
    /// saw as JSON and exit. `forcesActivation` posts one did-become-active notification, to exercise the counters.
    case shellReport(seconds: Double, forcesActivation: Bool)

    /// How long `--shell-report` runs when `--seconds` is not given.
    static let defaultReportSeconds = 3.0

    static let usage = """
    usage: Offstage                          run the agent app
           Offstage --capabilities [--no-probe]
                                            print every private symbol and feature as JSON
           Offstage --register               register the launch agent and check that launchd starts the app
           Offstage --unregister             remove the launch agent registration
           Offstage --status                 print the registration and launchd job state
           Offstage --check-launch           connect to the Mach service as a client and time the launch
           Offstage --shell-report [--seconds N] [--force-activation]
                                            run the menubar shell for N seconds (default 3), print its counters
    environment:
      OFFSTAGE_SPI_DISABLE=<name>[,...]     treat these selectors, classes or functions as missing
      OFFSTAGE_SPI_PROBE_FAIL=<step>[,...]  force launch-probe steps to fail (click, key-press, all)
      OFFSTAGE_SKIP_FIRST_RUN=1             a launch by Finder or open shows no first-run window (scripts)
    """

    /// Parses the arguments after the executable path. Nil means they were not understood.
    init?(arguments: [String]) {
        if arguments.first == "--shell-report" {
            guard let parsed = Self.parseShellReport(Array(arguments.dropFirst())) else { return nil }
            self = parsed
            return
        }
        let flags = Set(arguments)
        guard flags.count == arguments.count else { return nil }
        switch flags {
        case []: self = .app
        case ["--capabilities"]: self = .capabilities(runsProbe: true)
        case ["--capabilities", "--no-probe"]: self = .capabilities(runsProbe: false)
        case ["--register"]: self = .agent(.register)
        case ["--unregister"]: self = .agent(.unregister)
        case ["--status"]: self = .agent(.status)
        case ["--check-launch"]: self = .agent(.checkLaunch)
        default: return nil
        }
    }

    /// True for the modes that run the menubar shell.
    var showsStatusItem: Bool {
        switch self {
        case .app, .shellReport: true
        case .capabilities, .agent: false
        }
    }

    private static func parseShellReport(_ arguments: [String]) -> LaunchOptions? {
        var seconds = defaultReportSeconds
        var forcesActivation = false
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            switch argument {
            case "--force-activation":
                forcesActivation = true
            case "--seconds":
                guard let value = remaining.popFirst().flatMap(Double.init), value.isFinite, value > 0 else { return nil }
                seconds = value
            default:
                return nil
            }
        }
        return .shellReport(seconds: seconds, forcesActivation: forcesActivation)
    }
}
