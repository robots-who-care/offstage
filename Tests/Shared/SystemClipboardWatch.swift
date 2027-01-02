import AppKit
import ApplicationServices
import Foundation
import SPIGuard
import Testing

/// Whether a test wrote the system clipboard, told apart from the person's own copying (ofs-kww), from metadata only.
///
/// A pasteboard's modified flag rises for any writer, the person included, so the flag alone fails every test that runs
/// while the person copies. Nothing in a pasteboard's metadata says who wrote it, and its contents are never read here: a
/// read would bring the person's own copied text (perhaps a password) into the test process, and a program's read of the
/// general pasteboard can make the system ask the person to allow the paste. So a change is attributed by this process's
/// own count of writes that reached a system pasteboard (`Attribution`; by default the clipboard gate's backstop, which
/// drops and counts every write through a public `NSPasteboard` write method on a system pasteboard instance):
///
/// - A write this process made on a system pasteboard fails the check, whether or not the pasteboard changed (the backstop
///   drops it, so the pasteboard usually stays as it was).
/// - A change with no such write is another process's, such as the person's copy. It does not fail; `check` prints it.
/// - While the count does not cover this process's writes (no gate protecting when the watch began or at the check), any
///   change fails, as a change of the flag always did before: the safe side.
///
/// What it cannot see: a write by a path below the public write methods changes the pasteboard without the count, and looks
/// like the person's copy. WebKit's writes go through those methods (`PlatformPasteboard`), and the gate replaces them all.
final class SystemClipboardWatch {
    /// This process's count of writes that reached a system pasteboard, and whether it covers every such write now.
    struct Attribution {
        var writeCount: () -> Int
        var isCounting: () -> Bool
        /// The last writes counted, for the failure message.
        var recent: () -> [String]

        /// The clipboard gate's backstop, once the gate protects.
        static var gateBackstop: Attribution {
            Attribution(writeCount: { PasteboardGate.blockedWriteCount }, isCounting: { PasteboardGate.status.isProtecting },
                        recent: { PasteboardGate.recentBlockedWrites })
        }
    }

    /// What a check found: a `problem` fails the test; a `note` is a change the count attributes to another process.
    struct Verdict: Equatable {
        var problem: String?
        var note: String?
    }

    private let boards: [(name: String, board: Pasteboard)]
    private let attribution: Attribution
    private var writesBefore: Int
    private var wasCounting: Bool

    /// Watches the named pasteboards (HIServices names: the system clipboard, that is the general pasteboard, and Find by
    /// default) from now on.
    init(names: [String] = [kPasteboardClipboard, kPasteboardFind], attribution: Attribution = .gateBackstop) {
        var boards: [(name: String, board: Pasteboard)] = []
        for name in names {
            var board: Pasteboard?
            guard PasteboardCreate(name as CFString, &board) == noErr, let board else { continue }
            _ = PasteboardSynchronize(board)
            boards.append((name, board))
        }
        self.boards = boards
        self.attribution = attribution
        writesBefore = attribution.writeCount()
        wasCounting = attribution.isCounting()
    }

    /// The pasteboards the watch reaches, as the pasteboard server names them (metadata: `PasteboardCopyName`).
    var boardNames: [String] {
        boards.map { entry in
            var name: CFString?
            _ = PasteboardCopyName(entry.board, &name)
            return name as String? ?? ""
        }
    }

    /// What happened since the watch began or the last check. Each check starts the next: the modified flag clears when
    /// read, and the write count's baseline moves to now.
    func verdict() -> Verdict {
        // kPasteboardModified is 1 << 0 (HIServices/Pasteboard.h).
        let changed = boards.filter { PasteboardSynchronize($0.board).rawValue & 1 != 0 }.map(\.name)
        let count = attribution.writeCount()
        let writes = count - writesBefore
        let counting = attribution.isCounting()
        let covered = wasCounting && counting
        writesBefore = count
        wasCounting = counting
        if boards.isEmpty { return Verdict(problem: "no system pasteboard could be watched") }
        if writes > 0 {
            return Verdict(problem: "\(writes) write\(writes == 1 ? "" : "s") from this process reached a system pasteboard: \(attribution.recent())")
        }
        guard !changed.isEmpty else { return Verdict() }
        let names = changed.joined(separator: " and ")
        guard covered else {
            return Verdict(problem: "\(names) changed while this process's writes were not counted (no clipboard gate protecting)")
        }
        return Verdict(note: "\(names) changed with no write from this process: another process's write, such as the person's copy")
    }

    /// Records an issue for a problem, and prints a change attributed to another process. `context` starts each message.
    func check(_ context: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        let verdict = verdict()
        if let note = verdict.note { print("CLIPBOARD-RECORD \(context)\(note)") }
        #expect(verdict.problem == nil, "\(context)the system clipboard: \(verdict.problem ?? "")", sourceLocation: sourceLocation)
    }
}
