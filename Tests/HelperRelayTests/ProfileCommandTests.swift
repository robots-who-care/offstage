import Foundation
import RelayWire
import Testing

@testable import HelperRelay

@Suite("Relay arguments and the profile command (ofs-5mq.1)")
struct ProfileCommandTests {
    @Test("the relay takes no arguments or --profile <name>; anything else is not the relay")
    func relayArguments() {
        #expect(RelayArguments.parse([]) == .init(profile: nil))
        #expect(RelayArguments.parse(["--profile", "Work"]) == .init(profile: "Work"))
        #expect(RelayArguments.parse(["--profile=work"]) == .init(profile: "work"))
        #expect(RelayArguments.parse(["--profile", ""]) == .init(profile: ""), "passed on; the app counts empty as unset")
        #expect(RelayArguments.parse(["--profile"]) == nil)
        #expect(RelayArguments.parse(["--profile", "a", "--profile", "b"]) == nil)
        #expect(RelayArguments.parse(["status"]) == nil)
        #expect(RelayArguments.parse(["--status"]) == nil)
    }

    @Test("an invalid value gets one stderr warning; a valid, empty or overridden one gets none")
    func warnings() {
        #expect(RelayArguments.warnings(profileFlag: "work", environment: ["OFFSTAGE_PROFILE": "home"]).isEmpty)
        #expect(RelayArguments.warnings(profileFlag: "", environment: [:]).isEmpty)
        let flag = RelayArguments.warnings(profileFlag: "bad name", environment: [:])
        #expect(flag == ["offstage-mcp: --profile \"bad name\" is not a valid profile name (\(ProfileName.rule)); "
            + "Offstage will refuse this session's tool calls until it is fixed"])
        #expect(RelayArguments.warnings(profileFlag: nil, environment: ["OFFSTAGE_PROFILE": "-x"]).count == 1)
        #expect(RelayArguments.warnings(profileFlag: "work", environment: ["OFFSTAGE_PROFILE": "-x"]).isEmpty, "the flag wins, so the variable is not used")
    }

    @Test("profile [--profile <name>] [--json] parses; anything else is refused")
    func parse() {
        #expect(ProfileCommand.parse([]) == .init(profileFlag: nil, wantsJSON: false))
        #expect(ProfileCommand.parse(["--json", "--profile", "x"]) == .init(profileFlag: "x", wantsJSON: true))
        #expect(ProfileCommand.parse(["--profile=x"]) == .init(profileFlag: "x", wantsJSON: false))
        #expect(ProfileCommand.parse(["--profile"]) == nil)
        #expect(ProfileCommand.parse(["--edit"]) == nil)
    }

    @Test("the listing names the profile and its step, or the refusal, and the map's state")
    func render() {
        let map = ProfileMapStatus(state: "loaded", entries: 2, problems: ["entry \"x\": bad"])
        let chosen = ProfileCommand.render(ProfilePreview(profile: "site~1a2b3c4d5e6f", source: "folder", problem: nil, folder: "site", map: map))
        #expect(chosen == """
            profile: site~1a2b3c4d5e6f
            from: the project folder's own profile (site)
            profile map: loaded, 2 usable entries
              map problem: entry "x": bad
            """)
        let refused = ProfileCommand.render(ProfilePreview(
            profile: nil, source: "env", problem: "Offstage could not choose...", folder: "site",
            map: ProfileMapStatus(state: "absent", entries: 0, problems: [])))
        #expect(refused == """
            profile: none; Offstage would refuse this session's tool calls
            refused at: the OFFSTAGE_PROFILE environment variable
            problem: Offstage could not choose...
            profile map: absent
            """)
    }

    @Test("status --json carries profile_source, profile_problem and profile_map; the listing shows them; old reports decode")
    func statusFields() throws {
        let session = SessionStatus(
            claudeSessionId: "abc", projectDirectory: "/work", state: "attached", helperPid: 77, isHelperAlive: true,
            profile: "work", toolCalls: [:], tabs: [], browser: nil, browserProblem: nil, profileSource: "flag")
        let refused = SessionStatus(
            claudeSessionId: "def", projectDirectory: "/work", state: "attached", helperPid: 78, isHelperAlive: true,
            profile: nil, toolCalls: [:], tabs: [], browser: nil, browserProblem: nil, profileSource: "env",
            profileProblem: "Offstage could not choose a browser profile")
        let app = AppStatus(
            pid: 1, version: "t", iconState: "waiting", iconReasons: [], counters: [:], suppression: [:],
            footprint: FootprintStatus(hostMb: 1, totalFootprintMb: 1, responsibleProcesses: []), sharedProcesses: [], windows: nil)
        let report = StatusReport(app: app, connections: 2, refusals: 0, sessions: [session, refused],
                                  profileMap: ProfileMapStatus(state: "absent", entries: 0, problems: []))
        let json = report.jsonString()
        for key in ["\"profile_source\":\"flag\"", "\"profile_problem\":\"Offstage could not choose a browser profile\"", "\"profile_map\":{"] {
            #expect(json.contains(key), "missing \(key)")
        }
        #expect(try StatusJSON.decode(StatusReport.self, from: json) == report)
        let listing = StatusRenderer.render(report)
        #expect(listing.contains("  profile: work (from flag)"))
        #expect(listing.contains("  profile refused (env): Offstage could not choose a browser profile"))
        #expect(listing.contains("Profile map: absent"))

        var old = report
        old.profileMap = nil
        old.sessions = [SessionStatus(claudeSessionId: "abc", projectDirectory: nil, state: "attached", helperPid: 1, isHelperAlive: true,
                                      profile: nil, toolCalls: [:], tabs: [], browser: nil, browserProblem: nil)]
        let oldJSON = old.jsonString()
        #expect(!oldJSON.contains("profile_map") && !oldJSON.contains("profile_source"))
        #expect(try StatusJSON.decode(StatusReport.self, from: oldJSON) == old)
    }
}
