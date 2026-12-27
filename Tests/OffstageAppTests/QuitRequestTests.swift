import CoreServices
import Foundation
import Testing

@testable import Offstage

/// ofs-285.11: which terminate requests are a logout, restart or shutdown, and how each request is
/// answered. Every event here is synthesized; nothing is sent.
@Suite("Quit request")
struct QuitRequestTests {
    /// AERegistry.h's codes, spelled as the header spells them.
    private static let headerCodes: [(QuitReason, String)] = [
        (.logOut, "logo"), (.reallyLogOut, "rlgo"), (.showRestartDialog, "rrst"), (.showShutdownDialog, "rsdn"),
        (.restart, "rest"), (.shutDown, "shut"), (.quitAll, "quia"),
    ]

    private static func code(_ text: String) -> OSType {
        text.utf8.reduce(0) { $0 << 8 | OSType($1) }
    }

    private static func quitEvent(eventID: AEEventID = AEEventID(kAEQuitApplication)) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass), eventID: eventID, targetDescriptor: .currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    private static func quitEvent(attribute value: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let event = quitEvent()
        event.setAttribute(value, forKeyword: AEKeyword(kAEQuitReason))
        return event
    }

    private static func quitEvent(parameter value: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let event = quitEvent()
        event.setParam(value, forKeyword: AEKeyword(kAEQuitReason))
        return event
    }

    // MARK: Reasons

    @Test("every quit reason in AERegistry.h is known, under its header code, and names round-trip")
    func headerReasons() {
        #expect(QuitReason.known.count == Self.headerCodes.count)
        for (reason, text) in Self.headerCodes {
            #expect(reason.code == Self.code(text), "\(reason)")
            #expect(QuitReason(code: Self.code(text)) == reason)
            #expect(QuitReason(name: reason.name) == reason)
            #expect(reason.description == "\(reason.name) ('\(text)')")
        }
        #expect(Set(QuitReason.known.map(\.name)).count == QuitReason.known.count)
        #expect(QuitReason(code: Self.code("zzzz")) == .other(Self.code("zzzz")))
        #expect(QuitReason(name: "other") == nil)
        #expect(QuitReason(name: "none") == nil)
        #expect(QuitReason.fourCharacters(1) == "0x00000001")
    }

    // MARK: Reading the event

    @Test("each reason is read from the attribute, as an enumerated value or a type", arguments: QuitReason.known)
    func attributeReason(_ reason: QuitReason) {
        for value in [NSAppleEventDescriptor(enumCode: reason.code), NSAppleEventDescriptor(typeCode: reason.code)] {
            let facts = QuitEventFacts(Self.quitEvent(attribute: value))
            #expect(facts == QuitEventFacts(isQuitEvent: true, reason: reason, placement: .attribute), "\(value)")
        }
    }

    @Test("each reason is read from the parameter too", arguments: QuitReason.known)
    func parameterReason(_ reason: QuitReason) {
        let facts = QuitEventFacts(Self.quitEvent(parameter: NSAppleEventDescriptor(enumCode: reason.code)))
        #expect(facts == QuitEventFacts(isQuitEvent: true, reason: reason, placement: .parameter))
    }

    @Test("four raw bytes count as a code; an unknown code is kept as other")
    func rawAndUnknown() {
        var code = Self.code("shut")
        let raw = NSAppleEventDescriptor(descriptorType: DescType(typeData), bytes: &code, length: 4)!
        #expect(QuitEventFacts.code(of: raw) == Self.code("shut"))
        let unknown = QuitEventFacts(Self.quitEvent(attribute: NSAppleEventDescriptor(enumCode: Self.code("zzzz"))))
        #expect(unknown.reason == .other(Self.code("zzzz")))
    }

    @Test("a quit event without a reason, or with a zero one, has no reason")
    func noReason() {
        #expect(QuitEventFacts(Self.quitEvent()) == QuitEventFacts(isQuitEvent: true, reason: nil, placement: nil))
        let zero = QuitEventFacts(Self.quitEvent(attribute: NSAppleEventDescriptor(enumCode: 0)))
        #expect(zero == QuitEventFacts(isQuitEvent: true, reason: nil, placement: nil))
    }

    @Test("no event, a non-quit event (even one with a reason) and a plain descriptor are not quit events")
    func notQuit() {
        #expect(QuitEventFacts(nil) == .noEvent)
        let open = Self.quitEvent(eventID: AEEventID(kAEOpenApplication))
        open.setAttribute(NSAppleEventDescriptor(enumCode: QuitReason.shutDown.code), forKeyword: AEKeyword(kAEQuitReason))
        #expect(QuitEventFacts(open) == .noEvent)
        #expect(QuitEventFacts(NSAppleEventDescriptor(string: "quit")) == .noEvent)
    }

    @Test("the dev hook's event reads back as the reason it carries, in either place, or none")
    func devHookEvent() {
        for reason in QuitReason.known {
            #expect(QuitEventFacts(QuitEventSender.quitEvent(reason: reason)) == QuitEventFacts(isQuitEvent: true, reason: reason, placement: .attribute))
            #expect(QuitEventFacts(QuitEventSender.quitEvent(reason: reason, placement: .parameter)) == QuitEventFacts(isQuitEvent: true, reason: reason, placement: .parameter))
        }
        #expect(QuitEventFacts(QuitEventSender.quitEvent(reason: nil)) == QuitEventFacts(isQuitEvent: true, reason: nil, placement: nil))
        let target = QuitEventSender.quitEvent(reason: .shutDown).attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr))
        #expect(target?.descriptorType == DescType(typeKernelProcessID), "addressed to this process by pid")
    }

    // MARK: Classification

    @Test("a quit event with a reason is a system quit, the loginwindow dialog requests included; without one, or with no event, it is the user's")
    func classify() {
        for reason in QuitReason.known + [.other(Self.code("zzzz"))] {
            for placement in [QuitEventFacts.Placement.attribute, .parameter] {
                let facts = QuitEventFacts(isQuitEvent: true, reason: reason, placement: placement)
                #expect(QuitOrigin.classify(facts, powerOffAge: nil) == .system(reason))
                #expect(QuitOrigin.classify(facts, powerOffAge: .zero) == .system(reason))
                #expect(QuitOrigin.classify(facts, powerOffAge: .seconds(3600)) == .system(reason))
            }
        }
        // Deliberate (see `QuitReason`): AppKit announces a power-off for these as well.
        for reason in [QuitReason.logOut, .showRestartDialog, .showShutdownDialog] {
            #expect(QuitOrigin.classify(QuitEventFacts(isQuitEvent: true, reason: reason, placement: .parameter), powerOffAge: nil) == .system(reason))
        }
        #expect(QuitOrigin.classify(QuitEventFacts(isQuitEvent: true, reason: nil, placement: nil), powerOffAge: nil) == .user)
        #expect(QuitOrigin.classify(.noEvent, powerOffAge: nil) == .user)
    }

    @Test("within the window after NSWorkspace announced a power-off, a request without a reason is a system quit too")
    func powerOffBackstop() {
        for age in [Duration.zero, .milliseconds(1), .seconds(5), QuitOrigin.powerOffWindow] {
            #expect(QuitOrigin.classify(.noEvent, powerOffAge: age) == .system(nil), "\(age)")
            #expect(QuitOrigin.classify(QuitEventFacts(isQuitEvent: true, reason: nil, placement: nil), powerOffAge: age) == .system(nil), "\(age)")
        }
    }

    @Test("an older announcement (a logout another app cancelled) no longer changes how the menubar Quit is answered")
    func powerOffExpires() {
        #expect(QuitOrigin.powerOffWindow == .seconds(60))
        for age in [QuitOrigin.powerOffWindow + .milliseconds(1), .seconds(61), .seconds(3600)] {
            #expect(QuitOrigin.classify(.noEvent, powerOffAge: age) == .user, "\(age)")
            #expect(QuitOrigin.classify(QuitEventFacts(isQuitEvent: true, reason: nil, placement: nil), powerOffAge: age) == .user, "\(age)")
        }
        var state = QuitState()
        #expect(state.request(from: QuitOrigin.classify(.noEvent, powerOffAge: .seconds(61))) == .prepareThenAskAgain)
    }

    // MARK: Decisions

    @Test("the decision table")
    func table() {
        let system = QuitOrigin.system(.reallyLogOut)
        #expect(QuitDecision.decide(origin: .user, phase: .running) == .prepareThenAskAgain)
        #expect(QuitDecision.decide(origin: .user, phase: .preparing) == .cancel)
        #expect(QuitDecision.decide(origin: .user, phase: .prepared) == .terminate)
        #expect(QuitDecision.decide(origin: .user, phase: .answeringNow) == .cancel)
        #expect(QuitDecision.decide(origin: system, phase: .running) == .answerNow(sayGoodbye: true))
        #expect(QuitDecision.decide(origin: system, phase: .preparing) == .answerNow(sayGoodbye: false))
        #expect(QuitDecision.decide(origin: system, phase: .prepared) == .terminate)
        #expect(QuitDecision.decide(origin: system, phase: .answeringNow) == .cancel)
        #expect(QuitDecision.decide(origin: .system(nil), phase: .running) == .answerNow(sayGoodbye: true))
        // While the SIGTERM path writes the stores (ofs-285.10), any request is re-entrant.
        #expect(QuitDecision.decide(origin: .user, phase: .sigterm) == .cancel)
        #expect(QuitDecision.decide(origin: system, phase: .sigterm) == .cancel)
        #expect(QuitDecision.decide(origin: .system(nil), phase: .sigterm) == .cancel)
    }

    @Test("a system quit is never cancelled on its first request, whatever the reason")
    func systemNeverCancelledFirst() {
        for reason in QuitReason.known + [.other(Self.code("zzzz")), nil] {
            for phase in [QuitPhase.running, .preparing, .prepared] {
                var state = QuitState()
                if phase != .running { _ = state.request(from: .user) }
                if phase == .prepared { state.preparationFinished() }
                #expect(state.phase == phase)
                let decision = state.request(from: .system(reason))
                #expect(decision != .cancel && decision != .prepareThenAskAgain, "\(String(describing: reason)) in \(phase)")
            }
        }
    }

    // MARK: Sequences and re-entrancy

    @Test("the menubar quit is unchanged: cancel and prepare, cancel again while preparing, then terminate on the second request")
    func menubarSequence() {
        var state = QuitState()
        #expect(state.request(from: .user) == .prepareThenAskAgain)
        #expect(state.phase == .preparing)
        #expect(state.request(from: .user) == .cancel)
        state.preparationFinished()
        #expect(state.phase == .prepared)
        #expect(state.request(from: .user) == .terminate)
    }

    @Test("a logout: answered at once; a request re-entering during the wait is cancelled; the next one terminates")
    func systemSequence() {
        var state = QuitState()
        #expect(state.request(from: .system(.reallyLogOut)) == .answerNow(sayGoodbye: true))
        #expect(state.phase == .answeringNow)
        #expect(state.request(from: .user) == .cancel)
        #expect(state.request(from: .system(.reallyLogOut)) == .cancel)
        state.answeredNow()
        #expect(state.request(from: .system(.reallyLogOut)) == .terminate)
        #expect(state.request(from: .user) == .terminate)
    }

    @Test("a logout during the menubar preparation answers at once without a second goodbye, and the preparation finishing during its wait cannot end it early")
    func systemDuringPreparation() {
        var state = QuitState()
        #expect(state.request(from: .user) == .prepareThenAskAgain)
        #expect(state.request(from: .system(.shutDown)) == .answerNow(sayGoodbye: false))
        // The preparation finishes inside the wait, then asks again from a main-queue block.
        state.preparationFinished()
        #expect(state.phase == .answeringNow, "the preparation must not mark the quit prepared while the wait runs")
        #expect(state.request(from: .user) == .cancel, "terminating here would end the process before the flush")
        state.answeredNow()
        #expect(state.phase == .prepared)
    }

    @Test("the preparation finishing moves only the preparing phase")
    func afterPreparation() {
        #expect(QuitPhase.preparing.afterPreparation() == .prepared)
        #expect(QuitPhase.answeringNow.afterPreparation() == .answeringNow)
        #expect(QuitPhase.prepared.afterPreparation() == .prepared)
        #expect(QuitPhase.running.afterPreparation() == .running)
        #expect(QuitPhase.sigterm.afterPreparation() == .sigterm)
    }

    // MARK: SIGTERM (ofs-285.10)

    @Test("a SIGTERM with no quit under way writes the stores; requests meanwhile are cancelled; its own request terminates, with no goodbye")
    func sigtermSequence() {
        var state = QuitState()
        #expect(state.signalReceived() == .writeStoresThenTerminate)
        #expect(state.phase == .sigterm)
        #expect(state.request(from: .user) == .cancel, "a dev-quit during the write: terminating would end the process before it")
        #expect(state.request(from: .system(.reallyLogOut)) == .cancel)
        #expect(state.signalReceived() == .leaveToQuitUnderWay(.sigterm), "a second signal reaching the main thread starts nothing")
        state.signalStoresWritten()
        #expect(state.phase == .prepared)
        // The path's own request: answered at once, and neither prepareThenAskAgain nor answerNow, the two that say goodbye.
        #expect(state.request(from: .user) == .terminate)
    }

    @Test("a SIGTERM during a quit under way starts nothing and leaves the phase alone")
    func sigtermDuringQuit() {
        var preparing = QuitState()
        _ = preparing.request(from: .user)
        var answering = QuitState()
        _ = answering.request(from: .system(.logOut))
        var prepared = preparing
        prepared.preparationFinished()
        for var state in [preparing, answering, prepared] {
            let phase = state.phase
            #expect(state.signalReceived() == .leaveToQuitUnderWay(phase))
            #expect(state.phase == phase)
        }
        #expect([preparing.phase, answering.phase, prepared.phase] == [.preparing, .answeringNow, .prepared])
    }
}
