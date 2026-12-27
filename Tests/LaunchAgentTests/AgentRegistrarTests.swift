import Testing
@testable import LaunchAgent

@Suite("Agent registration")
struct AgentRegistrarTests {
    private func registrar(
        service: FakeAgentService, launchd states: [LaunchdJobState?], maximumReregistrations: Int = 3
    ) -> AgentRegistrar {
        let clock = FakeClock()
        let verifier = LaunchVerifier(
            launchd: FakeLaunchd(states), waker: FakeWaker(), timing: clock.timing, timeout: 0.5, pollInterval: 0.25
        )
        return AgentRegistrar(
            service: service, verifier: verifier, timing: clock.timing,
            maximumReregistrations: maximumReregistrations, settleInterval: 0.5
        )
    }

    @Test("an unregistered agent is registered once, and a healthy launch needs nothing more")
    func firstRegistration() throws {
        let service = FakeAgentService(status: .notRegistered)
        let report = try registrar(service: service, launchd: [.idle, .running]).ensureRegistered(verifyLaunch: true)
        #expect(service.calls == ["register"])
        #expect(report.statusBefore == .notRegistered)
        #expect(report.statusAfter == .enabled)
        #expect(report.reregistrations == 0)
        #expect(report.launch.outcome == .started)
    }

    @Test("a registered agent that launches is left alone, as after an Apple Development rebuild")
    func healthyRegistrationIsUntouched() throws {
        let service = FakeAgentService(status: .enabled)
        let report = try registrar(service: service, launchd: [.idle, .running]).ensureRegistered(verifyLaunch: true)
        #expect(service.calls.isEmpty)
        #expect(report.reregistrations == 0)
    }

    @Test("a refused launch is repaired by unregister and register")
    func repairsRefusedLaunch() throws {
        let service = FakeAgentService(status: .enabled)
        // First verify: refused. After the cycle: idle, then running.
        let report = try registrar(service: service, launchd: [.idle, .refused, .idle, .running]).ensureRegistered(verifyLaunch: true)
        #expect(service.calls == ["unregister", "register"])
        #expect(report.reregistrations == 1)
        #expect(report.launch.outcome == .started)
    }

    @Test("a second cycle is tried when the first leaves the old constraint")
    func needsTwoCycles() throws {
        let service = FakeAgentService(status: .enabled)
        let states: [LaunchdJobState?] = [.idle, .refused, .idle, .refused, .idle, .running]
        let report = try registrar(service: service, launchd: states).ensureRegistered(verifyLaunch: true)
        #expect(service.calls == ["unregister", "register", "unregister", "register"])
        #expect(report.reregistrations == 2)
    }

    @Test("it gives up after the maximum number of cycles, with launchd's reason")
    func givesUp() {
        let service = FakeAgentService(status: .enabled)
        let subject = registrar(service: service, launchd: [.refused], maximumReregistrations: 2)
        #expect(throws: AgentRegistrationError.launchRefused(cycles: 2, detail: "needs LWCR update")) {
            try subject.ensureRegistered(verifyLaunch: true)
        }
        #expect(service.calls == ["unregister", "register", "unregister", "register"])
    }

    @Test("without the launch check nothing is repaired and launchd is not asked")
    func skipsLaunchCheck() throws {
        let service = FakeAgentService(status: .notRegistered)
        let report = try registrar(service: service, launchd: [.refused]).ensureRegistered(verifyLaunch: false)
        #expect(report.launch.outcome == .notChecked)
        #expect(service.calls == ["register"])
    }

    @Test("an agent macOS holds for approval is reported, not retried")
    func approvalRequired() {
        let service = FakeAgentService(status: .notRegistered, onRegister: .requiresApproval)
        #expect(throws: AgentRegistrationError.approvalRequired) {
            try registrar(service: service, launchd: [.running]).ensureRegistered(verifyLaunch: true)
        }
        #expect(service.calls == ["register"])
    }

    @Test("unregistering a registered agent calls SMAppService once, and an absent one not at all")
    func unregister() throws {
        let registered = FakeAgentService(status: .enabled)
        try registrar(service: registered, launchd: [.idle]).unregister()
        #expect(registered.calls == ["unregister"])
        let absent = FakeAgentService(status: .notRegistered)
        try registrar(service: absent, launchd: [.idle]).unregister()
        #expect(absent.calls.isEmpty)
    }
}
