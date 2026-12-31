import Foundation
import HostShell
import OffstageEngine
import RelayWire
import SPIGuard
import Testing

@testable import Offstage

@Suite("Dev hooks")
struct DevHooksTests {
    @Test("only an Apple Development signature enables the hooks; ad hoc, unreadable and release signatures do not")
    func gate() {
        #expect(!DevHooks.isEnabled(leafCertificateName: nil))
        #expect(DevHooks.isEnabled(leafCertificateName: "Apple Development: Someone (ABCDE12345)"))
        #expect(!DevHooks.isEnabled(leafCertificateName: "Developer ID Application: Someone (ABCDE12345)"))
        #expect(!DevHooks.isEnabled(leafCertificateName: "Apple Distribution: Someone (ABCDE12345)"))
    }
}

/// A value a `@Sendable` closure sets, for checking that it ran.
private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}

@MainActor
@Suite("Dev quit command")
struct DevQuitCommandTests {
    private func commands(hooksAreEnabled: Bool) -> AppHostCommands {
        AppHostCommands(shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
                        version: "test", hooksAreEnabled: { hooksAreEnabled })
    }

    @Test("dev-quit fails closed when the build is not Apple Development signed, and does not terminate")
    func refusedWithoutDevHooks() {
        // If this were not refused, NSApp.terminate would be scheduled and the test process would quit.
        #expect(commands(hooksAreEnabled: false).answer(command: "dev-quit") == #"{"error":"dev hooks are disabled in this build"}"#)
    }

