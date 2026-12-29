import Foundation
import OffstageEngine

// The settle measurement for the ofs-1t4.4 sitting (docs/m2-sitting.md, section I): the engine's settle wait
// (ofs-vhe.14) on demand or after an action, and a fixed sleep to compare it with. Everything goes to actions.jsonl:
// signals, timings and outcome, never page text or URLs (`SettleRecord` holds request kinds only).

extension Probe {
    /// `settle [--quiet-ms 500] [--cap-ms 10000] [--signals navigation,network,dom] [--long-request-ms N]
    /// [--keep-throttling] [--sleep-ms N]`: waits for the page to settle now; with `--sleep-ms` alone, sleeps that
    /// long and records the signals as they stand then (the fixed-sleep comparison); with both, records the signals at
    /// the sleep's end and goes on waiting.
    func settleCommand(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let options = try SettleOptions(arguments, isExplicit: true)!
        return ["settle": await options.run(on: session)]
    }

    /// What `--settle` or `--sleep-ms` asks for after an action (navigate, click, type, press), or nil.
    func settleAfterAction(_ arguments: ProbeArguments, on session: ProbeSession) async throws -> [String: Any]? {
        guard let options = try SettleOptions(arguments, isExplicit: false) else { return nil }
        return await options.run(on: session)
    }
}

/// The settle options of one probe command.
struct SettleOptions {
    var request: SettleRequest
    /// Run the settle wait.
    var waits: Bool
    /// Sleep this long and record the signals then.
    var sleep: Duration?

    /// Nil when an action asked for neither `--settle` nor `--sleep-ms`. `isExplicit` is the `settle` command,
    /// which waits unless `--sleep-ms` comes alone.
    init?(_ arguments: ProbeArguments, isExplicit: Bool) throws(ProbeError) {
        let sleepMilliseconds = try arguments.int("sleep-ms")
        let waits = arguments.flag("settle") || (isExplicit && sleepMilliseconds == nil)
        guard waits || sleepMilliseconds != nil else { return nil }
        if let sleepMilliseconds, !(0...120_000).contains(sleepMilliseconds) { throw .invalid("--sleep-ms must be between 0 and 120000") }
        let quiet = try arguments.int("quiet-ms") ?? 500
        let cap = try arguments.int("cap-ms") ?? 10_000
        guard (0...60_000).contains(quiet), (0...120_000).contains(cap) else { throw .invalid("--quiet-ms must be 0 to 60000 and --cap-ms 0 to 120000") }
        let longRequest = try arguments.int("long-request-ms")
        if let longRequest, longRequest <= 0 { throw .invalid("--long-request-ms must be positive") }
        // The polling memory (ofs-5uz.29) stays off: each measured wait is the full rule, whatever an earlier one found.
        request = SettleRequest(signals: try Self.signals(arguments.string("signals")), quietWindow: .milliseconds(quiet), cap: .milliseconds(cap),
                                longRequestLimit: longRequest.map { .milliseconds($0) }, unthrottlesTimers: !arguments.flag("keep-throttling"),
                                remembersPolling: false)
        self.waits = waits
        sleep = sleepMilliseconds.map { .milliseconds($0) }
    }

    static func signals(_ text: String?) throws(ProbeError) -> Set<SettleSignal> {
        guard let text, !text.isEmpty else { return Set(SettleSignal.allCases) }
        var signals: Set<SettleSignal> = []
        for name in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) {
            switch name {
            case "navigation", "nav", "load": signals.insert(.navigation)
            case "network", "net", "requests": signals.insert(.network)
            case "dom": signals.insert(.dom)
            default: throw .invalid("--signals takes navigation, network and dom, not \(name)")
            }
        }
        return signals
    }

    /// Runs the sleep, the wait or both, from now. The engine's own errors (an unknown tab) come back as `error`.
    @MainActor
    func run(on session: ProbeSession) async -> [String: Any] {
        var record: [String: Any] = [:]
        let engine = session.engine
        let tab = session.tabID
        let request = self.request
        let wait = waits ? Task { @MainActor in try await engine.waitForSettle(in: tab, request) } : nil
        if let sleep {
            try? await Task.sleep(for: sleep)
            let snapshot = SettleRequest.snapshot(signals: request.signals, quietWindow: request.quietWindow)
            do {
                record["sleep"] = SettleRecord.json(try await engine.waitForSettle(in: tab, snapshot), sleptMs: sleep.milliseconds)
            } catch {
                record["sleep"] = ["error": String(describing: error)]
            }
        }
        if let wait {
            do {
                record["settle"] = SettleRecord.json(try await wait.value)
            } catch {
                record["settle"] = ["error": String(describing: error)]
            }
        }
        return record
    }
}

