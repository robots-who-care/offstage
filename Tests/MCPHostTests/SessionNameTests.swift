import Foundation
import MCP
import MCPTools
import OffstageEngine
import RelayWire
import Synchronization
import Testing
@testable import MCPHost

/// Session names (ofs-ml8.16).
@Suite("Session names: sanitizing")
struct SessionNameSanitizingTests {
    private func sanitized(_ raw: String) -> String? { SessionName(sanitizing: raw)?.text }

    @Test("a plain name passes unchanged")
    func plain() {
        #expect(sanitized("Docs research") == "Docs research")
        #expect(SessionName(sanitizing: "Docs research")?.wasShortened == false)
    }

    @Test("line breaks of every kind become spaces, so the name is one line")
    func oneLine() {
        #expect(sanitized("Docs\nresearch") == "Docs research")
        #expect(sanitized("Docs\r\nresearch") == "Docs research")
        #expect(sanitized("Docs\u{2028}research\u{2029}two\u{85}three") == "Docs research two three")
    }

    @Test("the ends are trimmed")
    func trimmed() {
        #expect(sanitized("   Docs  ") == "Docs")
        #expect(sanitized("\n\tDocs\t\n") == "Docs")
    }

    @Test("runs of whitespace, tabs and no-break spaces included, collapse to one space")
    func collapsed() {
        #expect(sanitized("Docs \t\n  research") == "Docs research")
        #expect(sanitized("Docs\u{00A0}\u{3000}research") == "Docs research")
    }

    @Test("control characters are removed")
    func controls() {
        #expect(sanitized("Do\u{0}cs\u{7}\u{1B}[31m") == "Docs[31m")
        #expect(sanitized("Do\u{7F}c\u{9B}s") == "Docs")
    }

    @Test("bidirectional overrides, embeddings, isolates and marks are removed")
    func bidi() {
        #expect(sanitized("abc\u{202E}fed\u{202C}") == "abcfed")
        #expect(sanitized("\u{202A}a\u{202B}b\u{202D}c\u{202C}") == "abc")
        #expect(sanitized("\u{2066}a\u{2067}b\u{2068}c\u{2069}") == "abc")
        #expect(sanitized("a\u{200E}b\u{200F}c\u{061C}") == "abc")
    }

    @Test("invisible zero-width characters that could make two names look alike are removed; joiners stay")
    func invisibles() {
        #expect(sanitized("Do\u{200B}cs\u{2060}\u{FEFF}") == "Docs")
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        #expect(sanitized("Team \(family)") == "Team \(family)")
    }

    @Test("the name is cut to 40 characters, counted as grapheme clusters, and trimmed after the cut")
    func length() throws {
        let exact = String(repeating: "a", count: 40)
        #expect(sanitized(exact) == exact)
        #expect(SessionName(sanitizing: exact)?.wasShortened == false)

        let long = try #require(SessionName(sanitizing: String(repeating: "b", count: 55)))
        #expect(long.text == String(repeating: "b", count: 40))
        #expect(long.wasShortened)

        // An accented letter written as two scalars and a flag of two scalars count as one each.
        let accented = String(repeating: "e\u{301}", count: 45)
        #expect(sanitized(accented)?.count == 40)
        #expect(sanitized(accented)?.unicodeScalars.count == 80)
        let flags = String(repeating: "\u{1F1EB}\u{1F1F7}", count: 41)
        #expect(sanitized(flags)?.count == 40)

        // A cut that lands on a space leaves no trailing space.
        #expect(sanitized(String(repeating: "c", count: 39) + " tail") == String(repeating: "c", count: 39))
    }

    @Test("a name that is empty once sanitized is no name")
    func empty() {
        #expect(SessionName(sanitizing: "") == nil)
        #expect(SessionName(sanitizing: "  \n\t ") == nil)
        #expect(SessionName(sanitizing: "\u{202E}\u{2066}\u{0}\u{200B}") == nil)
    }

