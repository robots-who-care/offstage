import AppKit
import Foundation
import HostShell
import OffstageIdentity
import Synchronization
import Testing

@testable import Offstage

/// `offstage://` links (ofs-ml8.28): reading them, finding the session a reveal names, and running each through stand-in
/// seams. Nothing here opens a URL, shows a window, activates the app or reaches Launch Services.
@Suite("Links: reading an offstage:// link (ofs-ml8.28)")
struct OffstageLinkReadingTests {
    private func read(_ text: String) -> OffstageLink.Reading {
        guard let url = URL(string: text) else { return .ignored("not a URL") }
        return OffstageLink.read(url)
    }

    @Test("each action, with the host form and the path form, the scheme and action in any case")
    func actions() {
        #expect(read("offstage://reveal?session=Docs%20research") == .link(.reveal(session: "Docs research")))
        #expect(read("offstage://reveal?session=3f9a2c") == .link(.reveal(session: "3f9a2c")))
        #expect(read("offstage://settings") == .link(.settings(pane: nil)))
        #expect(read("offstage://settings/") == .link(.settings(pane: nil)))
        for pane in SettingsPane.allCases {
            #expect(read("offstage://settings?pane=\(pane.rawValue)") == .link(.settings(pane: pane)))
            #expect(read("offstage://settings?pane=\(pane.rawValue.uppercased())") == .link(.settings(pane: pane)))
        }
        #expect(read("offstage://pause") == .link(.pause))
        #expect(read("OFFSTAGE://Pause") == .link(.pause))
        #expect(read("offstage:pause") == .link(.pause))
        #expect(read("offstage:///pause") == .link(.pause))
        #expect(read("offstage:reveal?session=docs") == .link(.reveal(session: "docs")))
    }

    @Test("no link resumes: every form of resume is ignored, with a reason that says only the menu ends a pause")
    func noResume() {
        for text in ["offstage://resume", "OFFSTAGE://Resume", "offstage:resume", "offstage:///resume", "offstage://resume/",
                     "offstage://RESUME?all=1", "offstage:resume?session=docs"] {
            #expect(read(text) == .ignored(OffstageLink.noResume), "\(text)")
        }
        #expect(OffstageLink.noResume.contains("only Resume Agents"))
    }

    @Test("a session value is percent-decoded and trimmed; + stays a plus; a name with any characters is kept whole")
    func sessionValues() {
        #expect(read("offstage://reveal?session=%20%20docs%0A") == .link(.reveal(session: "docs")))
        #expect(read("offstage://reveal?session=a+b") == .link(.reveal(session: "a+b")))
        #expect(read("offstage://reveal?session=%E6%97%A5%E6%9C%AC%20%26%20co") == .link(.reveal(session: "日本 & co")))
        let longest = String(repeating: "x", count: OffstageLink.longestSessionValue)
        #expect(read("offstage://reveal?session=\(longest)") == .link(.reveal(session: longest)))
    }

    @Test("anything else is ignored, with a reason that repeats nothing from the link")
    func ignored() {
        // Each value is a marker no reason's fixed words contain, so a reason that repeats one is caught.
        let cases = [
            "https://reveal?session=zqdocs",
            "offstage-zqx://pause",
            "offstage://",
            "offstage:",
            "offstage://zqopen",
            "offstage://zqquit",
            "offstage://reveal",
            "offstage://reveal?session=",
            "offstage://reveal?session=%20",
            "offstage://reveal?session",
            "offstage://reveal?zqname=zqdocs",
            "offstage://reveal?session=zqdocs&session=zqother",
            "offstage://reveal?session=zqdocs&pane=general",
            "offstage://reveal?session=" + String(repeating: "zq", count: OffstageLink.longestSessionValue),
            "offstage://settings?pane=",
            "offstage://settings?pane=zqfolder",
            "offstage://settings?zqtab=general",
            "offstage://pause?zqall=1",
            "offstage://resume?session=zqdocs",
            "offstage://pause/zqnow",
            "offstage://pause#zqnow",
            "offstage://zquser@pause",
            "offstage://pause:8123",
            "offstage:pause/zqnow",
        ]
        for text in cases {
            guard case .ignored(let reason) = read(text) else {
                Issue.record("\(text) was read as an action")
                continue
            }
            #expect(!reason.isEmpty)
            for value in ["zq", "8123"] {
                #expect(!reason.contains(value), "\(text): the reason repeats \(value): \(reason)")
            }
        }
    }

    @Test("the scheme is the one OffstageIdentity names and offstage-mcp --identifiers prints")
    func scheme() {
        #expect(OffstageIdentity.urlScheme == "offstage")
        #expect(OffstageIdentity.all.contains { $0.key == "urlScheme" && $0.value == OffstageIdentity.urlScheme })
    }
}