    @Test("dev-opbridge-self-test fails closed when the build is not Apple Development signed, and runs nothing")
    func opbridgeSelfTestRefusedWithoutDevHooks() {
        let ran = Locked(false)
        let target = AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { false },
            credentials: AppHostCommands.CredentialHooks(status: { nil }, selfTest: { ran.set(true); return "{}" }))
        #expect(target.answer(command: "dev-opbridge-self-test") == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(!ran.value)
    }

    @Test("dev-opbridge-self-test answers with the provider's self-test when dev hooks are on")
    func opbridgeSelfTestAnswers() {
        // A stand-in self-test: the real one runs in OnePasswordBridgeTests, where the archive is linked for it.
        let target = AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { true },
            credentials: AppHostCommands.CredentialHooks(status: { nil }, selfTest: { #"{"status":0}"# }))
        #expect(target.answer(command: "dev-opbridge-self-test") == #"{"status":0}"#)
    }

    @Test("dev-quit-reason fails closed when the build is not Apple Development signed, and sends nothing")
    func quitReasonRefusedWithoutDevHooks() {
        // If this were not refused, the test process would send itself a quit event.
        for argument in ["logout", "shutdown:parameter", "none"] {
            #expect(commands(hooksAreEnabled: false).answer(command: "dev-quit-reason=\(argument)") == #"{"error":"dev hooks are disabled in this build"}"#)
        }
    }

    @Test("dev-quit-reason refuses an unknown reason or placement before it sends anything")
    func quitReasonMalformed() {
        // Only arguments that are refused: a valid one would quit the test process.
        let target = commands(hooksAreEnabled: true)
        for argument in ["", "reboot", "none:parameter", "logout:attribute", "logout:parameter:x", "logout:run-loop:run-loop", "other", "LOGOUT"] {
            #expect(target.answer(command: "dev-quit-reason=\(argument)")?.contains("dev-quit-reason needs one of") == true, "\(argument)")
        }
    }

    @Test("dev-quit-reason arguments: a reason name or none, optionally as a parameter")
    func quitReasonArguments() {
        #expect(DevQuitReason("none") == DevQuitReason(reason: nil, placement: .attribute, context: .mainQueue))
        #expect(DevQuitReason("none:run-loop") == DevQuitReason(reason: nil, context: .runLoop))
        #expect(DevQuitReason("logout") == DevQuitReason(reason: .logOut, placement: .attribute))
        #expect(DevQuitReason("really-logout:parameter") == DevQuitReason(reason: .reallyLogOut, placement: .parameter))
        #expect(DevQuitReason("shutdown:run-loop:parameter") == DevQuitReason(reason: .shutDown, placement: .parameter, context: .runLoop))
        #expect(DevQuitReason("shutdown:parameter:run-loop") == DevQuitReason(reason: .shutDown, placement: .parameter, context: .runLoop))
        for reason in QuitReason.known {
            #expect(DevQuitReason(reason.name)?.reason == reason)
        }
        #expect(DevQuitReason("none:parameter") == nil)
        #expect(DevQuitReason("shutdown:") == nil)
    }
}

@MainActor
@Suite("Dev hosting command")
struct DevHostingCommandTests {
    /// Records what the command routed to the registry.
    private final class Routed: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        func record(_ mode: HostingMode, _ session: String) { lock.withLock { calls.append("\(mode.rawValue):\(session)") } }
        var all: [String] { lock.withLock { calls } }
    }

    private func commands(hooksAreEnabled: Bool, routed: Routed, failure: String? = nil) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled },
            switchHosting: { mode, session in
                routed.record(mode, session)
                if let failure { throw SwitchFailure(description: failure) }
                guard session == "claude-reports" else { return [] }
                return [HostingSwitchReport(tab: TabID("tab-1"), from: .live, to: .hidden, method: .replaced, restoreNavigations: 1,
                                            willSuspend: true, elapsedMilliseconds: 12)]
            })
    }

    private struct SwitchFailure: Error, CustomStringConvertible { var description: String }

    @Test("dev-hosting fails closed when the build is not Apple Development signed, and routes nothing")
    func refusedWithoutDevHooks() {
        let routed = Routed()
        let answer = commands(hooksAreEnabled: false, routed: routed).answer(command: "dev-hosting=live:claude-1")
        #expect(answer == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(routed.all.isEmpty)
    }

    @Test("dev-hosting routes the mode and the Claude session id, and answers with the mode")
    func routes() {
        let routed = Routed()
        let target = commands(hooksAreEnabled: true, routed: routed)
        #expect(target.answer(command: "dev-hosting=live:claude-1") == #"{"hosting":"live","switches":[]}"#)
        #expect(target.answer(command: "dev-hosting=hidden:id:with:colons") == #"{"hosting":"hidden","switches":[]}"#)
        #expect(routed.all == ["live:claude-1", "hidden:id:with:colons"])
    }

    @Test("dev-hosting answers with each tab's switch report (ofs-3jg.3)")
    func answersReports() throws {
        let target = commands(hooksAreEnabled: true, routed: Routed())
        let answer = try #require(target.answer(command: "dev-hosting=hidden:claude-reports"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any])
        #expect(object["hosting"] as? String == "hidden")
        let switches = try #require(object["switches"] as? [[String: Any]])
        #expect(switches.count == 1)
        #expect(switches.first?["tab"] as? String == "tab-1")
        #expect(switches.first?["method"] as? String == "replaced")
        #expect(switches.first?["restoreNavigations"] as? Int == 1)
        #expect(switches.first?["willSuspend"] as? Bool == true)
    }

    @Test("a bad mode or a missing session id is an error and routes nothing")
    func malformed() {
        let routed = Routed()
        let target = commands(hooksAreEnabled: true, routed: routed)
        for command in ["dev-hosting=", "dev-hosting=live", "dev-hosting=live:", "dev-hosting=bright:claude-1"] {
            #expect(target.answer(command: command)?.contains("dev-hosting needs") == true, "\(command)")
        }
        #expect(routed.all.isEmpty)
    }

    @Test("a failed switch comes back as an error with the reason")
    func failure() {
        let answer = commands(hooksAreEnabled: true, routed: Routed(), failure: "no Offstage session").answer(command: "dev-hosting=live:claude-1")
        #expect(answer == #"{"error":"no Offstage session"}"#)
    }
}

