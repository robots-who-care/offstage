import Foundation
import RelayWire
import Testing

@testable import HelperRelay

/// `offstage-mcp sessions [--json]` (ofs-ml8.28): the arguments, and the lines and JSON a status report gives. Nothing
/// here reaches the app.
@Suite("Sessions command (ofs-ml8.28)")
struct SessionsCommandTests {
    private static func session(_ id: String, name: String?, profile: String?, state: String) -> SessionStatus {
        SessionStatus(
            claudeSessionId: id, projectDirectory: "/work/site", state: state, helperPid: 77, isHelperAlive: true,
            profile: profile, toolCalls: [:], tabs: [.init(id: "t1", url: "https://example.com/", title: "Example")],
            browser: nil, browserProblem: nil, sessionName: name)
    }

    private static func report(_ sessions: [SessionStatus]) -> StatusReport {
        let app = AppStatus(
            pid: 100, version: "0.1", iconState: "waiting", iconReasons: [], counters: [:], suppression: [:],
            footprint: FootprintStatus(hostMb: 50, totalFootprintMb: 50, responsibleProcesses: []), sharedProcesses: [],
            windows: nil)
        return StatusReport(app: app, connections: 1, refusals: 0, sessions: sessions)
    }

    private static let sample = report([
        session("3f9a2c1d-0000-4000-8000-000000000001", name: "Docs research", profile: "work", state: "attached"),
        session("0b2d44aa-0000-4000-8000-000000000002", name: nil, profile: "site~3f9a2c1d5e6b", state: "detached"),
        session("77aa0011-0000-4000-8000-000000000003", name: "Billing", profile: nil, state: "attached"),
    ])

    @Test("sessions takes nothing or --json; anything else is a usage error")
    func arguments() {
        #expect(SessionsCommand.parse([]) == SessionsCommand.Options(wantsJSON: false))
        #expect(SessionsCommand.parse(["--json"]) == SessionsCommand.Options(wantsJSON: true))
        for wrong in [["--windows"], ["--json", "--json"], ["json"], ["--json", "x"]] {
            #expect(SessionsCommand.parse(wrong) == nil, "\(wrong)")
        }
    }

    @Test("one line per session in the report's order: id, name, profile and state separated by tabs, empty when missing")
    func lines() {
        let text = SessionsCommand.render(Self.sample, json: false)
        #expect(text.split(separator: "\n", omittingEmptySubsequences: false) == [
            "3f9a2c1d-0000-4000-8000-000000000001\tDocs research\twork\tattached",
            "0b2d44aa-0000-4000-8000-000000000002\t\tsite~3f9a2c1d5e6b\tdetached",
            "77aa0011-0000-4000-8000-000000000003\tBilling\t\tattached",
        ])
        for line in text.split(separator: "\n") {
            #expect(line.split(separator: "\t", omittingEmptySubsequences: false).count == 4, "\(line)")
        }
        #expect(SessionsCommand.render(Self.report([]), json: false) == "", "no sessions prints nothing")
    }

    @Test("--json prints the same as an array of objects with id, name, profile and state, null when missing")
    func json() throws {
        let text = SessionsCommand.render(Self.sample, json: true)
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        #expect(parsed.count == 3)
        #expect(parsed.allSatisfy { Set($0.keys) == ["id", "name", "profile", "state"] })
        #expect(parsed[0]["id"] as? String == "3f9a2c1d-0000-4000-8000-000000000001")
        #expect(parsed[0]["name"] as? String == "Docs research")
        #expect(parsed[0]["profile"] as? String == "work")
        #expect(parsed[0]["state"] as? String == "attached")
        #expect(parsed[1]["name"] is NSNull)
        #expect(parsed[2]["profile"] is NSNull)
        #expect(!text.contains("\n"), "one line, as status --json prints")
        #expect(SessionsCommand.render(Self.report([]), json: true) == "[]")
    }

    @Test("nothing but the four fields reaches the output: no folder, tab address, title or process")
    func onlyTheFields() {
        for json in [false, true] {
            let text = SessionsCommand.render(Self.sample, json: json)
            for leaked in ["/work/site", "example.com", "Example", "helper", "t1"] {
                #expect(!text.contains(leaked), "\(leaked) in \(json ? "JSON" : "lines")")
            }
        }
    }
}