    @Test("other invisible characters are removed: soft hyphen, fillers, blanks, tags, stray selectors")
    func otherInvisibles() {
        #expect(sanitized("do\u{00AD}cs\u{00AD}") == "docs")
        #expect(sanitized("a\u{180E}b\u{2061}c\u{FFF9}d\u{0600}e") == "abcde")
        #expect(sanitized("\u{3164}Docs\u{FFA0}\u{115F}\u{1160}") == "Docs")
        #expect(sanitized("Docs\u{2800}\u{FFFC}") == "Docs")
        #expect(sanitized("Do\u{034F}cs\u{17B4}") == "Docs")
        // Tag characters carry hidden text after anything but the three flags written with them.
        #expect(sanitized("Docs\u{E0001}\u{E0068}\u{E0069}\u{E007F}") == "Docs")
        #expect(sanitized("\u{1F3F4}\u{E0078}\u{E0078}\u{E007F} Docs") == "\u{1F3F4} Docs")
        // Variation selectors other than the emoji ones, and those after a non-emoji, go.
        #expect(sanitized("Docs\u{FE00}\u{E0100}\u{180B}") == "Docs")
        #expect(sanitized("Docs\u{FE0F}") == "Docs")
    }

    @Test("emoji keep their presentation selectors, keycaps, joiners and tag flags")
    func emoji() {
        let heart = "\u{2764}\u{FE0F}"
        let heartOnFire = "\u{2764}\u{FE0F}\u{200D}\u{1F525}"
        let keycap = "1\u{FE0F}\u{20E3}"
        let england = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}"
        let coder = "\u{1F469}\u{1F3FD}\u{200D}\u{1F4BB}"
        for name in [heart, heartOnFire, keycap, england, coder, "\(heart) Docs \(england)"] {
            #expect(sanitized(name) == name)
        }
        // One selector per emoji: a repeated one is dropped.
        #expect(sanitized("\(heart)\u{FE0F}") == heart)
    }

    @Test("joiners stay only between two visible characters")
    func joiners() {
        // Persian and Devanagari need them between letters.
        #expect(sanitized("\u{0645}\u{06CC}\u{200C}\u{062E}") == "\u{0645}\u{06CC}\u{200C}\u{062E}")
        #expect(sanitized("\u{0930}\u{094D}\u{200D}\u{092F}") == "\u{0930}\u{094D}\u{200D}\u{092F}")
        // At an end, next to a space, or in a run, a joiner joins nothing.
        #expect(sanitized("\u{200D}Docs\u{200C}") == "Docs")
        #expect(sanitized("Docs \u{200D} research") == "Docs research")
        #expect(sanitized("Docs\u{200D}\u{200D}\u{200C}x") == "Docs\u{200C}x")
        #expect(sanitized("a\u{200D}\u{301}") == "a")
        #expect(SessionName(sanitizing: "\u{200D}\u{200C}") == nil)
    }

    @Test("a combining mark with nothing to combine with is removed")
    func strayMarks() {
        #expect(sanitized("\u{301}Docs") == "Docs")
        #expect(sanitized("Docs \u{301}\u{302}research") == "Docs research")
        #expect(sanitized("Caf\u{65}\u{301}") == "Caf\u{65}\u{301}")
    }

    @Test("a name with nothing visible left is no name, whatever invisible characters it had")
    func invisibleOnly() {
        for raw in ["\u{00AD}", "\u{00AD}\u{00AD} \u{00AD}", "\u{3164}\u{3164}", "\u{2800}", "\u{FE0F}\u{FE00}",
                    "\u{E0041}\u{E0042}", "\u{301}\u{20E3}", "\u{180E}\u{FFA0}\u{115F}"] {
            #expect(SessionName(sanitizing: raw) == nil, "\(raw.unicodeScalars.map { String($0.value, radix: 16) })")
        }
    }

    @Test("a cut never leaves a joiner at the end")
    func cutJoiner() throws {
        // The 40th character is "a" plus the joiner that tied it to the next letter.
        let name = try #require(SessionName(sanitizing: String(repeating: "a", count: 40) + "\u{200D}b"))
        #expect(name.text == String(repeating: "a", count: 40))
        #expect(name.wasShortened)
    }

    @Test("names compare ignoring case, after sanitizing")
    func comparison() throws {
        let a = try #require(SessionName(sanitizing: "Docs Research"))
        let b = try #require(SessionName(sanitizing: "  docs\n RESEARCH "))
        #expect(a.text != b.text)
        #expect(a.comparisonKey == b.comparisonKey)
        #expect(SessionName.comparisonKey(of: "Straße") == SessionName.comparisonKey(of: "STRASSE"))
        // Canonically equivalent spellings are the same name.
        #expect(SessionName.comparisonKey(of: "Caf\u{E9}") == SessionName.comparisonKey(of: "cafe\u{301}"))
    }

    @Test("names that look alike compare alike: invisible joiners and selectors, and full-width letters")
    func lookAlikes() throws {
        func key(_ raw: String) throws -> String { try #require(SessionName(sanitizing: raw)).comparisonKey }
        #expect(try key("docs") == key("do\u{00AD}cs\u{00AD}"))
        #expect(try key("docs") == key("do\u{200D}cs"))
        #expect(try key("docs") == key("d\u{200C}ocs"))
        #expect(try key("\u{2764} Docs") == key("\u{2764}\u{FE0F} Docs"))
        #expect(try key("docs") == key("\u{FF44}\u{FF4F}\u{FF43}\u{FF53}"))
        // Accents are visible, so they make a different name.
        #expect(try key("a\u{F1}o") != key("ano"))
    }
}

