import AppKit
import Foundation
import HostShell
import RelayWire
import SPIGuard
import WebKitEngine

/// Gathers the app's own facts for `offstage-mcp status`: the icon state, the invisibility and
/// suppression counters, the memory the app answers for, and its windows.
///
/// Everything here reads main-actor state, so callers on other queues go through
/// `AppHostCommands`, which hops to the main thread.
@MainActor
struct AppStatusBuilder {
    let shell: HostShell
    let version: String
    /// The credential provider's state, read by the caller off the main thread (ofs-57v.2).
    var credentials: CredentialStatus? = nil
    /// The pause of every session and its refusal counts (ofs-ml8.13), read by the caller.
    var pause: PauseStatus? = nil
    /// The person's reveals: sessions shown, calls refused, pastes lent (ofs-925), read by the caller.
    var reveal: RevealStatus? = nil
    /// The agent's stored passkeys per site (ofs-0y0.19), read by the caller off the main thread.
    var passkeys: PasskeyStatus? = nil

    func build(includeWindows: Bool) -> AppStatus {
        let assessment = shell.iconAssessment()
        let counters = shell.counters.snapshot()
        return AppStatus(
            pid: Int(getpid()), version: version, iconState: assessment.state.rawValue, iconReasons: assessment.reasons,
            counters: Self.dictionary(of: counters), suppression: Self.suppression(counters: counters),
            footprint: Self.footprint(), sharedProcesses: Self.sharedProcesses(),
            windows: includeWindows ? WindowInventory.windows().map(Self.windowStatus(from:)) : nil,
            launchMs: LaunchClock.launchMilliseconds,
            menuSessions: shell.shownSessionRows()?.map(Self.menuSessionStatus(from:)),
            credentials: credentials, iconDescription: shell.iconDescription(),
            iconDescriptions: Dictionary(uniqueKeysWithValues: StatusIconState.allCases.map { ($0.rawValue, $0.accessibilityDescription) }),
            pause: pause, reveal: reveal, statusItem: Self.statusItemStatus(of: shell), passkeys: passkeys,
            notifications: NotificationWiring.status(of: shell.notifications.snapshot()),
            isActive: NSApp?.isActive)
    }

    /// The icon's presence and the dev switch (ofs-wfs), as `status` and `--dev-status-item` report them. Without a status
    /// item both readings say hidden, as a reopen does.
    static func statusItemStatus(of shell: HostShell, changed: Bool? = nil) -> StatusItemStatus {
        let presences = shell.statusItemPresences()
        let icon = shell.statusIconShown()
        let flow = shell.statusMenuFlow()
        return StatusItemStatus(
            mode: shell.statusItemDevSwitchMode.rawValue, shown: presences.effective?.isShown ?? false,
            realShown: presences.real?.isShown ?? false, realReasons: presences.real?.reasons ?? ["there is no status item"],
            changed: changed, iconShown: icon?.state?.rawValue, beam: icon?.beam.rawValue,
            menuDrawing: shell.statusMenuDrawing()?.rawValue, waitingSessions: flow?.waitingSessions,
            lastSwap: flow?.lastSwap.map(Self.swapStatus))
    }

    // MARK: Pieces

    /// The person's last answer in the status menu as `status` reports it (ofs-ly1).
    static func swapStatus(_ swap: StatusMenuSwap) -> MenuSwapStatus {
        MenuSwapStatus(route: swap.route.rawValue, from: swap.origin.rawValue, next: swap.next.rawValue, motion: swap.motion.rawValue,
                       waitingSessions: swap.waitingSessions)
    }

    private static func menuSessionStatus(from row: SessionMenuRow) -> MenuSessionStatus {
        MenuSessionStatus(title: row.title, subtitle: row.subtitle, badge: row.badge.rawValue, toolTip: row.toolTip,
                          shown: row.isRevealed ? true : nil, approvals: ApprovalWiring.status(of: row.approvals),
                          claudeSessionID: row.claudeSessionID,
                          menuSubtitle: row.menuSubtitle)
    }

    /// The counters by their snake_case keys, so the report and `--counters` agree.
    private static func dictionary(of counters: CounterSnapshot) -> [String: Int] {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(counters),
              let values = try? JSONDecoder().decode([String: Int].self, from: data) else { return [:] }
        return values
    }

    /// The popup counts of `NativePopupSuppression`, the DOM paste gate's refused context menus (ofs-vhe.34), the print
    /// backstop's refused operations and panels (ofs-5uz.15, 0 in a correct run) and the beeps the counters already hold.
    private static func suppression(counters: CounterSnapshot) -> [String: Int] {
        [
            "menus": NativePopupSuppression.suppressedMenuCount,
            "popovers": NativePopupSuppression.suppressedPopoverCount,
            "refused_child_windows": NativePopupSuppression.refusedChildWindows,
            "dom_paste_menus": DOMPasteGate.refusedMenuCount,
            "print_operations": PrintGate.refusedCount,
            "alert_beeps": counters.alertBeepsSuppressed,
        ]
    }

    private static func footprint() -> FootprintStatus {
        let summary = ProcessFootprint.summary()
        let megabytes = { (bytes: UInt64) in Double(bytes) / FootprintStatus.bytesPerMegabyte }
        return FootprintStatus(
            hostMb: megabytes(summary.hostBytes), totalFootprintMb: megabytes(summary.totalBytes),
            responsibleProcesses: summary.members.map {
                ResponsibleProcess(pid: $0.pid, name: $0.name, footprintMb: megabytes($0.footprintBytes))
            })
    }

    /// WebKit's networking and GPU processes: they serve every session and belong to none.
    private static func sharedProcesses() -> [ProcessStatus] {
        var processes: [ProcessStatus] = []
        if let networking = try? SPIProcesses.networkingProcesses() {
            processes += networking.map { processStatus(from: $0, role: "networking") }
        }
        if let gpu = try? SPIProcesses.gpuProcess() {
            processes.append(processStatus(from: gpu, role: "gpu"))
        }
        return processes
    }

    private static func processStatus(from snapshot: WebKitProcessSnapshot, role: String) -> ProcessStatus {
        ProcessStatus(
            pid: Int(snapshot.pid), role: role, state: stateName(of: snapshot.state),
            cpuSeconds: snapshot.userCPUSeconds + snapshot.systemCPUSeconds,
            footprintMb: Double(snapshot.physicalFootprintBytes) / FootprintStatus.bytesPerMegabyte,
            responsiblePid: (try? SPIProcesses.responsibleProcess(for: snapshot.pid)).map(Int.init))
    }

    private static func stateName(of state: WebKitProcessSnapshot.State) -> String {
        switch state {
        case .foreground: "foreground"
        case .background: "background"
        case .suspended: "suspended"
        case .unknown: "unknown"
        }
    }

    private static func windowStatus(from window: OwnedWindow) -> WindowStatus {
        WindowStatus(
            number: window.number, windowClass: window.windowClass, isVisible: window.isVisible,
            sharingType: window.sharingType, collectionBehaviorRaw: window.collectionBehaviorRaw,
            collectionBehavior: window.collectionBehavior, level: window.level, frame: window.frame, webViews: window.webViews)
    }
}