/// A settle outcome as JSON for replies and actions.jsonl. Request kinds and counts only: no URL, no page text.
enum SettleRecord {
    static func json(_ outcome: SettleOutcome, sleptMs: Double? = nil) -> [String: Any] {
        let request = outcome.request
        var json: [String: Any] = [
            "settled": outcome.isSettled,
            "reason": reason(outcome.reason),
            "elapsedMs": outcome.elapsed.milliseconds,
            "startedAtEpochMs": (outcome.startedAt.timeIntervalSince1970 * 1000).rounded(),
            "request": [
                "signals": request.signals.sorted().map(\.rawValue), "quietMs": request.quietWindow.milliseconds,
                "capMs": request.cap.milliseconds, "longRequestMs": request.longRequestLimit.map(\.milliseconds) as Any,
                "unthrottlesTimers": request.unthrottlesTimers, "countsQuietBeforeStart": request.countsQuietBeforeStart,
                "remembersPolling": request.remembersPolling,
            ] as [String: Any],
            "met": outcome.met.sorted().map(\.rawValue),
            "unmet": outcome.unmet.sorted().map(\.rawValue),
            "skipped": Dictionary(uniqueKeysWithValues: outcome.skipped.map { ($0.key.rawValue, $0.value) }),
            "metAtMs": Dictionary(uniqueKeysWithValues: outcome.metAt.map { ($0.key.rawValue, $0.value.milliseconds) }),
            "isLoading": outcome.isLoading,
            "inFlight": outcome.inFlight as Any,
            "open": outcome.openRequests.map { open in
                ["kind": open.kind, "method": open.method, "ageMs": open.age.milliseconds,
                 "excluded": open.excludedAs?.rawValue as Any, "long": open.isLong, "keptAcrossCommit": open.keptAcrossCommit] as [String: Any]
            },
            "sinceMutationMs": outcome.sinceLastMutation.map(\.milliseconds) as Any,
            "frames": ["read": outcome.framesRead, "omitted": outcome.framesOmitted],
            "domReads": outcome.domReads,
            "domReadFailures": outcome.domReadFailures,
            "lastDOMReadFailure": outcome.lastDOMReadFailure?.rawValue as Any,
            "networkChanges": outcome.networkChanges.map { [$0.offset.milliseconds, Double($0.count)] },
            "droppedNetworkChanges": outcome.droppedNetworkChanges,
            "timersUnthrottled": outcome.timersUnthrottled,
            "polling": outcome.polling?.rawValue as Any,
            "requestChurn": outcome.requestChurn.map { ["finished": $0.finished, "longestMs": $0.longest.milliseconds] as [String: Any] } as Any,
        ]
        if let sleptMs { json["sleptMs"] = sleptMs }
        if case .heldDialog(let dialog) = outcome.reason { json["dialog"] = ["id": dialog.id, "kind": dialog.kind.rawValue] }
        return json
    }

    static func reason(_ reason: SettleOutcome.Reason?) -> String {
        switch reason {
        case nil: "settled"
        case .cap: "cap"
        case .heldDialog: "heldDialog"
        case .tabClosed: "tabClosed"
        case .noSignals: "noSignals"
        }
    }
}