@Suite("Session names: uniqueness in the registry")
struct SessionNameUniquenessTests {
    private func name(_ raw: String) -> SessionName { SessionName(sanitizing: raw)! }

    @Test("the first name is applied and shows in the record")
    func firstName() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        #expect(try await fixture.registry.nameSession(name("Docs"), for: a) == .named(name("Docs")))
        #expect(fixture.record("claude-a")?.sessionName == "Docs")
        #expect(try await fixture.registry.sessionName(for: a) == "Docs")
        #expect(fixture.record("claude-a")?.engineSessionID == nil, "naming needs no browser")
    }

    @Test("a name a live session holds is refused, whatever its case, spacing, width or invisible characters")
    func clashWithLive() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        let b = fixture.attach("claude-b")
        _ = try await fixture.registry.nameSession(name("Docs Research"), for: a)

        for variant in ["Docs Research", "docs research", "DOCS RESEARCH", "  docs \n\t research  ", "Docs\u{202E} Research",
                        "Docs Research\u{00AD}", "Do\u{200D}cs Research", "\u{3164}Docs Research\u{E0041}",
                        "\u{FF24}ocs Research"] {
            let change = try await fixture.registry.nameSession(name(variant), for: b)
            #expect(change == .inUse(name(variant), current: nil), "\(variant)")
        }
        #expect(fixture.record("claude-b")?.sessionName == nil)
        #expect(fixture.record("claude-a")?.sessionName == "Docs Research")
    }

    @Test("a name a detached session holds is refused; the refused session keeps its own name")
    func clashWithDetached() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        let b = fixture.attach("claude-b")
        _ = try await fixture.registry.nameSession(name("Docs"), for: a)
        _ = try await fixture.registry.nameSession(name("Mail"), for: b)
        fixture.detach(a)
        #expect(fixture.record("claude-a")?.state == .detached)
        #expect(fixture.record("claude-a")?.sessionName == "Docs", "the name stays with a detached session")

        #expect(try await fixture.registry.nameSession(name("docs"), for: b) == .inUse(name("docs"), current: "Mail"))
        #expect(fixture.record("claude-b")?.sessionName == "Mail")
    }

    @Test("setting the session's own name again is not a clash; a new case is a respelling")
    func ownName() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        _ = try await fixture.registry.nameSession(name("Docs"), for: a)

        #expect(try await fixture.registry.nameSession(name(" Docs\n"), for: a) == .unchanged(name("Docs")))
        #expect(try await fixture.registry.nameSession(name("DOCS"), for: a) == .renamed(from: "Docs", to: name("DOCS")))
        #expect(fixture.record("claude-a")?.sessionName == "DOCS")
        #expect(try await fixture.registry.nameSession(name("Mail"), for: a) == .renamed(from: "DOCS", to: name("Mail")))
        #expect(fixture.record("claude-a")?.sessionName == "Mail")
    }

    @Test("a rename frees the old name for another session")
    func renameFreesOldName() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        let b = fixture.attach("claude-b")
        _ = try await fixture.registry.nameSession(name("Docs"), for: a)
        _ = try await fixture.registry.nameSession(name("Docs v2"), for: a)
        #expect(try await fixture.registry.nameSession(name("docs"), for: b) == .named(name("docs")))
    }

    @Test("a name is freed when its session is closed, and when it expires")
    func freedOnEnd() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        let b = fixture.attach("claude-b")
        _ = try await fixture.registry.nameSession(name("Docs"), for: a)
        #expect(try await fixture.registry.nameSession(name("Docs"), for: b) == .inUse(name("Docs"), current: nil))

        await fixture.registry.end(claudeSessionID: "claude-a")
        #expect(try await fixture.registry.nameSession(name("Docs"), for: b) == .named(name("Docs")))

        let c = fixture.attach("claude-c")
        _ = try await fixture.registry.nameSession(name("Mail"), for: c)
        fixture.detach(c)
        fixture.clock.advance(by: AttachmentLedger.defaultDetachedRetention + 1)
        #expect(await fixture.registry.endExpiredSessions() == ["claude-c"])
        #expect(try await fixture.registry.nameSession(name("mail"), for: b) == .renamed(from: "Docs", to: name("mail")))
    }

    @Test("the name survives a detach and reattach of the same Claude session")
    func survivesReattach() async throws {
        let fixture = RegistryFixture()
        let first = fixture.attach("claude-a")
        _ = try await fixture.registry.nameSession(name("Docs"), for: first)
        fixture.detach(first)
        let second = fixture.attach("claude-a")
        #expect(try await fixture.registry.sessionName(for: second) == "Docs")
        #expect(try await fixture.registry.nameSession(name("docs"), for: second) == .renamed(from: "Docs", to: name("docs")))
    }

    @Test("a new name or a rename tells the menu at once; a repeated or refused name does not")
    func tellsTheMenu() async throws {
        final class Count: Sendable { let value = Mutex(0) }
        let count = Count()
        let ledger = AttachmentLedger()
        let registry = SessionRegistry(engine: RecordingEngine(), ledger: ledger, sessionNamed: { count.value.withLock { $0 += 1 } })
        func caller(_ id: String) -> CallerIdentity {
            CallerIdentity(claudeSessionID: id, projectDirectory: nil, connectionID: ledger.attach(.fake(session: id)).connectionID)
        }
        let a = caller("claude-a"), b = caller("claude-b")

        _ = try await registry.nameSession(name("Docs"), for: a)
        _ = try await registry.nameSession(name("Docs v2"), for: a)
        #expect(count.value.withLock { $0 } == 2)
        _ = try await registry.nameSession(name("Docs v2"), for: a)
        _ = try await registry.nameSession(name("docs V2"), for: b)
        #expect(count.value.withLock { $0 } == 2)
    }

    @Test("sessions racing for one name: exactly one gets it")
    func race() async throws {
        let fixture = RegistryFixture()
        let callers = (0..<24).map { fixture.attach("claude-\($0)") }
        let registry = fixture.registry
        let changes = try await withThrowingTaskGroup(of: SessionNameChange.self) { group in
            for caller in callers {
                group.addTask { try await registry.nameSession(SessionName(sanitizing: "Shared")!, for: caller) }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(changes.filter { if case .named = $0 { true } else { false } }.count == 1)
        #expect(changes.filter { if case .inUse = $0 { true } else { false } }.count == 23)
        #expect(fixture.registry.ledger.snapshot().sessions.compactMap(\.sessionName) == ["Shared"])
    }

    @Test("a caller without a Claude session, or one never attached, cannot name anything")
    func unknownCallers() async {
        let fixture = RegistryFixture()
        let anonymous = fixture.attach(nil)
        await #expect(throws: EngineError.self) { try await fixture.registry.nameSession(name("Docs"), for: anonymous) }
        let stranger = CallerIdentity(claudeSessionID: "never-attached", projectDirectory: nil, connectionID: 99)
        await #expect(throws: EngineError.self) { try await fixture.registry.nameSession(name("Docs"), for: stranger) }
    }
}

/// The navigate tool's `session_name` through the real registry, with two Claude sessions.
@Suite("Session names: navigate")
struct SessionNameNavigateTests {
    private static let page = PageEngine.Page(url: URL(string: "https://a.test/one")!, title: "One", text: "first")

    private struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let a: CallerIdentity
        let b: CallerIdentity
        let tool: NavigateTool

        init() {
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            a = CallerIdentity(claudeSessionID: "claude-a", projectDirectory: "/work",
                               connectionID: ledger.attach(.fake(session: "claude-a")).connectionID)
            b = CallerIdentity(claudeSessionID: "claude-b", projectDirectory: "/work",
                               connectionID: ledger.attach(.fake(session: "claude-b")).connectionID)
            tool = NavigateTool(engine: engine, tabs: registry)
        }

        func call(_ caller: CallerIdentity, _ arguments: [String: Value]) async throws -> ToolReply {
            try await tool.run(ToolCall(tool: .navigate, arguments: arguments, caller: caller))
        }

        func open(_ caller: CallerIdentity, name: String) async throws -> ToolReply {
            try await call(caller, ["url": .string("https://a.test/one"), "session_name": .string(name)])
        }

        func name(of id: String) -> String? { registry.ledger.record(for: id)?.sessionName }
    }

    @Test("an accepted name: the page loads and the reply says the session is named")
    func accepted() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)

        let reply = try await rig.open(rig.a, name: "Docs research")

        #expect(!reply.isError)
        #expect(reply.page == PageContent(url: "https://a.test/one", title: "One"))
        #expect(reply.outcome == "Opened the page. Named this browser session \"Docs research\" in the Offstage menu.")
        #expect(rig.name(of: "claude-a") == "Docs research")
    }

    @Test("a refused name: the page still loads, nothing is renamed, and the reply asks for a different name")
    func refused() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        _ = try await rig.open(rig.a, name: "Docs research")

        let reply = try await rig.open(rig.b, name: "  docs   RESEARCH ")

        #expect(!reply.isError)
        #expect(reply.page?.url == "https://a.test/one" && reply.pageChanged == true)
        #expect(reply.outcome == "Opened the page. The session name \"docs RESEARCH\" is already used by another Offstage session, "
            + "so it was not applied and this session has no name. Choose a different name and set session_name again.")
        #expect(rig.name(of: "claude-b") == nil)
        #expect(rig.name(of: "claude-a") == "Docs research")

        _ = try await rig.open(rig.b, name: "Mail")
        let again = try await rig.open(rig.b, name: "DOCS research")
        #expect(again.outcome.hasSuffix("so it was not applied and this session keeps the name \"Mail\". Choose a different name and set session_name again."))
    }

    @Test("an ignored name: empty once sanitized, the page loads and the reply says it was ignored")
    func ignored() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)

        let reply = try await rig.open(rig.a, name: " \n\u{202E}\t")

        #expect(!reply.isError)
        #expect(reply.outcome == "Opened the page. The session_name was ignored: nothing visible was left once line breaks, "
            + "control and invisible characters and extra spaces were removed.")
        #expect(rig.name(of: "claude-a") == nil)
    }

    @Test("a rename, the same name again, and a shortened name each say what happened")
    func renameAndRepeat() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        _ = try await rig.open(rig.a, name: "Docs")

        #expect(try await rig.open(rig.a, name: "Docs v2").outcome
            == "Opened the page. Renamed this browser session from \"Docs\" to \"Docs v2\".")
        #expect(try await rig.open(rig.a, name: "Docs v2").outcome
            == "Opened the page. This browser session is already named \"Docs v2\"; session_name is only needed again to rename it.")
        let long = String(repeating: "x", count: 50)
        #expect(try await rig.open(rig.a, name: long).outcome
            == "Opened the page. Renamed this browser session from \"Docs v2\" to \"\(String(repeating: "x", count: 40))\". It was cut to 40 characters.")
    }

    @Test("without session_name the reply is as before and the name is left alone")
    func unset() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        _ = try await rig.open(rig.a, name: "Docs")

        let reply = try await rig.call(rig.a, ["url": .string("https://a.test/one")])
        #expect(reply.outcome == "Opened the page.")
        #expect(rig.name(of: "claude-a") == "Docs")
    }

    @Test("a failed navigation still names the session and says so in the error")
    func failedNavigation() async throws {
        let rig = Rig()
        let reply = try await rig.call(rig.a, ["url": .string("https://nowhere.test/"), "session_name": .string("Docs")])

        #expect(reply.isError)
        #expect(reply.outcome.hasPrefix("navigation failed; the error is in the page block."), "\(reply.outcome)")
        #expect(reply.page?.body?.contains("host name could not be resolved") == true)
        #expect(reply.outcome.hasSuffix("Named this browser session \"Docs\" in the Offstage menu."))
        #expect(rig.name(of: "claude-a") == "Docs")
    }

    @Test("a name the registry cannot apply is a note, not an error: the page still loads")
    func namingError() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        // A naming seam that always fails stands in for a session whose record went away mid-call.
        let tool = NavigateTool(engine: rig.engine, tabs: FailingNaming(registry: rig.registry))
        let reply = try await tool.run(ToolCall(
            tool: .navigate, arguments: ["url": .string("https://a.test/one"), "session_name": .string("Docs")], caller: rig.a))

        #expect(!reply.isError)
        #expect(reply.page?.url == "https://a.test/one")
        #expect(reply.outcome == "Opened the page. The session_name was not applied (invalid request: Claude session claude-a is not attached to Offstage).")
        #expect(rig.name(of: "claude-a") == nil)
    }

    @Test("a refused request names nothing; a session_name that is not a string is refused")
    func badRequests() async throws {
        let rig = Rig()
        await #expect(throws: EngineError.self) { try await rig.call(rig.a, ["session_name": .string("Docs")]) }
        await #expect(throws: EngineError.self) {
            try await rig.call(rig.a, ["url": .string("https://a.test/one"), "session_name": .int(4)])
        }
        #expect(rig.name(of: "claude-a") == nil)
        #expect(await rig.engine.tabsOpened == 0)
    }

    @Test("the name reaches the agent through the response contract on the outcome line")
    func rendered() async throws {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        let handler = ContractToolHandler(runner: rig.tool, contract: ResponseContract())
        let result = try await handler.handle(ToolCall(
            tool: .navigate, arguments: ["url": .string("https://a.test/one"), "session_name": .string("Docs\nresearch")],
            caller: rig.a))
        guard case .text(let text, _, _)? = result.content.first else { Issue.record("no text"); return }
        #expect(text.hasPrefix("Opened the page. Named this browser session \"Docs research\" in the Offstage menu.\npageChanged: true\n"))
    }
}

