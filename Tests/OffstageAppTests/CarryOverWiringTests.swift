import Foundation
import HostShell
import MCPHost
import RelayWire
import Testing

@testable import Offstage

/// The app's side of the offers to carry a moved folder's saved logins over (ofs-bkw, ofs-507): the rows the offer's
/// notification and Settings show (one per candidate, whatever sessions are attached), the notification's status with no
/// path, and the dev hook that answers as Settings does.
@MainActor
@Suite("Carry-over wiring: the offers' rows, their notifications and the dev hook (ofs-bkw, ofs-507)")
struct CarryOverWiringTests {
    nonisolated private static let newKey = "folder:/private/tmp/offstage-fixture/new/site"
    private static let first = SavedLoginsOffer.Candidate(
        storeKey: "folder:/private/tmp/offstage-fixture/a/site", profile: "site~aaaaaaaaaaaa", folderName: "site",
        location: "/private/tmp/offstage-fixture/a/site", store: UUID())
    private static let second = SavedLoginsOffer.Candidate(
        storeKey: "folder:/private/tmp/offstage-fixture/b/site", profile: "site~bbbbbbbbbbbb", folderName: "site",
        location: "/private/tmp/offstage-fixture/b/site", store: UUID())
    private static let offer = SavedLoginsOffer(storeKey: newKey, profile: "site~0a1b2c3d4e5f", candidates: [first, second],
                                                location: "/private/tmp/offstage-fixture/new/site")

    @Test("every offer's candidates are rows, the offers in the order of their new folders, whatever sessions are attached")
    func rows() {
        let other = SavedLoginsOffer(storeKey: "folder:/private/tmp/offstage-fixture/another/app", profile: "app~0a0a0a0a0a0a",
                                     candidates: [Self.first], location: nil)
        let rows = CarryOverWiring.rows(of: [Self.offer, other])
        #expect(rows.map(\.candidateProfile) == ["site~aaaaaaaaaaaa", "site~aaaaaaaaaaaa", "site~bbbbbbbbbbbb"])
        #expect(rows.map(\.storeKey) == [other.storeKey, Self.newKey, Self.newKey], "ordered by the new folder's identity")
        #expect(rows[1].location == Self.first.location, "the person sees where the folder was")
        #expect(rows[1].newLocation == "/private/tmp/offstage-fixture/new/site", "and where it is now, which titles its row in Settings")
        #expect(CarryOverWiring.rows(of: []).isEmpty)
        #expect(CarryOverWiring.offerChoice(.carryOver) == .carryOver && CarryOverWiring.offerChoice(.notNow) == .notNow)
    }

    @Test("each candidate is one notification; status reports it with the old folder's name and its reason, never where it was")
    func notificationStatus() throws {
        let waits = CarryOverWiring.rows(of: [Self.offer]).map(PersonWait.loginOffer)
        #expect(waits.count == 2 && Set(waits.map(\.id)).count == 2 && waits.allSatisfy { $0.kind == .loginOffer })
        let notifier = PersonWaitNotifier()
        notifier.setOptedOutForTests(true)
        notifier.update(waits, isMenuShowing: true)
        let status = NotificationWiring.status(of: notifier.snapshot())
        #expect(status.waits.map(\.kind) == ["login_offer", "login_offer"])
        #expect(status.waits.map(\.state) == ["withheld_for_tests", "withheld_for_tests"], "withheld in a test run, not skipped for the open menu")
        #expect(status.waits.allSatisfy { $0.title == "\u{201C}site\u{201D} moved" && $0.body == PersonWait.Kind.loginOffer.reason })
        #expect(status.waits.allSatisfy { $0.actions == ["Carry Over", "Not Now", "Open Settings"] })
        let json = String(decoding: try JSONEncoder().encode(status), as: UTF8.self)
        #expect(!json.contains("offstage-fixture") && !json.contains("/private/"), "\(json)")
    }

