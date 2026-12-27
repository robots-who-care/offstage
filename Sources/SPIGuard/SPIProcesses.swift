import Darwin
import OffstageSPI
import WebKit

/// One WebKit helper process, as `_WKProcessInfo` reports it.
public struct WebKitProcessSnapshot: Sendable, Equatable {
    public enum State: Sendable, Equatable { case foreground, background, suspended, unknown(Int) }

    public let pid: pid_t
    public let state: State
    public let userCPUSeconds: Double
    public let systemCPUSeconds: Double
    public let physicalFootprintBytes: UInt64
    /// For WebContent processes only: how long the process has spent suspended.
    public let suspendedSeconds: Double?
}

/// Guarded process attribution: WebKit's process lists and the responsibility call.
@MainActor
public enum SPIProcesses {
    /// Every WebContent process WebKit runs for this app.
    public static func webContentProcesses() throws(SPIError) -> [WebKitProcessSnapshot] {
        try SPIRegistry.require(.processInfo)
        return WKProcessPool._webContentProcessInfo().map(snapshot)
    }

    /// The web views WebKit lists for each WebContent process of this app, by pid: the pages each
    /// process serves. A prewarmed or cached process lists none.
    public static func webViewsByWebContentProcess() throws(SPIError) -> [pid_t: [WKWebView]] {
        try SPIRegistry.require(.processInfo)
        var views: [pid_t: [WKWebView]] = [:]
        for case let info as _WKWebContentProcessInfo in WKProcessPool._webContentProcessInfo() {
            views[info.pid, default: []] += info.webViews
        }
        return views
    }

    /// The networking processes.
    public static func networkingProcesses() throws(SPIError) -> [WebKitProcessSnapshot] {
        try SPIRegistry.require(.processInfo)
        return WKProcessPool._networkingProcessInfo().map(snapshot)
    }

    /// The GPU process, when one is running.
    public static func gpuProcess() throws(SPIError) -> WebKitProcessSnapshot? {
        try SPIRegistry.require(.processInfo)
        return WKProcessPool._gpuProcessInfo().map(snapshot)
    }

    /// The process macOS holds responsible for `pid`: privacy prompts and energy are charged to
    /// it. Offstage expects to be its own responsible process (spike 5a).
    public static func responsibleProcess(for pid: pid_t) throws(SPIError) -> pid_t {
        try SPIRegistry.require(.responsibility)
        guard let symbol = SPIRuntimeCheck.address(ofSymbol: "responsibility_get_pid_responsible_for_pid") else {
            throw .unavailable(.responsibility, reasons: ["dlsym found no responsibility_get_pid_responsible_for_pid"])
        }
        let function = unsafeBitCast(symbol, to: responsibility_get_pid_responsible_for_pid_function.self)
        return function(pid)
    }

    private static func snapshot(_ info: _WKProcessInfo) -> WebKitProcessSnapshot {
        let webContent = info as? _WKWebContentProcessInfo
        return WebKitProcessSnapshot(
            pid: info.pid,
            state: State(rawValue: info.state),
            userCPUSeconds: info.totalUserCPUTime,
            systemCPUSeconds: info.totalSystemCPUTime,
            physicalFootprintBytes: UInt64(info.physicalFootprint),
            suspendedSeconds: webContent?.totalSuspendedTime
        )
    }

    private typealias State = WebKitProcessSnapshot.State
}

private extension WebKitProcessSnapshot.State {
    /// `_WKProcessState`: 0 foreground, 1 background, 2 suspended.
    init(rawValue: Int) {
        switch rawValue {
        case 0: self = .foreground
        case 1: self = .background
        case 2: self = .suspended
        default: self = .unknown(rawValue)
        }
    }
}
