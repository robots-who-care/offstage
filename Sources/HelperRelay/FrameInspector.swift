import Foundation

/// A JSON-RPC request id. Only numbers and strings are legal, and the two are different ids.
enum RequestID: Hashable, Sendable {
    case number(Int)
    case string(String)

    /// The id as a JSON value, for building a response.
    var jsonValue: Any {
        switch self {
        case .number(let value): value
        case .string(let value): value
        }
    }
}

/// What the relay needs to know about one JSON-RPC message, read without changing it.
struct FrameInfo: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case request(method: String)
        case notification(method: String)
        case response
    }

    var kind: Kind
    var id: RequestID?
}

/// Reads the kind, method and id of a JSON-RPC frame.
///
/// The relay forwards frames untouched; this only looks. It is what lets the helper answer a
/// request itself while the app is away, and fail the requests that were waiting when it left.
enum FrameInspector {
    /// One entry per message in the frame: a single object, or each object of a batch. An
    /// unreadable frame yields none, and the relay forwards it as it is.
    static func inspect(_ frame: Data) -> [FrameInfo] {
        guard let parsed = try? JSONSerialization.jsonObject(with: frame) else { return [] }
        if let object = parsed as? [String: Any] { return info(of: object).map { [$0] } ?? [] }
        if let batch = parsed as? [[String: Any]] { return batch.compactMap(info(of:)) }
        return []
    }

    private static func info(of object: [String: Any]) -> FrameInfo? {
        let id = requestID(in: object)
        if let method = object["method"] as? String {
            return FrameInfo(kind: id == nil ? .notification(method: method) : .request(method: method), id: id)
        }
        guard id != nil, object["result"] != nil || object["error"] != nil else { return nil }
        return FrameInfo(kind: .response, id: id)
    }

    private static func requestID(in object: [String: Any]) -> RequestID? {
        switch object["id"] {
        case let text as String: return .string(text)
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID(): return .number(number.intValue)
        default: return nil
        }
    }
}