@Suite("Links: the session a reveal names (ofs-ml8.28)")
struct LinkSessionMatchTests {
    private let sessions = [
        LinkSessionCandidate(claudeSessionID: "3F9A2C1D-0000-4000-8000-000000000001", sessionName: "Docs research"),
        LinkSessionCandidate(claudeSessionID: "0b2d44aa-0000-4000-8000-000000000002", sessionName: nil),
        LinkSessionCandidate(claudeSessionID: "0b2d4499-0000-4000-8000-000000000003", sessionName: "Straße"),
        LinkSessionCandidate(claudeSessionID: "77aa0011-0000-4000-8000-000000000004", sessionName: "ｄｏｃｓ"),
    ]

    @Test("by full id or the menu's 6-character id, ignoring case, and by name as names compare for uniqueness")
    func finds() {
        #expect(LinkSessionMatch.find("3f9a2c1d-0000-4000-8000-000000000001", among: sessions) == .session(sessions[0].claudeSessionID))
        #expect(LinkSessionMatch.find("3f9a2c", among: sessions) == .session(sessions[0].claudeSessionID))
        #expect(LinkSessionMatch.find("docs research", among: sessions) == .session(sessions[0].claudeSessionID))
        #expect(LinkSessionMatch.find("DOCS  RESEARCH", among: sessions) == .session(sessions[0].claudeSessionID), "spaces collapse as in a name")
        #expect(LinkSessionMatch.find("STRASSE", among: sessions) == .session(sessions[2].claudeSessionID))
        #expect(LinkSessionMatch.find("docs", among: sessions) == .session(sessions[3].claudeSessionID), "width folded")
        #expect(LinkSessionMatch.find("0b2d44aa-0000-4000-8000-000000000002", among: sessions) == .session(sessions[1].claudeSessionID))
    }

    @Test("a value no session answers to is none; one that two answer to is ambiguous and reveals nothing")
    func noneAndAmbiguous() {
        #expect(LinkSessionMatch.find("Docs", among: []) == .none)
        #expect(LinkSessionMatch.find("Docs researc", among: sessions) == .none, "no prefix of a name")
        #expect(LinkSessionMatch.find("3f9a2", among: sessions) == .none, "no shorter id than the menu shows")
        #expect(LinkSessionMatch.find("3f9a2c1d", among: sessions) == .none, "no longer prefix either")
        #expect(LinkSessionMatch.find("0b2d44", among: sessions) == .ambiguous(2), "two sessions share the short id")
        let clash = sessions + [LinkSessionCandidate(claudeSessionID: "abcdef01-0000-4000-8000-000000000005", sessionName: "3f9a2c")]
        #expect(LinkSessionMatch.find("3f9a2c", among: clash) == .ambiguous(2), "one session's name is another's short id")
    }

    @Test("a value longer than a name can be never matches a name by its first 40 characters")
    func longValue() {
        let name = String(repeating: "n", count: 40)
        let candidates = [LinkSessionCandidate(claudeSessionID: "id-1", sessionName: name)]
        #expect(LinkSessionMatch.find(name, among: candidates) == .session("id-1"))
        #expect(LinkSessionMatch.find(name + "n", among: candidates) == .none)
    }
}

/// What the stand-in seams saw, in order.
@MainActor
private final class LinkRecorder {
    var events: [String] = []
    var lines: [String] = []
    var sessions: [LinkSessionCandidate] = [
        LinkSessionCandidate(claudeSessionID: "3f9a2c1d-0000-4000-8000-000000000001", sessionName: "Docs research"),
        LinkSessionCandidate(claudeSessionID: "0b2d44aa-0000-4000-8000-000000000002", sessionName: nil),
        LinkSessionCandidate(claudeSessionID: "0b2d4499-0000-4000-8000-000000000003", sessionName: nil),
    ]
    var holds = 0

    func links() -> AppLinks {
        AppLinks(seams: AppLinks.Seams(
            sessions: { self.sessions },
            reveal: { id in
                self.events.append("reveal \(id) begins")
                await Task.yield()
                self.events.append("reveal \(id) ends")
            },
            showSettings: { pane in self.events.append("settings \(pane?.rawValue ?? "last")") },
            pauseAll: { self.events.append("pause") },
            beginPersonAction: {
                self.holds += 1
                self.events.append("begin")
            },
            endPersonAction: {
                self.holds -= 1
                self.events.append("end")
            }),
            log: { self.lines.append($0) })
    }
}

@MainActor
@Suite("Links: each does what its menu item does, held as the person's (ofs-ml8.28)", .serialized)
struct AppLinksTests {
    private func url(_ text: String) -> URL { URL(string: text)! }

