import Foundation
import OffstageEngine
import SPIGuard

extension WebKitEngine: SessionDiagnosing {
    public func diagnostics(of session: SessionID) async throws(EngineError) -> EngineSessionDiagnostics {
        let target = try self.session(session)
        return EngineSessionDiagnostics(
            hosting: target.hostingMode, tabCount: target.tabs.count, times: target.hostingTimes,
            processes: webContentProcesses(serving: target), silence: target.silenceDiagnostics,
            automaticSwitches: target.automaticSwitches.isEmpty ? nil : target.automaticSwitches)
    }

    /// The WebContent processes behind the session's tabs, one entry per pid. Empty when the
    /// process-info SPI is unavailable, or before any tab has loaded (WebKit starts the process
    /// with the first load).
    private func webContentProcesses(serving session: WebKitSession) -> [EngineProcess] {
        guard let snapshots = try? SPIProcesses.webContentProcesses() else { return [] }
        let pids = session.tabs.compactMap { try? SPIWebView($0.webView).webContentProcessIdentifier() }.filter { $0 > 0 }
        return Set(pids).sorted().compactMap { pid in
            snapshots.first { $0.pid == pid }.map { Self.process(from: $0, role: .webContent) }
        }
    }

    /// An engine process from WebKit's snapshot, joined with the responsibility check.
    static func process(from snapshot: WebKitProcessSnapshot, role: EngineProcess.Role) -> EngineProcess {
        EngineProcess(
            pid: Int(snapshot.pid), role: role, state: EngineProcess.State(snapshot.state),
            cpuSeconds: snapshot.userCPUSeconds + snapshot.systemCPUSeconds,
            footprintBytes: snapshot.physicalFootprintBytes, suspendedSeconds: snapshot.suspendedSeconds,
            responsiblePID: (try? SPIProcesses.responsibleProcess(for: snapshot.pid)).map(Int.init))
    }
}

extension EngineProcess.State {
    init(_ state: WebKitProcessSnapshot.State) {
        switch state {
        case .foreground: self = .foreground
        case .background: self = .background
        case .suspended: self = .suspended
        case .unknown: self = .unknown
        }
    }
}
