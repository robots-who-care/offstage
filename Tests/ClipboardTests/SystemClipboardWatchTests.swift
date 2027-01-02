import AppKit
import Foundation
import Synchronization
import Testing

/// The system clipboard check tells a test's write from the person's own copying by this process's write count, from
/// metadata only (ofs-kww). These tests watch private pasteboards with unique names and stand in for the count: nothing
/// here reads a system pasteboard's contents or writes one. A write to the private board stands in for another process's.
@Suite("System clipboard watch", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct SystemClipboardWatchTests {
    /// This process's write count and whether it covers every write, as a test sets them.
    final class Count: Sendable {
        private let state = Mutex((writes: 0, counting: true))
        func write() { state.withLock { $0.writes += 1 } }
        func setCounting(_ counting: Bool) { state.withLock { $0.counting = counting } }
        var attribution: SystemClipboardWatch.Attribution {
            SystemClipboardWatch.Attribution(writeCount: { self.state.withLock { $0.writes } },
                                             isCounting: { self.state.withLock { $0.counting } }, recent: { ["setString:forType: on a system board"] })
        }
    }

    private func withBoard(counting: Bool = true, _ body: (NSPasteboard, SystemClipboardWatch, Count) -> Void) {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let count = Count()
        count.setCounting(counting)
        body(board, SystemClipboardWatch(names: [board.name.rawValue], attribution: count.attribution), count)
    }

    private func put(_ text: String, on board: NSPasteboard) {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    @Test("an untouched board passes with nothing to note")
    func untouched() {
        withBoard { _, watch, _ in #expect(watch.verdict() == SystemClipboardWatch.Verdict()) }
    }

    @Test("a change with no write from this process is another process's, such as the person's copy: noted, not failed")
    func otherProcessChange() {
        withBoard { board, watch, _ in
            put("a sentence the person copied", on: board)
            let verdict = watch.verdict()
            #expect(verdict.problem == nil)
            #expect(verdict.note?.hasPrefix("\(board.name.rawValue) changed with no write from this process") == true, "\(verdict)")
            #expect(watch.verdict() == SystemClipboardWatch.Verdict(), "the flag clears when read")
        }
    }

    @Test("a write from this process fails, whether or not the board changed, and only the check that follows it")
    func ownWriteFails() {
        withBoard { board, watch, count in
            count.write()
            #expect(watch.verdict().problem == "1 write from this process reached a system pasteboard: [\"setString:forType: on a system board\"]")
            #expect(watch.verdict() == SystemClipboardWatch.Verdict(), "each check starts the next")
            count.write()
            count.write()
            put("any text", on: board)
            #expect(watch.verdict().problem?.hasPrefix("2 writes from this process") == true)
        }
    }

    @Test("a change while this process's writes are not counted fails, at the watch's start or at the check")
    func uncountedChangeFails() {
        withBoard(counting: false) { board, watch, count in
            count.setCounting(true)
            put("any text", on: board)
            #expect(watch.verdict().problem?.contains("changed while this process's writes were not counted") == true)
            put("more text", on: board)
            #expect(watch.verdict().problem == nil, "counted from the last check on")
            count.setCounting(false)
            put("other text", on: board)
            #expect(watch.verdict().problem != nil)
            #expect(watch.verdict() == SystemClipboardWatch.Verdict(), "no change, nothing to attribute")
        }
    }

    @Test("a watch of no pasteboard fails rather than passing unwatched")
    func nothingWatched() {
        let watch = SystemClipboardWatch(names: [], attribution: Count().attribution)
        #expect(watch.verdict().problem == "no system pasteboard could be watched")
    }

    @Test("the default watch reaches the system general and Find pasteboards, by their server names (metadata only)")
    func defaultBoards() {
        // Not a capture board, which has a unique name, and not a board under the HIServices name as a private name.
        #expect(SystemClipboardWatch().boardNames == [NSPasteboard.Name.general.rawValue, NSPasteboard.Name.find.rawValue])
    }
}