    @Test("pause and Settings run at once inside the person's span, with one log line naming the sender")
    func actions() {
        let recorder = LinkRecorder()
        let links = recorder.links()
        links.launchFinished()
        links.receive([url("offstage://pause")], sender: "Shortcuts (pid 123)")
        links.receive([url("offstage://settings?pane=profiles"), url("offstage://settings")], sender: nil)
        #expect(recorder.events == ["begin", "pause", "end",
                                    "begin", "settings profiles", "end", "begin", "settings last", "end"])
        #expect(recorder.holds == 0)
        #expect(recorder.lines == ["link: pause every session (sent by Shortcuts (pid 123))",
                                   "link: open Settings at Profiles",
                                   "link: open Settings"])
    }

    @Test("a resume link lifts nothing: only the span and one log line naming who sent it")
    func resumeDoesNothing() {
        let recorder = LinkRecorder()
        let links = recorder.links()
        links.launchFinished()
        links.receive([url("offstage://pause"), url("offstage://resume"), url("offstage:RESUME")], sender: "zsh (pid 77)")
        #expect(recorder.events == ["begin", "pause", "end", "begin", "end", "begin", "end"], "nothing resumes")
        #expect(recorder.holds == 0)
        #expect(recorder.lines == ["link: pause every session (sent by zsh (pid 77))",
                                   "link ignored (sent by zsh (pid 77)): \(OffstageLink.noResume)",
                                   "link ignored (sent by zsh (pid 77)): \(OffstageLink.noResume)"])
    }

    @Test("a reveal runs the menu row's reveal for the one session the value names, and holds the span until it is done")
    func reveal() async {
        let recorder = LinkRecorder()
        let links = recorder.links()
        links.launchFinished()
        links.receive([url("offstage://reveal?session=docs%20research")], sender: "Shortcuts (pid 9)")
        #expect(recorder.holds == 1, "held while the reveal runs")
        await links.revealTask?.value
        #expect(recorder.events == ["begin", "reveal 3f9a2c1d-0000-4000-8000-000000000001 begins",
                                    "reveal 3f9a2c1d-0000-4000-8000-000000000001 ends", "end"])
        #expect(recorder.holds == 0)
        #expect(recorder.lines == ["link: reveal a session (sent by Shortcuts (pid 9))"])
    }

    @Test("an unknown or ambiguous session, or a link Offstage does not read, does nothing but one log line, and lets go")
    func ignored() {
        let recorder = LinkRecorder()
        let links = recorder.links()
        links.launchFinished()
        links.receive([url("offstage://reveal?session=billing"), url("offstage://reveal?session=0b2d44"),
                       url("offstage://open?folder=%2FUsers%2Fsomeone%2Fclients"), url("file:///private/tmp/someone/clients/notes.txt")],
                      sender: nil)
        #expect(recorder.events == ["begin", "end", "begin", "end", "begin", "end", "begin", "end"], "nothing but the span")
        #expect(recorder.lines.count == 4, "one line each: \(recorder.lines)")
        #expect(recorder.lines[0] == "link: reveal ignored: no session has that id or name")
        #expect(recorder.lines[1] == "link: reveal ignored: 2 sessions answer to that value")
        for line in recorder.lines {
            for value in ["billing", "0b2d44", "someone", "clients", "notes", "3f9a2c"] {
                #expect(!line.contains(value), "the log repeats \(value): \(line)")
            }
        }
    }

    @Test("links that come before the launch has finished wait, then run in order; later ones run at once")
    func waitForLaunch() async {
        let recorder = LinkRecorder()
        let links = recorder.links()
        links.receive([url("offstage://settings?pane=about")], sender: "open (pid 5)")
        links.receive([url("offstage://pause")], sender: nil)
        #expect(links.hasPending)
        #expect(recorder.events.isEmpty, "nothing runs during the launch")
        links.launchFinished()
        #expect(!links.hasPending)
        #expect(recorder.events == ["begin", "settings about", "end", "begin", "pause", "end"])
        links.launchFinished()
        links.receive([url("offstage://settings?pane=general")], sender: nil)
        #expect(recorder.events.suffix(3) == ["begin", "settings general", "end"])
    }
}

/// The pause a link sets is the menu's, logged as the link's; a link never ends a pause.
@Suite("Links: pause as the menu does, and never resume (ofs-ml8.28)")
struct LinkPauseTests {
    private final class Lines: Sendable {
        private let lines = Mutex<[(text: String, isError: Bool)]>([])
        var all: [String] { lines.withLock { $0.map(\.text) } }
        var errors: [String] { lines.withLock { $0.filter(\.isError).map(\.text) } }
        var write: @Sendable (String, Bool) -> Void { { line, isError in self.lines.withLock { $0.append((line, isError)) } } }
    }

