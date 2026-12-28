import Foundation
import RelayWire
import Testing
@testable import HelperRelay

/// A running app and an `offstage-mcp` from different builds refuse each other's signature (ofs-7cz.17). The helper
/// turns that into a message saying what to do, instead of "Offstage is starting" or a hold that never ends.
@Suite("App refusal")
struct AppRefusalTests {
    private let initialize = #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#
    private let listTools = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#

    private func errorObject(_ text: String) throws -> [String: Any] {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        return try #require(object["error"] as? [String: Any])
    }

    @Test("XPC's descriptions are read as refusals only for Peer Forbidden and Connection interrupted")
    func classification() {
        #expect(AppRefusal(errorDescription: "Peer Forbidden") == .appFailedHelperCheck)
        #expect(AppRefusal(errorDescription: "no hello acknowledgement: Peer Forbidden") == .appFailedHelperCheck)
        #expect(AppRefusal(errorDescription: "Connection interrupted") == .droppedWithoutAnswer)
        #expect(AppRefusal(errorDescription: "Connection invalid") == nil)
        #expect(AppRefusal(errorDescription: "no acknowledgement within the connect timeout") == nil)
    }

    @Test("the messages say nothing was run, why, and that quitting Offstage fixes it")
    func messages() {
        let check = AppRefusal.appFailedHelperCheck.message()
        #expect(check.contains("different builds"))
        #expect(check.contains("nothing was run"))
        #expect(check.contains("quit Offstage from its menu bar icon"))
        let once = AppRefusal.droppedWithoutAnswer.message()
        #expect(once.contains("If this repeats"))
        let repeated = AppRefusal.droppedWithoutAnswer.message(attempts: 3)
        #expect(repeated.contains("3 times in a row"))
        #expect(repeated.contains("probably from different builds"))
        #expect(!repeated.contains("If this repeats"))
    }

    @Test("this helper refusing the app answers the held requests at once, warns once, and later ones too")
    func helperRefusesApp() throws {
        let harness = Harness()
        harness.claudeSends(initialize)
        #expect(harness.sink.frames.isEmpty)
        harness.onQueue { harness.link().fail("no hello acknowledgement: Peer Forbidden") }

        #expect(harness.sink.frames.count == 1)
        let error = try errorObject(harness.sink.texts[0])
        #expect(error["code"] as? Int == RelayError.appUnavailableCode)
        #expect((error["message"] as? String)?.contains("different builds") == true)
        let data = try #require(error["data"] as? [String: Any])
        #expect(data["retryable"] as? Bool == false)
        #expect(data["reason"] as? String == "app_refused")
        #expect(data["refusal"] as? String == "app_failed_helper_check")
        #expect(harness.warnings.warnings.count == 1)

        harness.claudeSends(listTools)
        #expect(harness.sink.frames.count == 2)
        #expect(harness.sink.texts[1].contains(#""id":1"#))
        #expect(harness.sink.texts[1].contains("app_refused"))
        #expect(harness.exits.exits.isEmpty)
    }

    @Test("the app dropping the hello unanswered three times in a row is a refusal; twice is still a hold")
    func appDropsHelper() async throws {
        let harness = Harness()
        harness.claudeSends(initialize)
        harness.onQueue { harness.link(0).fail("no hello acknowledgement: Connection interrupted") }
        #expect(await harness.waitUntil("second link") { harness.links.links.count == 2 })
        harness.onQueue { harness.link(1).appDisappears("Connection interrupted") }
        #expect(await harness.waitUntil("third link") { harness.links.links.count == 3 })
        #expect(harness.sink.frames.isEmpty)
        #expect(harness.warnings.warnings.isEmpty)

        harness.onQueue { harness.link(2).fail("no hello acknowledgement: Connection interrupted") }
        #expect(harness.sink.frames.count == 1)
        let error = try errorObject(harness.sink.texts[0])
        #expect((error["message"] as? String)?.contains("3 times in a row") == true)
        #expect(harness.warnings.warnings.count == 1)
    }

    @Test("another kind of failure in between starts the count again")
    func countResets() async {
        let harness = Harness()
        harness.claudeSends(initialize)
        harness.onQueue { harness.link(0).fail("Connection interrupted") }
        #expect(await harness.waitUntil("second link") { harness.links.links.count == 2 })
        harness.onQueue { harness.link(1).fail("Connection invalid") }
        #expect(await harness.waitUntil("third link") { harness.links.links.count == 3 })
        harness.onQueue { harness.link(2).fail("Connection interrupted") }
        #expect(await harness.waitUntil("fourth link") { harness.links.links.count == 4 })
        harness.onQueue { harness.link(3).fail("Connection interrupted") }
        #expect(await harness.waitUntil("fifth link") { harness.links.links.count == 5 })
        #expect(harness.sink.frames.isEmpty)
        #expect(harness.warnings.warnings.isEmpty)
    }

    @Test("once an attempt is acknowledged again (the user quit the old app) the relay works as usual")
    func recoversAfterAcknowledgement() async {
        let harness = Harness()
        harness.onQueue { harness.link(0).fail("Peer Forbidden") }
        harness.claudeSends(initialize)
        #expect(harness.sink.texts.count == 1)
        #expect(await harness.waitUntil("second link") { harness.links.links.count == 2 })
        harness.onQueue { harness.link(1).acknowledge() }
        harness.claudeSends(listTools)
        #expect(harness.link(1).sentTexts == [listTools])
        #expect(harness.sink.texts.count == 1)
    }

    @Test("an attempt that ends some other way (the app gone, a timeout) ends the refusal: requests wait again")
    func refusalEndsOnOtherFailure() async {
        let harness = Harness()
        harness.onQueue { harness.link(0).fail("Peer Forbidden") }
        #expect(harness.warnings.warnings.count == 1)
        #expect(await harness.waitUntil("second link") { harness.links.links.count == 2 })
        harness.onQueue { harness.link(1).fail("Connection invalid") }
        harness.claudeSends(initialize)
        #expect(harness.sink.frames.isEmpty)
        #expect(await harness.waitUntil("third link") { harness.links.links.count == 3 })
        harness.onQueue { harness.link(2).acknowledge() }
        #expect(harness.link(2).sentTexts == [initialize])
    }

    @Test("a refusal after a working connection replaces 'Offstage is restarting' with the refusal")
    func refusalAfterConnection() async throws {
        let harness = Harness()
        harness.onQueue { harness.link(0).acknowledge() }
        harness.onQueue { harness.link(0).appDisappears() }
        harness.onQueue { harness.link(1).fail("Peer Forbidden") }
        harness.claudeSends(listTools)
        let error = try errorObject(try #require(harness.sink.texts.last))
        #expect((error["message"] as? String)?.contains("different builds") == true)
    }
}