@MainActor
@Suite("Dev input route command")
struct DevInputRouteCommandTests {
    /// Records what the command routed to the registry.
    private final class Routed: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        func record(_ pin: InputRoutePin, _ session: String) {
            lock.withLock {
                let faults = pin.faults.isEmpty ? "" : "{\(pin.faults.map(\.rawValue).joined(separator: ","))}"
                calls.append("\(pin.route?.rawValue ?? "auto")[\(pin.missing.joined(separator: ","))]\(faults):\(session)")
            }
        }
        var all: [String] { lock.withLock { calls } }
    }

    private func commands(hooksAreEnabled: Bool, routed: Routed, appliedNow: Bool = true) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled },
            sessionHooks: AppHostCommands.SessionHooks(
                useStore: { _, _ in }, endSession: { _ in },
                pinInputRoute: { pin, session in
                    routed.record(pin, session)
                    return appliedNow
                }))
    }

    @Test("dev-input-route fails closed when the build is not Apple Development signed, and routes nothing")
    func refusedWithoutDevHooks() {
        let routed = Routed()
        let answer = commands(hooksAreEnabled: false, routed: routed)
            .answer(command: #"dev-input-route={"session":"claude-1","route":"nsevent"}"#)
        #expect(answer == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(routed.all.isEmpty)
    }

    @Test("dev-input-route routes the pin and the Claude session id, and says when it applies")
    func routes() {
        let routed = Routed()
        let now = commands(hooksAreEnabled: true, routed: routed)
        #expect(now.answer(command: #"dev-input-route={"session":"claude-1","route":"nsevent","missing":["_performInteraction:"]}"#)
                == #"{"applied":"now","missing":["_performInteraction:"],"route":"nsevent"}"#)
        let later = commands(hooksAreEnabled: true, routed: routed, appliedNow: false)
        #expect(later.answer(command: #"dev-input-route={"session":"claude-2","route":"auto"}"#)
                == #"{"applied":"at browser creation","missing":[],"route":"auto"}"#)
        #expect(routed.all == ["nsevent[_performInteraction:]:claude-1", "auto[]:claude-2"])
    }

    @Test("dev-input-route carries the dev faults to the pin and names them in its answer (ofs-57v.10)")
    func routesFaults() {
        let routed = Routed()
        let target = commands(hooksAreEnabled: true, routed: routed)
        #expect(target.answer(command: #"dev-input-route={"session":"claude-1","route":"spi","faults":["whole-text-key-press"]}"#)
                == #"{"applied":"now","faults":["whole-text-key-press"],"missing":[],"route":"spi"}"#)
        #expect(routed.all == ["spi[]{whole-text-key-press}:claude-1"])
        #expect(DevInputRouteRequest(#"{"session":"c","route":"auto","faults":["whole-text-key-press"]}"#)?.pin.isDefault == false)
        #expect(DevInputRouteRequest(#"{"session":"c","route":"auto","faults":[]}"#)?.pin.isDefault == true)
    }

    @Test("a malformed request is an error and routes nothing")
    func malformed() {
        let routed = Routed()
        let target = commands(hooksAreEnabled: true, routed: routed)
        for argument in ["", "nsevent", #"{"route":"nsevent"}"#, #"{"session":"","route":"nsevent"}"#,
                         #"{"session":"c","route":"js"}"#, #"{"session":"c","route":"spi","missing":"x"}"#,
                         #"{"session":"c","route":"spi","missing":["a,b"]}"#,
                         #"{"session":"c","route":"spi","faults":["no-such-fault"]}"#, #"{"session":"c","route":"spi","faults":"x"}"#] {
            #expect(target.answer(command: "dev-input-route=" + argument)?.contains("dev-input-route needs") == true, "\(argument)")
        }
        #expect(routed.all.isEmpty)
    }
}

/// `dev-spi-disable`. The registry change is always a stub here: the real one alters what the whole test process sees.
@MainActor
@Suite("Dev SPI disable command")
struct DevSPIDisableCommandTests {
    /// Records the names the command passed on.
    private final class Applied: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        func record(_ names: [String]) { lock.withLock { calls.append(names) } }
        var all: [[String]] { lock.withLock { calls } }
    }

    private func commands(hooksAreEnabled: Bool, applied: Applied, unmatched: [String] = []) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled },
            disableSPI: { names in
                applied.record(names)
                return SPIRegistry.DisableOutcome(entries: ["_env"] + names, unmatched: unmatched, unusable: ["persistence.cookie-flush"])
            })
    }

    @Test("dev-spi-disable fails closed when the build is not Apple Development signed, and changes nothing")
    func refusedWithoutDevHooks() {
        let applied = Applied()
        #expect(commands(hooksAreEnabled: false, applied: applied).answer(command: "dev-spi-disable=_a:")
                == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(applied.all.isEmpty)
    }

    @Test("dev-spi-disable passes the names, spaces kept, and answers with the entries and the unusable features")
    func applies() {
        let applied = Applied()
        let answer = commands(hooksAreEnabled: true, applied: applied)
            .answer(command: "dev-spi-disable=-[Example _name:], _b:")
        #expect(answer == #"{"entries":["_env","-[Example _name:]","_b:"],"unusable":["persistence.cookie-flush"]}"#)
        #expect(applied.all == [["-[Example _name:]", "_b:"]])
    }

    @Test("no names or an empty name is an error and changes nothing")
    func malformed() {
        let applied = Applied()
        let target = commands(hooksAreEnabled: true, applied: applied)
        for command in ["dev-spi-disable=", "dev-spi-disable=,", "dev-spi-disable=_a,,_b"] {
            #expect(target.answer(command: command)?.contains("dev-spi-disable needs") == true, "\(command)")
        }
        #expect(applied.all.isEmpty)
    }

    @Test("a name that matches no header symbol is an error naming it")
    func unmatched() {
        let answer = commands(hooksAreEnabled: true, applied: Applied(), unmatched: ["_typo:"]).answer(command: "dev-spi-disable=_typo:")
        #expect(answer?.contains("no header symbol matches _typo:") == true)
        #expect(answer?.contains("nothing was changed") == true)
    }
}

