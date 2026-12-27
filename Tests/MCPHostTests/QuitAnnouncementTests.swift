import Foundation
import Testing
@testable import MCPHost

@Suite("Quit announcement")
struct QuitAnnouncementTests {
    private func waitFor(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test("every attached helper hears goodbye; a connection that never said hello does not")
    func goodbyeReachesAttachedHelpers() async {
        let fixture = HostFixture()
        let first = fixture.connectHelper()
        let second = fixture.connectHelper()
        let statusOnly = fixture.connectHelper()
        _ = await first.sayHello(.fake(session: "one"))
        _ = await second.sayHello(.fake(session: "two", helperPID: 5001))
        _ = await statusOnly.ask("status")

        await fixture.announceQuit()

        #expect(await waitFor { first.hasReceivedGoodbye && second.hasReceivedGoodbye })
        #expect(!statusOnly.hasReceivedGoodbye)
    }

    @Test("with no helper attached the announcement completes at once")
    func noHelpers() async {
        let fixture = HostFixture()
        await fixture.announceQuit()
    }
}
