import OffstageIdentity
import Testing

@Suite("Offstage identifiers")
struct OffstageIdentityTests {
    @Test("every registered name derives from the bundle id")
    func derivedNames() {
        #expect(OffstageIdentity.bundleIdentifier == "io.github.robots-who-care.Offstage")
        #expect(OffstageIdentity.helperIdentifier == "io.github.robots-who-care.Offstage.mcp")
        #expect(OffstageIdentity.machServiceName == "io.github.robots-who-care.Offstage.xpc")
        #expect(OffstageIdentity.launchAgentLabel == "io.github.robots-who-care.Offstage.agent")
        #expect(OffstageIdentity.launchAgentPlistName == "io.github.robots-who-care.Offstage.agent.plist")
    }

    @Test("the peer requirement pins the team when there is one, and parses either way")
    func peerRequirement() {
        let strong = PeerRequirement(team: "ABCDE12345", identifiers: [OffstageIdentity.helperIdentifier])
        #expect(strong.text == #"anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345" and (identifier "io.github.robots-who-care.Offstage.mcp")"#)
        #expect(!strong.isWeak)
        #expect(strong.syntaxError == nil)
        let weak = PeerRequirement(team: nil, identifiers: ["a", "b"])
        #expect(weak.text == #"(identifier "a" or identifier "b")"#)
        #expect(weak.isWeak)
        #expect(weak.syntaxError == nil)
    }

    @Test("a running process is checked against a requirement by pid")
    func processCheck() {
        let launchd = PeerRequirement(team: nil, identifiers: ["com.apple.xpc.launchd"])
        #expect(launchd.isSatisfied(byProcess: 1))
        let stranger = PeerRequirement(team: nil, identifiers: ["no.such.helper"])
        #expect(!stranger.isSatisfied(byProcess: 1))
        #expect(!launchd.isSatisfied(byProcess: 999_999))
    }
}