    @Test("a link's pause is stored and logged like the menu's, naming the link; a link's resume is refused")
    func pause() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-link-pause-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        let lines = Lines()
        let pause = AppPause(settings: SettingsStore(stateDirectory: state), log: lines.write)
        #expect(pause.setPaused(true, from: .link).changed == true)
        #expect(pause.pause.isPaused)
        #expect(SettingsStore(stateDirectory: state).current.allSessionsPaused)
        // Any local process can open a link, so a resume from one is refused: the pause and the stored value stay.
        let refused = pause.setPaused(false, from: .link)
        #expect(refused.changed == false && refused.paused)
        #expect(pause.pause.isPaused)
        #expect(SettingsStore(stateDirectory: state).current.allSessionsPaused)
        #expect(pause.setPaused(false, from: .menu).changed == true)
        #expect(lines.all == ["pause: every session paused from an offstage:// link",
                              "pause: a resume from an offstage:// link was refused; only Resume Agents ends a pause",
                              "pause: every session resumed from the status menu; 0 call(s) refused while paused"])
        #expect(lines.errors == ["pause: a resume from an offstage:// link was refused; only Resume Agents ends a pause"])
    }
}

/// The Info.plist template bundle.zsh writes the bundle's Info.plist from (scripts/lib/info-plist.jq), run through the same
/// jq and plutil steps with the identifiers; nothing is bundled or registered.
@Suite("Links: the scheme in Info.plist (ofs-ml8.28)")
struct InfoPlistTemplateTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func run(_ executable: String, _ arguments: [String], input: Data? = nil) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let inputPipe = Pipe()
        if input != nil { process.standardInput = inputPipe }
        try process.run()
        if let input {
            inputPipe.fileHandleForWriting.write(input)
            try inputPipe.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(executable) \(arguments)")
        return data
    }

    @Test("the template registers the offstage scheme under the bundle id and keeps the other keys", .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/jq")))
    func template() throws {
        let template = Self.root.appending(path: "scripts/lib/info-plist.jq").path
        let json = try run("/usr/bin/jq", [
            "-n", "--arg", "id", OffstageIdentity.bundleIdentifier, "--arg", "exe", OffstageIdentity.appExecutableName,
            "--arg", "scheme", OffstageIdentity.urlScheme, "--arg", "version", "1.2.3", "--arg", "build", "45",
            "-f", template])
        let xml = try run("/usr/bin/plutil", ["-convert", "xml1", "-o", "-", "--", "-"], input: json)
        let plist = try #require(try PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any])
        let types = try #require(plist["CFBundleURLTypes"] as? [[String: Any]])
        #expect(types.count == 1)
        #expect(types.first?["CFBundleURLSchemes"] as? [String] == [OffstageIdentity.urlScheme])
        #expect(types.first?["CFBundleURLName"] as? String == OffstageIdentity.bundleIdentifier)
        #expect(types.first?["CFBundleTypeRole"] as? String == "Viewer")
        #expect(plist["CFBundleIdentifier"] as? String == OffstageIdentity.bundleIdentifier)
        #expect(plist["CFBundleExecutable"] as? String == OffstageIdentity.appExecutableName)
        #expect(plist["LSUIElement"] as? Bool == true)
        #expect(plist["CFBundleShortVersionString"] as? String == "1.2.3" && plist["CFBundleVersion"] as? String == "45")
        #expect((plist["NSAppTransportSecurity"] as? [String: Bool])?["NSAllowsArbitraryLoadsInWebContent"] == true)
        // The Local Network prompt names what raises it, whoever started the page: a page in an agent session connecting to the
        // local network, usually after the agent opened a local address (ofs-1r4).
        #expect(plist["NSLocalNetworkUsageDescription"] as? String == "Offstage asks for this when a page in an agent's browser session "
            + "connects to a device on your local network, such as a router or printer. Agent sessions block websites' own requests to "
            + "the local addresses Offstage can recognize, so this usually follows an agent opening a local address.")
        #expect(plist["LSMinimumSystemVersion"] as? String == "27.0")
        #expect(plist["CFBundleDocumentTypes"] == nil, "no documents: a file never reaches the app by Launch Services")
    }

    @Test("bundle.zsh writes Info.plist from that template with the identifiers' urlScheme")
    func bundleScriptUsesTemplate() throws {
        let script = try String(contentsOf: Self.root.appending(path: "scripts/bundle.zsh"), encoding: .utf8)
        #expect(script.contains("-f $root/scripts/lib/info-plist.jq"))
        #expect(script.contains("--arg scheme $url_scheme"))
        #expect(script.contains("url_scheme=$(jq -r .urlScheme <<< $identifiers)"))
    }
}
