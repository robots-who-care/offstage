import Foundation
import OffstageEngine
import Testing

@testable import offstage_probe

@Suite("Probe client and serve options")
struct ProbeParsingTests {
    @Test("--key value, --key=value and bare flags become arguments; --probe picks the socket")
    func clientArguments() throws {
        let request = try ClientRequest.parse(command: "click", arguments: [
            "--probe", "m2", "--text", "Sign in", "--nth=2", "--allow-picker", "--js=return a=1",
        ])
        #expect(request.command == "click")
        #expect(request.socketPath.hasSuffix("build/probe/m2.sock"))
        #expect(request.arguments["text"] as? String == "Sign in")
        #expect(request.arguments["nth"] as? String == "2")
        #expect(request.arguments["allow-picker"] as? Bool == true)
        #expect(request.arguments["js"] as? String == "return a=1")
        #expect(request.arguments["probe"] == nil)
    }

    @Test("a bare word where a flag belongs is a usage error")
    func clientRejectsBareWords() {
        #expect(throws: ProbeError.self) { try ClientRequest.parse(command: "navigate", arguments: ["https://x"]) }
    }

    @Test("serve options: configs by letter or name, spike stores by name, unknown flags refused")
    func serveOptions() throws {
        let options = try ServeOptions.parse(["--probe", "itp", "--config", "b", "--store", "itp", "--nsevent", "--no-session"])
        #expect(options.probeName == "itp")
        #expect(options.config == .offscreen)
        #expect(options.store == .persistent(try StoreCatalog.entry(named: "itp")))
        #expect(options.enablesNSEventRoute)
        #expect(!options.opensMainSession)
        #expect(!options.allowsReveal)
        #expect(try ServeOptions.parse(["--config", "live"]).config == .live)
        #expect(throws: ProbeError.self) { try ServeOptions.parse(["--store", "default"]) }
        #expect(throws: ProbeError.self) { try ServeOptions.parse(["--probe", "../x"]) }
        #expect(throws: ProbeError.self) { try ServeOptions.parse(["--reveal"]) }
    }

    @Test("arguments accept strings or JSON values, and durations stay in range")
    func arguments() throws {
        let arguments = ProbeArguments(values: ["times": "3", "seconds": 2.5, "kill": true, "live": "no"])
        #expect(try arguments.int("times") == 3)
        #expect(try arguments.seconds("seconds", default: 1) == .milliseconds(2500))
        #expect(arguments.flag("kill"))
        #expect(!arguments.flag("live"))
        #expect(arguments.sessionName == "main")
        #expect(throws: ProbeError.self) { try ProbeArguments(values: ["seconds": "900"]).seconds("seconds", default: 1) }
        #expect(throws: ProbeError.self) { try ProbeArguments(values: ["times": "x"]).int("times") }
    }

    @Test("tier2/tier3 flags: --kill, --flush with its timeout, --carry-cookies, --no-restore; defaults are a plain unload")
    func unloadRequest() throws {
        let plain = try UnloadRequest(ProbeArguments(values: [:]))
        #expect(!plain.kills && !plain.flushesCookies && !plain.carriesCookies && plain.restoresPage)
        #expect(try !UnloadRequest(ProbeArguments(values: ["no-restore": true])).restoresPage)
        #expect(plain.flushTimeout == .seconds(5))
        let flushed = try UnloadRequest(ProbeArguments(values: ["kill": true, "flush": "yes", "flush-timeout": "2.5"]))
        #expect(flushed.kills && flushed.flushesCookies && !flushed.carriesCookies)
        #expect(flushed.flushTimeout == .milliseconds(2500))
        #expect(try UnloadRequest(ProbeArguments(values: ["carry-cookies": true])).carriesCookies)
        #expect(throws: ProbeError.self) { try UnloadRequest(ProbeArguments(values: ["flush-timeout": "61"])) }
        #expect(throws: ProbeError.self) { try UnloadRequest(ProbeArguments(values: ["flush-timeout": "soon"])) }
    }

    @Test("quit exits by default and goes through NSApp.terminate with --graceful")
    func quitMode() {
        #expect(QuitMode(ProbeArguments(values: [:])) == .exit)
        #expect(QuitMode(ProbeArguments(values: ["graceful": true])) == .terminate)
        #expect(QuitMode(ProbeArguments(values: ["graceful": "no"])) == .exit)
    }
}

@Suite("Probe stores and replies")
struct ProbeReplyTests {
    @Test("spike stores have fixed identifiers with the spike prefix and unique names")
    func storeCatalog() throws {
        let names = StoreCatalog.entries.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(StoreCatalog.entries.allSatisfy { $0.identifier.uuidString.hasPrefix("5917E000-0000-4000-8000-") })
        #expect(try StoreCatalog.slot(named: "ephemeral") == .ephemeral)
        #expect(try StoreCatalog.entry(named: "github").identifier.uuidString == "5917E000-0000-4000-8000-000000000301")
        #expect(try StoreCatalog.entry(named: "cookie-loss-a").identifier.uuidString == "5917E000-0000-4000-8000-000000000711")
        #expect(try StoreCatalog.entry(named: "cookie-loss-b").identifier.uuidString == "5917E000-0000-4000-8000-000000000712")
    }

