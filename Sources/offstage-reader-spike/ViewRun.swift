import Foundation

/// The two hosting states of the bake-off. Both are the engine's default hidden tab (no window,
/// `.suspend`); they differ in whether WebKit has suspended the page's process when a read starts.
enum ViewState: String {
    /// Read right after the load and a short settle, while the process is still running.
    case hidden
    /// Read only after WebKit reports the process `suspended`; the read itself wakes it.
    case suspended
}

/// Times reader operations the way a view requires and keeps the records.
@MainActor
final class ViewRun {
    let view: ViewState
    let page: PageHost
    private(set) var records: [String: Any] = [:]

    init(view: ViewState, page: PageHost) {
        self.view = view
        self.page = page
    }

    /// Runs a repeatable read. Hidden: three back-to-back runs. Suspended: one run started from
    /// a suspended process, then one more right after, with the page awake. Returns the first
    /// and the last value.
    func repeated<T>(_ name: String, hiddenRuns: Int = 3, suspendedRuns: Int = 2,
                     _ operation: () async throws -> (T, Double)) async throws -> (first: T, last: T) {
        var record: [String: Any] = [:]
        var values: [T] = []
        var times: [Double] = []
        if view == .suspended {
            record["suspendWaitSeconds"] = await page.waitUntilSuspended() as Any
        }
        record["stateBefore"] = page.processState()
        let runs = view == .suspended ? suspendedRuns : hiddenRuns
        for _ in 0..<runs {
            let (value, ms) = try await operation()
            values.append(value)
            times.append(ms)
        }
        record["stateAfter"] = page.processState()
        record["wallMs"] = times
        if view == .suspended {
            record["fromSuspendedMs"] = times.first as Any
            if times.count > 1 { record["awakeMs"] = times.last as Any }
        } else {
            record["medianMs"] = Measure.median(times) as Any
        }
        records[name] = record
        guard let first = values.first, let last = values.last else { throw SpikeError.invalid("\(name): no runs") }
        return (first, last)
    }

    /// Runs a read once (suspended: from a suspended process). For steps that only work once
    /// per document, such as installing the bundle.
    func once<T>(_ name: String, _ operation: () async throws -> (T, Double)) async throws -> T {
        try await repeated(name, hiddenRuns: 1, suspendedRuns: 1) {
            try await operation()
        }.first
    }

    /// Records a value that is not a timing.
    func note(_ key: String, _ value: Any) {
        records[key] = value
    }
}
