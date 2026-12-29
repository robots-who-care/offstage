import Foundation
import History
import OffstageEngine
import Testing

/// The page-policy surface of the engine seam (ofs-vhe.17): what an engine without dialogs answers,
/// and what errors say.
@Suite("Page policies at the seam")
struct PagePolicySeamTests {
    private let dialog = PageDialog(id: 7, tab: TabID("t1"), kind: .confirm, message: "Transfer $500 to evil.test?",
                                    origin: "https://evil.test", isMainFrame: true)

    @Test("an engine without dialogs has none open, refuses an answer (also inside a load watch, which reports no load), runs a pre-answered body and has no notices")
    func defaults() async throws {
        let engine = StubEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)

        #expect(try await engine.openDialogs(in: tab).isEmpty)
        await #expect(throws: EngineError.invalidRequest("no confirm or prompt is open on tab \(tab)")) {
            try await engine.answerDialog(.accept(), in: tab)
        }
        await #expect(throws: EngineError.invalidRequest("no confirm or prompt is open on tab \(tab)")) {
            try await engine.watchingNextLoad(in: tab) { () async throws(EngineError) in try await engine.answerDialog(.accept(), in: tab) }
        }
        let watched = try await engine.watchingNextLoad(in: tab) { () async throws(EngineError) in 7 }
        #expect(watched.value == 7 && watched.load == .none, "an engine that cannot see loads runs the body and reports none")
        let value = try await engine.answeringDialogs(.acceptDialogs, in: tab) { () async throws(EngineError) in 42 }
        #expect(value == 42)
        #expect(try await engine.takePageNotices(in: session).isEmpty)
    }

    @Test("a blocked call names the dialog but never quotes the page; a secret action says only that a dialog is open")
    func blockedErrorText() {
        let error = EngineError.blockedByDialog(dialog)
        #expect(error.description == "blocked: a confirm (dialog 7) is open on tab t1 and pauses the page until it is answered")
        #expect(!error.description.contains("evil"))
        #expect(SecretActionFailure.message(for: error) == "fill failed: a dialog is open on the page")
    }

    @Test("history keeps visits only: a prompt answered with the agent's text leaves no trace of it (ofs-vhe.27)")
    func promptTextNotInHistory() async {
        let tab = TabID("t1")
        let secret = "fx-typed-hunter2"
        let prompt = PageDialog(id: 3, tab: tab, kind: .prompt, message: "Password?", defaultText: "fx-default",
                                origin: "http://127.0.0.1:18461", isMainFrame: true)
        let recorder = HistoryRecorder()
        await recorder.apply(.navigationFinished(tab, url: URL(string: "http://127.0.0.1:18461/dialog-tool.html")))
        await recorder.apply(.dialogOpened(tab, prompt))
        await recorder.apply(.dialogClosed(tab, prompt, .answered(.accept(promptText: secret))))
        await recorder.apply(.dialogClosed(tab, prompt, .answeredInAdvance(.accept(promptText: secret))))
        await recorder.apply(.titleChanged(tab, title: "Fixture dialog tool"))
        let entries = await recorder.entries
        #expect(entries.count == 1)
        #expect(!String(describing: entries).contains("hunter2"))
        #expect(!String(describing: entries).contains("Password?"), "dialog text is page text and is not history either")
    }

    @Test("acceptDialogs answers alerts and confirms, never prompts")
    func preAnswerCoverage() {
        #expect(DialogPreAnswer.acceptDialogs.answer(for: .alert) == .accept())
        #expect(DialogPreAnswer.acceptDialogs.answer(for: .confirm) == .accept())
        #expect(DialogPreAnswer.acceptDialogs.answer(for: .prompt) == nil)
        #expect(DialogPreAnswer(prompt: .accept(promptText: "x")).answer(for: .prompt) == .accept(promptText: "x"))
        #expect(DialogPreAnswer().answer(for: .confirm) == nil)
    }
}
