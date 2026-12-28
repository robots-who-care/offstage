import Testing
@testable import LaunchAgent

@Suite("Agent registration")
struct AgentRegistrarTests {
    private func registrar(
        service: FakeAgentService, launchd states: [LaunchdJobState?], maximumReregistrations: Int = 3,
        clock: FakeClock = FakeClock(), notices: NoticeLog = NoticeLog()
    ) -> AgentRegistrar {
        let verifier = LaunchVerifier(
            launchd: FakeLaunchd(states), waker: FakeWaker(), timing: clock.timing, timeout: 0.5, pollInterval: 0.25
        )
        return AgentRegistrar(
            service: service, verifier: verifier, timing: clock.timing,
            maximumReregistrations: maximumReregistrations, settleInterval: 0.5, refusalWaitInterval: 15,
            retryNotice: { cycle, maximum, wait, reason in notices.append("\(cycle)/\(maximum) \(Int(wait))s \(reason)") }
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

    @Test("a refused launch is repaired by unregister and register, after waiting for launchd's constraint update")
    func repairsRefusedLaunch() throws {
        let service = FakeAgentService(status: .enabled)
        let clock = FakeClock(), notices = NoticeLog()
        // First verify: refused. After the cycle: idle, then running.
        let report = try registrar(service: service, launchd: [.idle, .refused, .idle, .running], clock: clock, notices: notices)
            .ensureRegistered(verifyLaunch: true)
        #expect(service.calls == ["unregister", "register"])
        #expect(report.reregistrations == 1)
        #expect(report.waitedSeconds == 15)
        #expect(report.launch.outcome == .started)
        // The 15 s wait comes before the unregister and its 0.5 s settle (the verifier's polls are 0.25 s).
        #expect(clock.pauses.filter { $0 >= 0.5 } == [15, 0.5])
        #expect(notices.lines == ["1/3 15s needs LWCR update"])
    }

    @Test("no cycle runs without the wait: quick cycles never worked (ofs-7cz.19)")
    func neverCyclesQuicklyAfterARefusal() throws {
        let service = FakeAgentService(status: .enabled)
        let clock = FakeClock()
        let states: [LaunchdJobState?] = [.idle, .refused, .idle, .refused, .idle, .running]
        _ = try registrar(service: service, launchd: states, clock: clock).ensureRegistered(verifyLaunch: true)
        #expect(clock.pauses.filter { $0 >= 0.5 } == [15, 0.5, 15, 0.5])
    }

    @Test("a second cycle is tried when the first leaves the old constraint")
    func needsTwoCycles() throws {
        let service = FakeAgentService(status: .enabled)
        let states: [LaunchdJobState?] = [.idle, .refused, .idle, .refused, .idle, .running]
        let notices = NoticeLog()
        let report = try registrar(service: service, launchd: states, notices: notices).ensureRegistered(verifyLaunch: true)
        #expect(service.calls == ["unregister", "register", "unregister", "register"])
        #expect(report.reregistrations == 2)
        #expect(report.waitedSeconds == 30)
        #expect(notices.lines == ["1/3 15s needs LWCR update", "2/3 15s needs LWCR update"])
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

    @Test("a launch that only timed out is retried without the constraint wait")
    func timeoutIsNotARefusal() {
        let service = FakeAgentService(status: .enabled)
        let clock = FakeClock(), notices = NoticeLog()
        let subject = registrar(service: service, launchd: [.idle], maximumReregistrations: 1, clock: clock, notices: notices)
        #expect(throws: AgentRegistrationError.launchRefused(cycles: 1, detail: "no process after 0.5 s")) {
            try subject.ensureRegistered(verifyLaunch: true)
        }
        #expect(!clock.pauses.contains(15))
        #expect(notices.lines.isEmpty)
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