@Suite("Session names: where they are read")
struct SessionNameReadersTests {
    @Test("tabs list reports the session's name; an unnamed session's list says nothing of names")
    func tabsList() async throws {
        let fixture = RegistryFixture()
        let caller = fixture.attach("claude-tabs")
        let tool = TabsTool(engine: fixture.engine, tabs: fixture.registry)
        func list() async throws -> ToolReply { try await tool.run(ToolCall(tool: .tabs, arguments: [:], caller: caller)) }

        #expect(try await list().outcome == "There are no open tabs. Navigate, or open one with action new.")
        _ = try await fixture.registry.nameSession(SessionName(sanitizing: "Docs")!, for: caller)
        #expect(try await list().outcome == "There are no open tabs. Navigate, or open one with action new. Session name: \"Docs\".")
        let tab = try await fixture.registry.openTab(for: caller)
        #expect(try await list().outcome == "1 open tab. Current: \(tab). Session name: \"Docs\".")
    }

    @Test("the menubar summary and status --json carry the name")
    func summaryAndStatus() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        fixture.clock.advance(by: 1)  // the listings order sessions by when they first attached
        _ = fixture.attach("claude-b")
        _ = try await fixture.registry.nameSession(SessionName(sanitizing: "Docs")!, for: a)

        let summaries = MCPHostService.summaries(of: fixture.registry.ledger.snapshot().sessions, calls: [:])
        #expect(summaries.map(\.sessionName) == ["Docs", nil])

        let report = await StatusReporter(ledger: fixture.registry.ledger, registry: fixture.registry, commands: nil)
            .report(includeWindows: false)
        #expect(report.sessions.map(\.sessionName) == ["Docs", nil])
        let json = report.jsonString()
        #expect(json.contains(#""session_name":"Docs""#))
        let decoded = try StatusJSON.decode(StatusReport.self, from: json)
        #expect(decoded.sessions.first?.sessionName == "Docs")
    }
}

/// The registry's tab resolving, with naming that always fails as if the session were gone.
private struct FailingNaming: TabResolving, SessionNaming {
    let registry: SessionRegistry

    func resolveTab(for caller: CallerIdentity, requested: String?) async throws -> TabTarget {
        try await registry.resolveTab(for: caller, requested: requested)
    }

    func nameSession(_ name: SessionName, for caller: CallerIdentity) async throws(EngineError) -> SessionNameChange {
        throw .invalidRequest("Claude session \(caller.claudeSessionID ?? "") is not attached to Offstage")
    }

    func sessionName(for caller: CallerIdentity) async throws(EngineError) -> String? { nil }
}