    @Test("URLs in replies drop query, fragment and credentials unless asked")
    func urlRedaction() {
        let url = URL(string: "https://user:pw@example.com/path?code=secret#frag")
        #expect(JSONValues.describe(url, full: false) as? String == "https://example.com/path?…")
        #expect(JSONValues.describe(URL(string: "https://example.com/a"), full: false) as? String == "https://example.com/a")
        #expect(JSONValues.describe(url, full: true) as? String == "https://user:pw@example.com/path?code=secret#frag")
        #expect(JSONValues.describe(nil, full: false) is NSNull)
    }

    @Test("replies encode optionals, dates, non-finite numbers and short decimals")
    func encoding() throws {
        let missing: String? = nil
        let reply: [String: Any] = ["missing": missing as Any, "ratio": 2.1, "bad": Double.nan, "flag": true, "count": 3]
        let decoded = try #require(try JSONSerialization.jsonObject(with: JSONValues.encode(reply)) as? [String: Any])
        #expect(decoded["missing"] is NSNull)
        #expect(decoded["bad"] is NSNull)
        #expect(decoded["flag"] as? Bool == true)
        #expect(decoded["count"] as? Int == 3)
        #expect(String(decoding: JSONValues.encode(["ratio": 2.1]), as: UTF8.self) == #"{"ratio":2.1}"#)
    }

    @Test("settle options: provisional defaults, signal names, sleep-only comparison, nothing after an action unless asked")
    func settleOptions() throws {
        let plain = try #require(try SettleOptions(ProbeArguments(values: [:]), isExplicit: true))
        #expect(plain.waits && plain.sleep == nil)
        #expect(plain.request.quietWindow == .milliseconds(500) && plain.request.cap == .seconds(10))
        #expect(plain.request.signals == Set(SettleSignal.allCases) && plain.request.unthrottlesTimers && plain.request.longRequestLimit == nil)
        #expect(try SettleOptions(ProbeArguments(values: [:]), isExplicit: false) == nil)

        let sleepOnly = try #require(try SettleOptions(ProbeArguments(values: ["sleep-ms": "2000"]), isExplicit: true))
        #expect(!sleepOnly.waits && sleepOnly.sleep == .seconds(2))
        let both = try #require(try SettleOptions(ProbeArguments(values: ["sleep-ms": "2000", "settle": true]), isExplicit: false))
        #expect(both.waits && both.sleep == .seconds(2))

        let tuned = try #require(try SettleOptions(ProbeArguments(values: [
            "settle": true, "quiet-ms": "800", "cap-ms": "4000", "signals": "network,dom", "long-request-ms": "3000", "keep-throttling": true,
        ]), isExplicit: false))
        #expect(tuned.request.quietWindow == .milliseconds(800) && tuned.request.cap == .seconds(4))
        #expect(tuned.request.signals == [.network, .dom] && tuned.request.longRequestLimit == .seconds(3) && !tuned.request.unthrottlesTimers)
        #expect(throws: ProbeError.self) { try SettleOptions(ProbeArguments(values: ["signals": "paint"]), isExplicit: true) }
        #expect(throws: ProbeError.self) { try SettleOptions(ProbeArguments(values: ["cap-ms": "-1"]), isExplicit: true) }
        #expect(throws: ProbeError.self) { try SettleOptions(ProbeArguments(values: ["long-request-ms": "0"]), isExplicit: true) }
    }

    @Test("a settle record carries signals, timings and request kinds, and encodes as JSON")
    func settleRecord() throws {
        let outcome = SettleOutcome(reason: .cap, request: .provisional, met: [.navigation, .dom], startedAt: Date(timeIntervalSince1970: 1),
                                    elapsed: .milliseconds(10_000), inFlight: 1,
                                    openRequests: [SettleOpenRequest(kind: "xhr", method: "GET", age: .seconds(12), excludedAs: nil, isLong: false,
                                                                     keptAcrossCommit: true)],
                                    sinceLastMutation: .seconds(3), framesRead: 2, domReads: 4, domReadFailures: 1, lastDOMReadFailure: .timedOut,
                                    networkChanges: [NetworkCountChange(offset: .zero, count: 1)])
        let json = SettleRecord.json(outcome)
        #expect(json["settled"] as? Bool == false && json["reason"] as? String == "cap")
        #expect(json["unmet"] as? [String] == ["network"] && json["met"] as? [String] == ["navigation", "dom"])
        #expect((json["open"] as? [[String: Any]])?.first?["kind"] as? String == "xhr")
        #expect((json["open"] as? [[String: Any]])?.first?["keptAcrossCommit"] as? Bool == true)
        #expect(json["domReadFailures"] as? Int == 1 && json["lastDOMReadFailure"] as? String == "timedOut")
        let text = String(decoding: JSONValues.encode(json), as: UTF8.self)
        #expect(text.contains("\"inFlight\":1") && !text.contains("http"))
    }

    @Test("the action log keeps a URL argument without its query, fragment or credentials")
    @MainActor
    func loggedURL() {
        let logged = ActionLog.loggable(ProbeArguments(values: ["url": "https://u:p@example.test/a?code=1#x", "settle": true]), command: "navigate")
        #expect(logged["url"] as? String == "https://example.test/a?…")
        #expect(logged["settle"] as? Bool == true)
    }
}
