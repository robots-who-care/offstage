import MCP
import OffstageEngine

/// Typed reads of a call's JSON arguments. A wrong type is an `invalidRequest`, so the agent is
/// told which argument to fix instead of having it silently ignored.
struct ToolArguments {
    let values: [String: Value]

    init(_ values: [String: Value]) {
        self.values = values
    }

    func string(_ name: String) throws(EngineError) -> String? {
        guard let value = values[name], value != .null else { return nil }
        guard let text = value.stringValue else { throw .invalidRequest("\(name) must be a string") }
        return text
    }

    func bool(_ name: String) throws(EngineError) -> Bool? {
        guard let value = values[name], value != .null else { return nil }
        guard let flag = value.boolValue else { throw .invalidRequest("\(name) must be true or false") }
        return flag
    }

    func wholeNumber(_ name: String) throws(EngineError) -> Int? {
        guard let value = values[name], value != .null else { return nil }
        guard let count = value.intValue else { throw .invalidRequest("\(name) must be a whole number") }
        return count
    }

    func milliseconds(_ name: String) throws(EngineError) -> Int? {
        guard let value = values[name], value != .null else { return nil }
        guard let count = value.intValue, count >= 0 else { throw .invalidRequest("\(name) must be a whole number of milliseconds") }
        return count
    }
}