    @Test("the dev hook's argument: action, optional candidate, then the session id, which may hold a colon")
    func request() {
        let list = DevLoginOfferRequest("list::claude-1")
        #expect(list != nil && list?.choice == nil && list?.claudeSessionID == "claude-1" && list?.candidate == nil)
        let carry = DevLoginOfferRequest("carry:site~aaaaaaaaaaaa:id:with:colons")
        #expect(carry?.choice == .carryOver && carry?.claudeSessionID == "id:with:colons" && carry?.candidate == "site~aaaaaaaaaaaa")
        #expect(DevLoginOfferRequest("decline::x")?.choice == .notNow)
        for bad in ["", "list", "list:claude-1", "carry::", "accept::claude-1"] { #expect(DevLoginOfferRequest(bad) == nil, "\(bad)") }
    }

    /// The answers the hook routed.
    private final class Routed: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        func record(_ call: String) { lock.withLock { calls.append(call) } }
        var all: [String] { lock.withLock { calls } }
    }

    private func commands(enabled: Bool = true, offer: SavedLoginsOffer?, routed: Routed,
                          outcome: SavedLoginsOfferOutcome = SavedLoginsOfferOutcome(kind: .carried, closedBrowsers: 1)) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { enabled },
            sessionHooks: AppHostCommands.SessionHooks(
                useStore: { _, _ in }, endSession: { _ in },
                loginOffer: { session in
                    routed.record("read \(session)")
                    return offer
                },
                answerLoginOffer: { row, choice in
                    routed.record("\(choice.rawValue) \(row.candidateProfile) \(row.storeKey == Self.newKey)")
                    return outcome
                }))
    }

    @Test("dev-login-offer lists, and answers as Settings does, the named candidate; names no path; refused without dev hooks")
    func devHook() throws {
        let routed = Routed()
        let target = commands(offer: Self.offer, routed: routed)
        let listed = try #require(target.answer(command: "dev-login-offer=list::claude-1"))
        #expect(listed == #"{"offers":[{"folder":"site","profile":"site~aaaaaaaaaaaa"},{"folder":"site","profile":"site~bbbbbbbbbbbb"}]}"#)
        #expect(!listed.contains("offstage-fixture"))

        let ambiguous = try #require(target.answer(command: "dev-login-offer=carry::claude-1"))
        #expect(ambiguous.contains(#""answered":false"#) && ambiguous.contains("name one by its profile"), "\(ambiguous)")
        let carried = try #require(target.answer(command: "dev-login-offer=carry:site~bbbbbbbbbbbb:claude-1"))
        #expect(carried.contains(#""answered":true"#) && carried.contains(#""outcome":"carried""#) && carried.contains(#""closed_browsers":1"#),
                "\(carried)")
        let unknown = try #require(target.answer(command: "dev-login-offer=decline:site~cccccccccccc:claude-1"))
        #expect(unknown.contains("names no such folder profile"), "\(unknown)")
        #expect(routed.all.filter { !$0.hasPrefix("read ") } == ["carry_over site~bbbbbbbbbbbb true"])

        let single = commands(offer: SavedLoginsOffer(storeKey: Self.newKey, profile: "p", candidates: [Self.first]), routed: routed,
                              outcome: SavedLoginsOfferOutcome(kind: .declined))
        let declined = try #require(single.answer(command: "dev-login-offer=decline::claude-2"))
        #expect(declined.contains(#""outcome":"declined""#) && !declined.contains("closed_browsers"), "\(declined)")

        let none = try #require(commands(offer: nil, routed: routed).answer(command: "dev-login-offer=carry::claude-3"))
        #expect(none.contains("no offer is pending"), "\(none)")
        #expect(commands(enabled: false, offer: Self.offer, routed: routed).answer(command: "dev-login-offer=list::claude-1")
            == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(commands(offer: Self.offer, routed: routed).answer(command: "dev-login-offer=list")?.contains("needs") == true)
    }
}
