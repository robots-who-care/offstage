import Darwin
import Foundation

/// Wall-clock timing, sizes and machine load for the results files.
enum Measure {
    /// Runs `operation` and returns its value with the elapsed milliseconds.
    @MainActor
    static func timed<T>(_ operation: () async throws -> T) async rethrows -> (value: T, ms: Double) {
        let started = ContinuousClock.now
        let value = try await operation()
        return (value, started.duration(to: .now).milliseconds)
    }

    /// Characters (Unicode scalars, as the response contract counts them), UTF-8 bytes and lines.
    static func size(of text: String) -> [String: Int] {
        ["scalars": text.unicodeScalars.count, "bytes": text.utf8.count, "lines": text.split(separator: "\n").count]
    }

    /// The 1, 5 and 15 minute load averages. Other agents build on this Mac, so every timing
    /// figure is reported next to these.
    static func loadAverage() -> [Double] {
        var samples = [Double](repeating: 0, count: 3)
        let count = getloadavg(&samples, 3)
        return count == 3 ? samples.map { $0.rounded(toPlaces: 2) } : []
    }

    /// The median of `values`, or nil for none.
    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    /// An ISO 8601 timestamp for the results file.
    static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }
}

extension Duration {
    /// The duration in milliseconds, to 0.1 ms.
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
