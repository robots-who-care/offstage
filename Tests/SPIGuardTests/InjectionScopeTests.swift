import AppKit
import Foundation
import Testing

@testable import SPIGuard

private struct Thrown: Error {}

/// The injection scope, the one gate around NSEvent injection (ofs-5uz.1). No active-app override is installed in the
/// product or in this process (ofs-5uz.27), so these cases check the scope alone: its depth, counts, refusals and observer.
@MainActor
@Suite("Injection scope (ofs-5uz.1)", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct InjectionScopeTests {
    @Test("off by default: no span is open")
    func offByDefault() {
        #expect(!InjectionScope.isInjecting)
        #expect(InjectionScope.spanDepth == 0)
    }

    @Test("open only inside the span, with no override installed")
    func onOnlyInside() throws {
        #expect(!InjectionScope.isInjecting)
        let inside = try InjectionScope.injecting { (InjectionScope.isInjecting, InjectionScope.spanDepth) }
        #expect(inside.0 && inside.1 == 1)
        #expect(!InjectionScope.isInjecting)
        #expect(InjectionScope.spanDepth == 0)
    }

    @Test("spans nest: the scope stays open until the outermost span closes, and a nest counts as one span opened")
    func nested() throws {
        let countsBefore = InjectionScope.spanCounts
        try InjectionScope.injecting {
            try InjectionScope.injecting {
                #expect(InjectionScope.spanDepth == 2)
                #expect(InjectionScope.isInjecting)
            }
            #expect(InjectionScope.spanDepth == 1)
            #expect(InjectionScope.isInjecting)
        }
        #expect(InjectionScope.spanDepth == 0)
        #expect(!InjectionScope.isInjecting)
        #expect(InjectionScope.spanCounts.opened == countsBefore.opened + 1)
        #expect(InjectionScope.spanCounts.refused == countsBefore.refused)
    }

    @Test("a throw closes the span, nested or not, and is rethrown")
    func closedAfterThrow() {
        #expect(throws: Thrown.self) { try InjectionScope.injecting { throw Thrown() } }
        #expect(!InjectionScope.isInjecting)
        #expect(throws: Thrown.self) {
            try InjectionScope.injecting { try InjectionScope.injecting { throw Thrown() } }
        }
        #expect(InjectionScope.spanDepth == 0)
        #expect(!InjectionScope.isInjecting)
    }

    @Test("off the main thread the span refuses and runs nothing")
    func refusesOffMainThread() async {
        let ran = Flag(false)
        let refused = await Task.detached { () -> Bool in
            do {
                try InjectionScope.injecting { ran.set(true) }
            } catch InjectionScope.Refusal.offMainThread {
                return true
            } catch {}
            return false
        }.value
        #expect(refused)
        #expect(!ran.value)
    }

    @Test("while a session is revealed the span refuses and runs nothing; concealing it, or its owner going away, lifts that")
    func refusesWhileRevealed() throws {
        let owner = NSObject()
        InjectionScope.setRevealed(true, for: owner)
        InjectionScope.setRevealed(true, for: owner)
        #expect(InjectionScope.revealedCount == 1)
        var ran = false
        let countsBefore = InjectionScope.spanCounts
        #expect(throws: InjectionScope.Refusal.sessionRevealed(count: 1)) {
            try InjectionScope.injecting { ran = true }
        }
        #expect(!ran)
        #expect(InjectionScope.spanCounts.refused == countsBefore.refused + 1)
        #expect(InjectionScope.spanCounts.opened == countsBefore.opened)
        #expect(!InjectionScope.isInjecting)
        InjectionScope.setRevealed(false, for: owner)
        #expect(try InjectionScope.injecting { InjectionScope.isInjecting })

        autoreleasepool {
            let transient = NSObject()
            InjectionScope.setRevealed(true, for: transient)
            #expect(InjectionScope.revealedCount == 1)
        }
        #expect(InjectionScope.revealedCount == 0)
        #expect(try InjectionScope.injecting { true })
    }

    @Test("revealing a session from inside a span makes nested spans refuse; the open span closes normally")
    func revealDuringSpan() throws {
        let owner = NSObject()
        defer { InjectionScope.setRevealed(false, for: owner) }
        try InjectionScope.injecting {
            InjectionScope.setRevealed(true, for: owner)
            #expect(throws: InjectionScope.Refusal.sessionRevealed(count: 1)) { try InjectionScope.injecting {} }
            #expect(InjectionScope.spanDepth == 1)
        }
        #expect(InjectionScope.spanDepth == 0)
    }

    @Test("the span observer hears exactly the outermost span open and close, a throw included")
    func observerHearsOutermostSpan() throws {
        let observer = RecordingObserver()
        let previous = InjectionScope.spanObserver
        InjectionScope.spanObserver = observer
        defer { InjectionScope.spanObserver = previous }
        try InjectionScope.injecting {
            #expect(observer.events == ["open"])
            try InjectionScope.injecting { #expect(observer.events == ["open"]) }
        }
        #expect(observer.events == ["open", "close"])
        #expect(throws: Thrown.self) { try InjectionScope.injecting { throw Thrown() } }
        #expect(observer.events == ["open", "close", "open", "close"])
        let owner = NSObject()
        InjectionScope.setRevealed(true, for: owner)
        _ = try? InjectionScope.injecting {}
        InjectionScope.setRevealed(false, for: owner)
        #expect(observer.events.count == 4, "a refused span is not heard")
    }

    @Test("refusals name the reason in words a capability gap can carry")
    func refusalText() {
        #expect(InjectionScope.Refusal.sessionRevealed(count: 2).description.hasPrefix("2 session windows are revealed"))
        #expect(InjectionScope.Refusal.offMainThread.description.contains("main thread"))
    }
}

/// A flag set on one thread and read on another.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool

    init(_ value: Bool) { stored = value }

    func set(_ value: Bool) { lock.withLock { stored = value } }
    var value: Bool { lock.withLock { stored } }
}

@MainActor
private final class RecordingObserver: InjectionSpanObserver {
    var events: [String] = []
    func injectionSpanDidOpen() { events.append("open") }
    func injectionSpanDidClose() { events.append("close") }
}
