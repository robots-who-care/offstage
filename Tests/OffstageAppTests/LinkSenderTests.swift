import Foundation
import Testing
@testable import Offstage

/// How a link's log line names the process that sent it (ofs-5gm).
@Suite("Link sender wording")
struct LinkSenderTests {
    @Test("a sender whose name was read is named with its pid")
    func named() {
        #expect(LinkSender.describe(pid: 812, name: "Shortcuts") == "Shortcuts (pid 812)")
    }

    @Test("a sender with no readable name, such as open after it exited, is said to have exited")
    func exited() {
        #expect(LinkSender.describe(pid: 4242, name: nil) == "a process that has exited (pid 4242)")
        #expect(LinkSender.describe(pid: 4242, name: "") == "a process that has exited (pid 4242)")
    }

    @Test("the pid is the sixth word of the audit token; other sizes and non-positive pids give none")
    func auditToken() {
        var words = [UInt32](repeating: 0, count: 8)
        words[5] = 777
        let data = words.withUnsafeBytes { Data($0) }
        #expect(LinkSender.pid(inAuditToken: data) == 777)
        #expect(LinkSender.pid(inAuditToken: Data(count: 12)) == nil)
        #expect(LinkSender.pid(inAuditToken: Data(count: 32)) == nil)
    }
}
