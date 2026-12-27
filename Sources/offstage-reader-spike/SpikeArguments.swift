import Foundation

/// `<mode> --key value ...` from the command line.
struct SpikeArguments {
    let mode: String
    private let values: [String: String]

    init(_ arguments: [String]) throws {
        guard let mode = arguments.first else { throw SpikeError.invalid(SpikeArguments.usage) }
        self.mode = mode
        var values: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            let key = arguments[index]
            guard key.hasPrefix("--"), index + 1 < arguments.count else {
                throw SpikeError.invalid("expected --key value at \(key)\n\(SpikeArguments.usage)")
            }
            values[String(key.dropFirst(2))] = arguments[index + 1]
            index += 2
        }
        self.values = values
    }

    func string(_ key: String) throws -> String {
        guard let value = values[key] else { throw SpikeError.invalid("missing --\(key)\n\(SpikeArguments.usage)") }
        return value
    }

    func url(_ key: String) throws -> URL {
        guard let url = URL(string: try string(key)) else { throw SpikeError.invalid("--\(key) is not a URL") }
        return url
    }

    func int(_ key: String, default fallback: Int) throws -> Int {
        guard let text = values[key] else { return fallback }
        guard let value = Int(text) else { throw SpikeError.invalid("--\(key) is not an integer") }
        return value
    }

    func optional(_ key: String) -> String? { values[key] }

    static let usage = """
        usage: offstage-reader-spike <mode> [--key value]...
          bakeoff  --page ID --url URL --bundle PATH --out FILE [--samples N] [--raw-dir DIR]
          lifetime --fixture-base URL --bundle PATH --out FILE
          stable   --fixture-base URL --bundle PATH --out FILE
          explore  --url URL --bundle PATH --raw-dir DIR
        """
}
