import Foundation
import OffstageEngine
import SPIGuard

// Conversions between WebKit's Foundation values and the engine's Sendable value types.

extension ScriptValue {
    /// Converts a JavaScript result as WebKit returns it (NSNumber, NSString, NSArray,
    /// NSDictionary, NSNull, or nil for undefined).
    init(javaScriptResult value: Any?) {
        switch value {
        case nil, is NSNull: self = .null
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): self = .bool(number.boolValue)
        case let number as NSNumber: self = .number(number.doubleValue)
        case let string as String: self = .string(string)
        case let array as [Any]: self = .array(array.map { ScriptValue(javaScriptResult: $0) })
        case let dictionary as [String: Any]: self = .object(dictionary.mapValues { ScriptValue(javaScriptResult: $0) })
        default: self = .string(String(describing: value!))
        }
    }

    /// The value as an argument for `callAsyncJavaScript`.
    var javaScriptArgument: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let values): values.map(\.javaScriptArgument)
        case .object(let fields): fields.mapValues(\.javaScriptArgument)
        }
    }
}

extension CookieRecord {
    init(_ cookie: HTTPCookie) {
        self.init(name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path,
                  expires: cookie.expiresDate, isSecure: cookie.isSecure, isHTTPOnly: cookie.isHTTPOnly,
                  sameSite: cookie.sameSitePolicy?.rawValue)
    }

    /// The cookie as Foundation needs it to set it, or nil when the fields do not form one.
    var httpCookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path,
        ]
        if let expires { properties[.expires] = expires }
        if isSecure { properties[.secure] = "TRUE" }
        if isHTTPOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { properties[.sameSitePolicy] = sameSite }
        return HTTPCookie(properties: properties)
    }
}

extension EngineError {
    /// Maps a guarded-SPI failure onto the engine's errors.
    init(_ error: SPIError) {
        switch error {
        case .unavailable: self = .capabilityUnavailable(error.description)
        case .timedOut(let operation, _): self = .timedOut(operation: operation)
        case .webKitFailure(let operation, let message): self = .actionFailed("\(operation): \(message)")
        }
    }
}

/// Where a tab reports its page events: its session, which fans them out to listeners.
typealias EventSink = @MainActor @Sendable (EngineEvent) -> Void
