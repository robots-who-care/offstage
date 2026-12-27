import Darwin
import Foundation
import OffstageEngine
import SPIGuard
import Testing

@testable import WebKitEngine

@Suite("Hosting stopwatch", .registryIsolated, .timeLimit(.hangBackstop))
struct HostingStopwatchTests {
    private let start = Date(timeIntervalSince1970: 1_000)

    @Test("time is charged to the state in force")
    func charges() {
        var stopwatch = HostingStopwatch(startedAt: start)
        stopwatch.enter(.hosted(.hidden), at: start.addingTimeInterval(2))
        stopwatch.enter(.hosted(.live), at: start.addingTimeInterval(7))
        stopwatch.enter(.hosted(.hidden), at: start.addingTimeInterval(10))
        stopwatch.enter(.unloaded, at: start.addingTimeInterval(14))
        let times = stopwatch.times(at: start.addingTimeInterval(20))
        #expect(times == HostingTimes(hidden: 9, live: 3, unloaded: 8))
    }

    @Test("reading does not close the open interval")
    func readingKeepsCounting() {
        var stopwatch = HostingStopwatch(startedAt: start)
        stopwatch.enter(.hosted(.hidden), at: start)
        #expect(stopwatch.times(at: start.addingTimeInterval(5)).hidden == 5)
        #expect(stopwatch.times(at: start.addingTimeInterval(8)).hidden == 8)
    }

    @Test("entering the state already in force changes nothing")
    func idempotent() {
        var stopwatch = HostingStopwatch(startedAt: start)
        stopwatch.enter(.hosted(.hidden), at: start)
        stopwatch.enter(.hosted(.hidden), at: start.addingTimeInterval(4))
        #expect(stopwatch.times(at: start.addingTimeInterval(6)).hidden == 6)
    }
}

@MainActor
@Suite("Session diagnostics", .registryIsolated, .timeLimit(.hangBackstop))
struct SessionDiagnosticsTests {
    @Test("a session with no tab is unloaded and has no processes")
    func emptySession() async throws {
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let diagnostics = try await engine.diagnostics(of: session)
        #expect(diagnostics.tabCount == 0 && diagnostics.processes.isEmpty)
        #expect(diagnostics.hosting == .hidden)
        #expect(diagnostics.silence?.isAudioMuted == true)
        #expect(diagnostics.times.hidden == 0 && diagnostics.times.live == 0)
    }

    @Test("a loaded tab shows its WebContent process, attributed to this process")
    func loadedTab() async throws {
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        _ = try await engine.navigate(tab, to: .url(URL(string: "data:text/html,<p>hello</p>")!), timeout: .seconds(20))
        let diagnostics = try await engine.diagnostics(of: session)
        #expect(diagnostics.tabCount == 1)
        let process = try #require(diagnostics.processes.first, "no WebContent process reported")
        #expect(process.role == .webContent && process.pid > 0 && process.footprintBytes > 1_000_000)
        // Run from a terminal or a test runner, the responsible process is its launcher; in the app it is the app.
        #expect(process.responsiblePID == (try? SPIProcesses.responsibleProcess(for: getpid())).map(Int.init))
        #expect(diagnostics.times.unloaded >= 0)
        try await engine.unload(session, depth: .releasePages)
    }

    /// footprint(1) hangs on this Mac (scripts/check-footprint.zsh records that), so the reported
    /// number is checked against the kernel's own per-process ledger, which footprint(1) reads too.
    @Test("a WebContent process's reported footprint is within 5% of the kernel's ledger")
    func footprintMatchesKernelLedger() async throws {
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        _ = try await engine.navigate(tab, to: .url(URL(string: "data:text/html,<p>hello</p>")!), timeout: .seconds(20))
        let process = try #require(try await engine.diagnostics(of: session).processes.first)
        let reported = Double(process.footprintBytes)
        // The ledger moves between reads, so the report must sit within 5% of the reading taken
        // just before or just after it.
        let before = try #require(Self.kernelFootprint(of: process.pid))
        let after = try #require(Self.kernelFootprint(of: process.pid))
        let low = Double(min(before, after)) * 0.95
        let high = Double(max(before, after)) * 1.05
        #expect(reported >= low && reported <= high, "reported \(reported), kernel \(before) to \(after)")
        try await engine.unload(session, depth: .releasePages)
    }

    private static func kernelFootprint(of pid: Int) -> UInt64? {
        var usage = rusage_info_current()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid_t(pid), RUSAGE_INFO_CURRENT, $0)
            }
        }
        return status == 0 ? usage.ri_phys_footprint : nil
    }
}
