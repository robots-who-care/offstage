import Foundation
import Testing
@testable import HelperRelay

@Suite("Line framing and frame inspection")
struct FramingTests {
    @Test("a chunk split anywhere yields the same frames, byte for byte")
    func splitAnywhere() {
        let text = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"# + "\n"
            + #"{"a":"é é ✓","path":"\/tmp\/x"}"# + "\n"
        let bytes = Data(text.utf8)
        for cut in 0...bytes.count {
            var framer = LineFramer()
            let frames = framer.push(bytes[0..<cut]) + framer.push(bytes[cut...])
            #expect(frames == [Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8),
                               Data(#"{"a":"é é ✓","path":"\/tmp\/x"}"#.utf8)])
            #expect(framer.finish() == nil)
        }
    }

    @Test("blank lines make no frame, and an unterminated last line is still a frame")
    func blankAndUnterminated() {
        var framer = LineFramer()
        #expect(framer.push(Data("\n\n{\"a\":1}\n\n{\"b\":".utf8)) == [Data("{\"a\":1}".utf8)])
        #expect(framer.finish() == Data("{\"b\":".utf8))
    }

    @Test("requests, notifications and responses are told apart, with number and string ids kept apart")
    func inspection() {
        let request = FrameInspector.inspect(Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/call"}"#.utf8))
        #expect(request == [FrameInfo(kind: .request(method: "tools/call"), id: .number(7))])
        let stringID = FrameInspector.inspect(Data(#"{"jsonrpc":"2.0","id":"7","method":"x"}"#.utf8))
        #expect(stringID.first?.id == .string("7"))
        let notification = FrameInspector.inspect(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled"}"#.utf8))
        #expect(notification == [FrameInfo(kind: .notification(method: "notifications/cancelled"), id: nil)])
        let response = FrameInspector.inspect(Data(#"{"jsonrpc":"2.0","id":7,"result":{}}"#.utf8))
        #expect(response == [FrameInfo(kind: .response, id: .number(7))])
        let batch = FrameInspector.inspect(Data(#"[{"id":1,"method":"a"},{"id":2,"result":{}}]"#.utf8))
        #expect(batch.count == 2)
        #expect(FrameInspector.inspect(Data("not json".utf8)).isEmpty)
    }

    @Test("the retryable error answers the right id and says to retry")
    func retryableError() throws {
        let data = RelayError.appUnavailable(for: .string("abc"), retryAfterSeconds: 10, isStarting: false)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["id"] as? String == "abc")
        let error = try #require(object["error"] as? [String: Any])
        #expect(error["code"] as? Int == RelayError.appUnavailableCode)
        #expect((error["data"] as? [String: Any])?["retryable"] as? Bool == true)
        #expect((error["message"] as? String)?.contains("restarting") == true)
    }
}
