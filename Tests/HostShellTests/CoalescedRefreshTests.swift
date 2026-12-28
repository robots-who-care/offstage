import Synchronization
import Testing

@testable import HostShell

/// Coalescing of the menubar's event-driven refresh (ofs-ml8.1).
@Suite("Coalesced refresh")
struct CoalescedRefreshTests {
    /// A stand-in for the main queue: holds blocks until `turn()` runs them.
    private final class Queue: Sendable {
        private let blocks = Mutex<[@Sendable () -> Void]>([])
        func enqueue(_ block: @escaping @Sendable () -> Void) { blocks.withLock { $0.append(block) } }
        var depth: Int { blocks.withLock { $0.count } }
        func turn() {
            let run = blocks.withLock { b -> [@Sendable () -> Void] in defer { b = [] }; return b }
            for block in run { block() }
        }
    }

    private final class Runs: Sendable {
        private let n = Mutex(0)
        func bump() { n.withLock { $0 += 1 } }
        var count: Int { n.withLock { $0 } }
    }

    @Test("a burst of requests makes one refresh in the next turn")
    func burst() {
        let queue = Queue(), runs = Runs()
        let refresh = CoalescedRefresh(schedule: { queue.enqueue($0) }, action: { runs.bump() })
        for _ in 0..<100 { refresh.request() }
        #expect(queue.depth == 1)
        #expect(runs.count == 0)
        queue.turn()
        #expect(runs.count == 1)
    }

    @Test("a request after the turn schedules the next refresh")
    func nextTurn() {
        let queue = Queue(), runs = Runs()
        let refresh = CoalescedRefresh(schedule: { queue.enqueue($0) }, action: { runs.bump() })
        refresh.request(); queue.turn()
        refresh.request(); refresh.request(); queue.turn()
        #expect(runs.count == 2)
        queue.turn()
        #expect(runs.count == 2)
    }

    @Test("a request made while the refresh runs is not lost")
    func duringRun() {
        let queue = Queue(), runs = Runs()
        let box = Mutex<CoalescedRefresh?>(nil)
        let refresh = CoalescedRefresh(schedule: { queue.enqueue($0) }, action: {
            runs.bump()
            if runs.count == 1 { box.withLock { $0 }?.request() }
        })
        box.withLock { $0 = refresh }
        refresh.request(); queue.turn()
        #expect(queue.depth == 1)
        queue.turn()
        #expect(runs.count == 2)
    }

    @Test("requests from many threads still make one refresh per turn")
    func threads() async {
        let queue = Queue(), runs = Runs()
        let refresh = CoalescedRefresh(schedule: { queue.enqueue($0) }, action: { runs.bump() })
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<50 { group.addTask { refresh.request() } }
        }
        #expect(queue.depth == 1)
        queue.turn()
        #expect(runs.count == 1)
    }
}
