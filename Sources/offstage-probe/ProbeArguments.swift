import Foundation

/// Why a probe command failed. The description goes back to the client as `error`.
enum ProbeError: Error, CustomStringConvertible {
    case usage(String)
    case missingArgument(String)
    case invalid(String)
    case notFound(String)
    /// The command would break a probe rule (a window on screen, a shared store, a picker).
    case refused(String)
    case timedOut(String)
    case system(String, Int32)

    var description: String {
        switch self {
        case .usage(let message): "usage: \(message)"
        case .missingArgument(let name): "missing --\(name)"
        case .invalid(let message): "invalid: \(message)"
        case .notFound(let message): "not found: \(message)"
        case .refused(let message): "refused: \(message)"
        case .timedOut(let operation): "\(operation) timed out"
        case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// One request's arguments: JSON values from the client, which sends command-line values as
/// strings, so every accessor accepts either.
struct ProbeArguments {
    let values: [String: Any]

    /// The probe session a command acts on: `--session`, or `main`.
    var sessionName: String { string("session") ?? "main" }

    func string(_ key: String) -> String? {
        switch values[key] {
        case let text as String: text
        case let number as NSNumber: number.stringValue
        default: nil
        }
    }

    func required(_ key: String) throws(ProbeError) -> String {
        guard let value = string(key), !value.isEmpty else { throw .missingArgument(key) }
        return value
    }

    func int(_ key: String) throws(ProbeError) -> Int? {
        guard let text = string(key) else { return nil }
        guard let value = Int(text) else { throw .invalid("--\(key) must be a whole number, not \(text)") }
        return value
    }

    func double(_ key: String) throws(ProbeError) -> Double? {
        guard let text = string(key) else { return nil }
        guard let value = Double(text), value.isFinite else { throw .invalid("--\(key) must be a number, not \(text)") }
        return value
    }

    /// `--key` alone, or `--key true|1|yes|on`.
    func flag(_ key: String) -> Bool {
        switch values[key] {
        case let bool as Bool: bool
        case let text as String: ["true", "1", "yes", "on"].contains(text.lowercased())
        default: false
        }
    }

    /// A duration given in seconds, with a default and a ceiling.
    func seconds(_ key: String, default fallback: Double, maximum: Double = 600) throws(ProbeError) -> Duration {
        let value = try double(key) ?? fallback
        guard value > 0, value <= maximum else { throw .invalid("--\(key) must be between 0 and \(maximum) seconds") }
        return .milliseconds(Int(value * 1000))
    }
}

extension Duration {
    /// The duration in milliseconds, for replies.
    var milliseconds: Double {
        let (seconds, attoseconds) = components
        return (Double(seconds) * 1000 + Double(attoseconds) / 1e15).rounded(toPlaces: 1)
    }
}

extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (self * scale).rounded() / scale
    }
}

/// Lets a value that is only ever touched on the main actor cross a Sendable boundary, such as
/// a WebKit completion handler's result passed through `awaitCallback`.
struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