/// `dev-silent-sound` (ofs-285.15). The player is always a stub here: the real one asks the sound server for a sound, and
/// the test run's sound guard (scripts/swiftpm.zsh test) fails a run whose process asks for any.
@MainActor
@Suite("Dev silent sound command")
struct DevSilentSoundCommandTests {
    /// Counts the stub player's calls.
    private final class Plays: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func record() { lock.withLock { count += 1 } }
        var total: Int { lock.withLock { count } }
    }

    private struct PlayFailure: Error, CustomStringConvertible { var description: String }

    private func commands(hooksAreEnabled: Bool, plays: Plays, failure: String? = nil) -> AppHostCommands {
        AppHostCommands(
            shell: HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test"),
            version: "test", hooksAreEnabled: { hooksAreEnabled },
            playSilentSound: {
                plays.record()
                if let failure { throw PlayFailure(description: failure) }
                return 4097
            })
    }

    @Test("dev-silent-sound fails closed when the build is not Apple Development signed, and plays nothing")
    func refusedWithoutDevHooks() {
        let plays = Plays()
        #expect(commands(hooksAreEnabled: false, plays: plays).answer(command: "dev-silent-sound")
                == #"{"error":"dev hooks are disabled in this build"}"#)
        #expect(plays.total == 0)
    }

    @Test("dev-silent-sound plays once and answers with the sound's id")
    func plays() {
        let plays = Plays()
        #expect(commands(hooksAreEnabled: true, plays: plays).answer(command: "dev-silent-sound") == #"{"played":true,"sound_id":4097}"#)
        #expect(plays.total == 1)
    }

    @Test("a sound that cannot be made comes back as an error with the reason")
    func failure() {
        let answer = commands(hooksAreEnabled: true, plays: Plays(), failure: "AudioServicesCreateSystemSoundID failed (-50); nothing played")
            .answer(command: "dev-silent-sound")
        #expect(answer == #"{"error":"AudioServicesCreateSystemSoundID failed (-50); nothing played"}"#)
    }

    @Test("the WAV is 16-bit mono PCM at 8 kHz, 0.2 s, and every sample is 0")
    func silentWave() throws {
        let wave = SilentSystemSound.wave()
        #expect(wave.count == 44 + 3200)
        #expect(wave.prefix(4) == Data("RIFF".utf8) && wave.dropFirst(8).prefix(8) == Data("WAVEfmt ".utf8))
        #expect(wave.dropFirst(36).prefix(4) == Data("data".utf8))
        let field = { (offset: Int, size: Int) in wave.dropFirst(offset).prefix(size).reversed().reduce(0) { $0 << 8 | Int($1) } }
        #expect(field(20, 2) == 1 && field(22, 2) == 1 && field(24, 4) == 8000 && field(34, 2) == 16 && field(40, 4) == 3200)
        #expect(wave.dropFirst(44).allSatisfy { $0 == 0 })
        #expect(SilentSystemSound.isSilent(wave))
        var loud = wave
        loud[100] = 1
        #expect(!SilentSystemSound.isSilent(loud))
        #expect(!SilentSystemSound.isSilent(wave.dropLast(2)))
    }

    @Test("the system's own sound ids are never played: the alert, the screen flash, vibrate, none")
    func reservedIDs() {
        for reserved: UInt32 in [0, 0x1000, 0xFFE, 0xFFF] {
            #expect(!SilentSystemSound.isOwnSound(reserved), "\(reserved)")
        }
        #expect(SilentSystemSound.isOwnSound(4097))
    }
}

@MainActor
@Suite("Credential status")
struct CredentialStatusTests {
    @Test("app-status carries the credential state the provider reported, as given")
    func statusCarriesCredentials() {
        let shell = HostShell(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-test")), version: "test")
        let credentials = CredentialStatus(provider: "1password", state: "not_configured", detail: "no credentials.json")
        #expect(AppStatusBuilder(shell: shell, version: "test", credentials: credentials).build(includeWindows: false).credentials == credentials)
        #expect(AppStatusBuilder(shell: shell, version: "test").build(includeWindows: false).credentials == nil)
    }
}
