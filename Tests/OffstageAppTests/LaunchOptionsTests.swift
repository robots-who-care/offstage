import Testing

@testable import Offstage

@Suite("Launch options")
struct LaunchOptionsTests {
    @Test("no arguments run the app")
    func appByDefault() {
        #expect(LaunchOptions(arguments: []) == .app)
    }

    @Test("--shell-report defaults to three seconds without a forced activation")
    func shellReportDefaults() {
        #expect(LaunchOptions(arguments: ["--shell-report"]) == .shellReport(seconds: 3, forcesActivation: false))
    }

    @Test("--shell-report takes --seconds and --force-activation in any order")
    func shellReportOptions() {
        let expected = LaunchOptions.shellReport(seconds: 0.5, forcesActivation: true)
        #expect(LaunchOptions(arguments: ["--shell-report", "--seconds", "0.5", "--force-activation"]) == expected)
        #expect(LaunchOptions(arguments: ["--shell-report", "--force-activation", "--seconds", "0.5"]) == expected)
    }

    @Test("bad --shell-report arguments are refused")
    func shellReportRefusals() {
        for arguments in [
            ["--shell-report", "--seconds"], ["--shell-report", "--seconds", "abc"], ["--shell-report", "--seconds", "0"],
            ["--shell-report", "--seconds", "-1"], ["--shell-report", "--seconds", "inf"], ["--shell-report", "--bogus"],
            ["--force-activation"], ["--shell-report", "--shell-report"],
        ] {
            #expect(LaunchOptions(arguments: arguments) == nil, "\(arguments)")
        }
    }

    @Test("only the app and its report show a status item")
    func statusItemModes() {
        #expect(LaunchOptions.app.showsStatusItem)
        #expect(LaunchOptions.shellReport(seconds: 1, forcesActivation: false).showsStatusItem)
        #expect(!LaunchOptions.capabilities(runsProbe: true).showsStatusItem)
        #expect(!LaunchOptions.agent(.status).showsStatusItem)
    }
}
