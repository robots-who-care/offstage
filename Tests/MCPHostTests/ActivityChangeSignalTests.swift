import Foundation
import Synchronization
import Testing
@testable import MCPHost

/// The activity-change signal behind the menubar's event-driven refresh (ofs-ml8.1).
@Suite("Activity change signal")
struct ActivityChangeSignalTests {
    private final class Count: Sendable {
        private let value = Mutex(0)
        func bump() { value.withLock { $0 += 1 } }
        var current: Int { value.withLock { $0 } }
    }

    private func counted(_ signal: ActivityChangeSignal) -> Count {
        let count = Count()
        signal.setHandler { count.bump() }
        return count
    }

    @Test("a call fires on start and on end")
    func startAndEnd() async {
        let activity = ToolCallActivity(begin: { _ in NSObject() }, end: { _ in })
        let count = counted(activity.changes)
        await activity.hold(for: "x", session: "s1") { _ in
            #expect(count.current == 1)
        }
        #expect(count.current == 2)
    }

    @Test("a phase change fires, in and out of the wait for the human")
    func phaseChange() async {
        let activity = ToolCallActivity(begin: { _ in NSObject() }, end: { _ in })
        let count = counted(activity.changes)
        await activity.hold(for: "x", session: "s1") { call in
            await call.waitingForHuman {
                #expect(count.current == 2)
            }
            #expect(count.current == 3)
        }
        #expect(count.current == 4)
    }

    @Test("the handler runs with the activity's lock free: it may read the calls")
    func handlerMayReadBack() async {
        let activity = ToolCallActivity(begin: { _ in NSObject() }, end: { _ in })
        let seen = Mutex<[Int]>([])
        activity.changes.setHandler { seen.withLock { $0.append(activity.callsInFlight) } }
        await activity.hold(for: "x", session: "s1") { _ in }
        #expect(seen.withLock { $0 } == [1, 0])
    }

    @Test("attach, detach and ending a session fire; no handler is fine")
    func ledger() {
        let ledger = AttachmentLedger()
        let attached = ledger.attach(.fake(session: "s1"))   // no handler yet
        let count = counted(ledger.changes)
        _ = ledger.attach(.fake(session: "s2"))
        #expect(count.current == 1)
        ledger.detach(connectionID: attached.connectionID)
        #expect(count.current == 2)
        _ = ledger.remove("s2")
        #expect(count.current == 3)
    }

    @Test("clearing the handler stops the calls")
    func cleared() {
        let signal = ActivityChangeSignal()
        let count = counted(signal)
        signal.fire()
        signal.setHandler(nil)
        signal.fire()
        #expect(count.current == 1)
    }
}
