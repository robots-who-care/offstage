import Foundation
import OffstageEngine

/// Turns the probe's replies into JSON that `JSONSerialization` always accepts.
enum JSONValues {
    /// One reply line. A value JSON cannot hold becomes a string, and NaN or infinity null.
    static func encode(_ object: [String: Any]) -> Data {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if let data = try? JSONSerialization.data(withJSONObject: sanitize(object), options: options) { return data }
        return Data(#"{"ok":false,"error":"the reply could not be encoded as JSON"}"#.utf8)
    }

    /// `value` with optionals unwrapped, dates and URLs as strings, and anything else that is
    /// not JSON described.
    static func sanitize(_ value: Any) -> Any {
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let wrapped = mirror.children.first else { return NSNull() }
            return sanitize(wrapped.value)
        }
        switch value {
        case is NSNull, is String: return value
        case let dictionary as [String: Any]: return dictionary.mapValues(sanitize)
        case let array as [Any]: return array.map(sanitize)
        case let date as Date: return ISO8601DateFormatter().string(from: date)
        case let url as URL: return url.absoluteString
        case let number as NSNumber: return jsonNumber(number)
        default: return String(describing: value)
        }
    }

    /// Integers and booleans as they are; a finite floating value as its shortest decimal form
    /// (so 2.1 prints as 2.1, not 2.1000000000000001); NaN and infinity as null.
    private static func jsonNumber(_ number: NSNumber) -> Any {
        guard CFNumberIsFloatType(number) else { return number }
        let value = number.doubleValue
        guard value.isFinite else { return NSNull() }
        return NSDecimalNumber(string: "\(value)", locale: Locale(identifier: "en_US_POSIX"))
    }

    /// A script result from the engine as plain JSON values.
    static func value(_ script: ScriptValue) -> Any {
        switch script {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value.isFinite ? value : NSNull()
        case .string(let value): value
        case .array(let values): values.map(value)
        case .object(let fields): fields.mapValues(value)
        }
    }

    /// A URL for a reply. Query, fragment and credentials are dropped unless `full`, because
    /// real sites put tokens and codes there; a dropped part shows as `?…`.
    static func describe(_ url: URL?, full: Bool) -> Any {
        guard let url else { return NSNull() }
        guard !full, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        let hadHiddenParts = components.query != nil || components.fragment != nil
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return (components.string ?? url.absoluteString) + (hadHiddenParts ? "?…" : "")
    }
}
