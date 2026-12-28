import HostShell
import Testing

@testable import Offstage

@Suite("Launch origin for the first run (ofs-ml8.18)")
struct LaunchOriginTests {
    @Test("the app started by a person is a person's launch")
    func person() {
        #expect(LaunchOrigin.classify(.app, isLaunchedByAgent: false, environment: [:]) == .person)
    }

    @Test("launchd's on-demand launch through the agent is a helper's, whatever else is set")
    func agent() {
        #expect(LaunchOrigin.classify(.app, isLaunchedByAgent: true, environment: [:]) == .agent)
        #expect(LaunchOrigin.classify(.app, isLaunchedByAgent: true, environment: ["OFFSTAGE_SKIP_FIRST_RUN": "1"]) == .agent)
    }

    @Test("--shell-report and --capabilities are command-line modes, even when not started by launchd")
    func commandLine() {
        for options in [LaunchOptions.shellReport(seconds: 1, forcesActivation: false), .capabilities(runsProbe: false), .agent(.status)] {
            #expect(LaunchOrigin.classify(options, isLaunchedByAgent: false, environment: [:]) == .commandLine, "\(options)")
            #expect(LaunchOrigin.classify(options, isLaunchedByAgent: true, environment: [:]) == .commandLine, "\(options)")
        }
    }

    @Test("OFFSTAGE_SKIP_FIRST_RUN set to anything but empty or 0 suppresses a person-like launch")
    func suppressed() {
        #expect(LaunchOrigin.classify(.app, isLaunchedByAgent: false, environment: ["OFFSTAGE_SKIP_FIRST_RUN": "1"]) == .suppressed)
        #expect(LaunchOrigin.classify(.app, isLaunchedByAgent: false, environment: ["OFFSTAGE_SKIP_FIRST_RUN": "yes"]) == .suppressed)
        #expect(LaunchOrigin.classify(.app, isLaunchedByAgent: false, environment: ["OFFSTAGE_SKIP_FIRST_RUN": "0"]) == .person)
        #expect(LaunchOrigin.classify(.app, isLaunchedByAgent: false, environment: ["OFFSTAGE_SKIP_FIRST_RUN": ""]) == .person)
    }
}
