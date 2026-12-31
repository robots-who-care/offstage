import Foundation
@preconcurrency import XPC

/// One message between the relay helper and the app, as an XPC dictionary.
///
/// The wire format (spike 5b, productionized):
///
/// | Message | Dictionary | Direction |
/// |---|---|---|
/// | hello | `type: "hello"`, `json: <HelperHello>`; the reply carries `json: <HelloAcknowledgment>` | helper to app |
/// | data | `type: "data"`, `bytes: <one JSON-RPC message, no framing>` | both |
/// | command | `cmd: "ping"` or `"status"`; the reply carries `json` | helper (or the app's own check) to app |
/// | session event | `type: "session-event"`, `json: <SessionStartEvent>`; the reply carries `json: <SessionEventAcknowledgment>` | `offstage-mcp session-event` to app |
/// | goodbye | `type: "goodbye"`, no reply | app to helper, sent when the user quits the app from the menubar |
/// | hand-over | `type: "hand-over"`, `json: <HandOverRequest>`; the reply carries `json: <HandOverAcknowledgment>` | a copy of the app a person started to launchd's copy (ofs-y16); only the app's own signed identity may send it |
public enum WireMessage: Equatable, Sendable {
    case hello(HelperHello)
    case data(Data)
    case command(String)
    case sessionEvent(SessionStartEvent)
    /// The user quit the app. A helper that receives it stands down instead of relaunching the app.
    case goodbye
    /// A copy of the app that launchd did not start hands what it was launched for to launchd's copy, then exits.
    case handOver(HandOverRequest)

    /// Why a dictionary is not a wire message.
    public enum DecodingError: Error, Equatable, Sendable {
        case notADictionary
        case unknownKind
        case missingField(String)
        case undecodableHello(String)
        case undecodableEvent(String)
        case undecodableHandOver(String)
    }

    private enum Key {
        static let type = "type"
        static let json = "json"
        static let bytes = "bytes"
        static let command = "cmd"
    }

    /// Reads a message the peer sent.
    public init(xpc message: xpc_object_t) throws(DecodingError) {
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY else { throw .notADictionary }
        if let command = Self.string(Key.command, in: message) {
            self = .command(command)
            return
        }
        switch Self.string(Key.type, in: message) {
        case "hello":
            guard let json = Self.string(Key.json, in: message) else { throw .missingField(Key.json) }
            do {
                self = .hello(try JSONDecoder().decode(HelperHello.self, from: Data(json.utf8)))
            } catch {
                throw .undecodableHello("\(error)")
            }
        case "session-event":
            guard let json = Self.string(Key.json, in: message) else { throw .missingField(Key.json) }
            do {
                self = .sessionEvent(try JSONDecoder().decode(SessionStartEvent.self, from: Data(json.utf8)))
            } catch {
                throw .undecodableEvent("\(error)")
            }
        case "goodbye":
            self = .goodbye
        case "hand-over":
            guard let json = Self.string(Key.json, in: message) else { throw .missingField(Key.json) }
            do {
                self = .handOver(try JSONDecoder().decode(HandOverRequest.self, from: Data(json.utf8)))
            } catch {
                throw .undecodableHandOver("\(error)")
            }
        case "data":
            guard let data = Self.data(Key.bytes, in: message) else { throw .missingField(Key.bytes) }
            self = .data(data)
        default:
            throw .unknownKind
        }
    }

    /// The XPC dictionary to send.
    public func xpcMessage() -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        switch self {
        case .hello(let hello):
            xpc_dictionary_set_string(message, Key.type, "hello")
            xpc_dictionary_set_string(message, Key.json, Self.encode(hello))
        case .data(let data):
            xpc_dictionary_set_string(message, Key.type, "data")
            // Frames are never empty (the helper skips blank lines), so there is no empty-data case.
            data.withUnsafeBytes { buffer in
                if let base = buffer.baseAddress { xpc_dictionary_set_data(message, Key.bytes, base, buffer.count) }
            }
        case .command(let name):
            xpc_dictionary_set_string(message, Key.command, name)
        case .sessionEvent(let event):
            xpc_dictionary_set_string(message, Key.type, "session-event")
            xpc_dictionary_set_string(message, Key.json, Self.encode(event))
        case .goodbye:
            xpc_dictionary_set_string(message, Key.type, "goodbye")
        case .handOver(let request):
            xpc_dictionary_set_string(message, Key.type, "hand-over")
            xpc_dictionary_set_string(message, Key.json, Self.encode(request))
        }
        return message
    }

    /// A reply carrying a JSON document (`hello` and `status` answer this way).
    public static func jsonReply(to request: xpc_object_t, json: String) -> xpc_object_t? {
        guard let reply = xpc_dictionary_create_reply(request) else { return nil }
        xpc_dictionary_set_string(reply, Key.json, json)
        return reply
    }

    /// The JSON document in a reply, or nil when the reply is an error or has none.
    public static func json(inReply reply: xpc_object_t) -> String? {
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else { return nil }
        return string(Key.json, in: reply)
    }

    /// The description of an XPC error event, such as "Peer Forbidden" or "Connection invalid".
    public static func errorDescription(of event: xpc_object_t) -> String {
        xpc_dictionary_get_string(event, XPC_ERROR_KEY_DESCRIPTION).map { String(cString: $0) } ?? "unknown"
    }

    /// Encodes a hello or acknowledgment with stable key order, so logs and tests can compare text.
    public static func encode(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private static func string(_ key: String, in message: xpc_object_t) -> String? {
        xpc_dictionary_get_string(message, key).map { String(cString: $0) }
    }

    private static func data(_ key: String, in message: xpc_object_t) -> Data? {
        var length = 0
        guard let bytes = xpc_dictionary_get_data(message, key, &length) else { return nil }
        return Data(bytes: bytes, count: length)
    }
}
