import AppKit
import Foundation
import Testing

@testable import HostShell

@MainActor
@Suite("Process footprint and window inventory")
struct ProcessFootprintTests {
    @Test("the test process has a footprint and a name")
    func ownFootprint() throws {
        let bytes = try #require(ProcessFootprint.bytes(ofProcess: getpid()))
        #expect(bytes > 1_000_000)
        #expect(ProcessFootprint.name(ofProcess: getpid()) != "?")
        #expect(ProcessFootprint.bytes(ofProcess: 999_999) == nil)
    }

    @Test("the total is the host plus its members")
    func totals() {
        let summary = FootprintSummary(hostBytes: 100, members: [.init(pid: 2, name: "a", footprintBytes: 20), .init(pid: 3, name: "b", footprintBytes: 5)])
        #expect(summary.totalBytes == 125)
    }

    @Test("the summary counts the host and never lists it as a member")
    func summaryExcludesHost() {
        let summary = ProcessFootprint.summary()
        #expect(summary.hostBytes > 0)
        #expect(!summary.members.contains { $0.pid == Int(getpid()) })
        #expect(summary.totalBytes >= summary.hostBytes)
    }

    @Test("windows are listed with their sharing type and collection behavior")
    func windows() {
        _ = NSApplication.shared
        let window = InventoryProbeWindow(contentRect: NSRect(x: 5, y: 6, width: 70, height: 80), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.collectionBehavior = [.transient, .ignoresCycle]
        // Never ordered in: the test must not put anything on a display.
        defer { window.close() }
        // By class, not number: every window never ordered in has number -1, and other tests in this process leave
        // such windows (the reopen and first-run windows, which are never shown).
        let listed = WindowInventory.windows().first { $0.windowClass == String(describing: InventoryProbeWindow.self) }
        #expect(listed?.number == window.windowNumber)
        #expect(listed?.sharingType == "none")
        #expect(listed?.collectionBehavior.contains("transient") == true && listed?.collectionBehavior.contains("ignoresCycle") == true)
        #expect(listed?.frame == [5, 6, 70, 80])
    }
}

/// A window class no other test makes, so the inventory test finds its own window.
private final class InventoryProbeWindow: NSWindow {}
