import AppKit
import Credentials
import Foundation
import HostShell
import MCPHost
import MCPTools
import OffstageEngine
import RelayWire
import SPIGuard
import WebKitEngine

/// The helper commands that need the running app's state:
///
/// | Command | Answer |
/// |---|---|
/// | `counters` | the invisibility counters (`CounterSnapshot`, snake_case keys) |
/// | `app-status`, `app-status:windows` | `AppStatus` for `offstage-mcp status`, with or without the window listing |
/// | `dev-icon-state=<state>` | forces the menubar icon to a `StatusIconState`, or `auto` to follow the registry (dev builds only) |
/// | `dev-pause=<on\|off\|status>` | `{"paused":true,"changed":true,"refused_calls":0,"refused_since_paused":0,"refused_by_tool":{}}` (`PauseStatus`): pauses or resumes every session as the status menu's Pause Agents and Resume Agents do (stored in settings.json, logged, shown on the icon and the menu), or only reads the pause; `changed` is absent for `status` (dev builds only; ofs-ml8.13) |
/// | `dev-approval=<list\|allow\|allow-once\|deny>:<claude session id>` | `{"answered":true,"choice":"allow_for_session","pending":[],"allowed":1}` (`DevApprovalAnswer`): answers the session's oldest pending approval as the person's Allow for This Session (`allow`), Allow Once (`allow-once`) or Deny (`deny`) in the status menu would, or only lists its pending approvals (`list`, no `answered`); `answered` is false when none was pending or the oldest does not offer that answer. Each pending approval is its id, prompt, detail and choices; `allowed` counts the subjects the session allows (dev builds only; ofs-ml8.8, ofs-0y0.19) |
/// | `dev-status-item=<hidden\|auto\|status>` | `{"changed":true,"mode":"hidden","real_reasons":[],"real_shown":true,"shown":false}` (`StatusItemStatus`): `hidden` makes a reopen count the menubar icon as hidden, so it shows the fallback window; `auto` returns to the app's own reading; `status` only reads it, with no `changed`. In memory only: no setting changes and the icon stays in the menu bar; each change is logged (dev builds only; ofs-wfs) |
/// | `dev-notifications=<off\|on\|status>` | `{"posting":"off_for_tests","changed":true,"authorization":"authorized","authorization_requested":false,"waits":[],...}` (`NotificationsStatus`): `off` turns the system notifications of the waits on the person off for a test run (nothing posted, the permission never asked; each wait that begins meanwhile is withheld for its life), `on` turns them back on, `status` only reads them, with no `changed`. In memory only, so a relaunch is back on (dev builds only; ofs-ml8.5) |
/// | `dev-notification-click=<id>` | `{"clicked":true,"click":{"id":"offstage.approval.3","session":"...","response":"status_menu","rehearsal":true,"person_span":true,"first_row_session":"..."}}` (`DevNotificationClickAnswer`): rehearses a click on the notification of a wait the app holds now, posted or withheld: the session's rows come first as for a click and the menu-or-fallback decision is made, but nothing is opened, so nothing reaches the screen, and no person span is held (one would file the app's last activation as the person's); `person_span` says a real click holds one; `{"clicked":false,"reason":...}` for an id no wait has (dev builds only; ofs-ml8.5) |
/// | `dev-login-offer=<list\|carry\|decline>:[<candidate profile>]:<claude session id>` | `{"offers":[{"folder":"site","profile":"site~3f9a2c1d5e6b"}],"answered":true,"outcome":"carried","closed_browsers":1}` (`DevLoginOfferAnswer`): answers the pending offer of a moved folder's saved logins for the session's profile as the person's Carry Over (`carry`) or Not Now (`decline`) on the offer's notification or in Settings' Profiles pane would, through the same answer, about the candidate named by its profile (optional when there is one), or only lists the offer's candidates (`list`, no `answered`); `outcome` is `carried`, `declined`, `gone` or `failed`, with `reason` when there is one; the answer names folders by their last component and profiles by name, never a path. It holds no person span (dev builds only; ofs-bkw) |
/// | `dev-notification-action=<show-in-menu\|allow\|allow-once\|deny>:<rehearse\|answer>:<id>` | `{"clicked":true,"answer":{"id":"offstage.approval.3","session":"...","choice":"allow_for_session","approval":3,"offered":true,"rehearsal":true,"person_span":true,"answered":false}}` (`DevNotificationClickAnswer`): rehearses an action in the Options of a wait's notification (ofs-ab4). `show-in-menu` rehearses it as a click (the answer's `click`, with `"action":"show_in_menu"`; `rehearse` only). An answer (`allow` for Allow for This Session, `allow-once`, `deny`) is decided as the person's would be (which question, whether the notification offers the answer and the question still waits, the span a real answer holds) and answers nothing; with `answer` the question is then answered through `dev-approval`'s path (logged as the dev hook's, no person span), and `answered` says whether it was, as `status --json`'s `last_answer` then does. `{"clicked":false,"reason":...}` for an id no wait has (dev builds only) |
/// | `dev-handback=<handed-back\|couldnt\|status>:<claude session id>` | `{"ended":true,"result":"handed_back","history":[{"event":"requested","handoff":1,"seconds":0},...]}` (`DevHandBackAnswer`): ends the session's pending `request_human` handoff as the window's Hand Back or Couldn't Do It would (the window, if open, is taken down), or only reads it (`status`, no `ended`); `pending` is the handoff still waiting (id, reason, `taken_over`, `seconds_left`), `history` the session's rows; `ended` is false when none was pending (dev builds only; ofs-ml8.6) |
/// | `dev-gate-run=<json>`, `dev-gate-status` | start the input gate's cases inside this app, and read its state (dev builds only; `DevGateHook`) |
/// | `dev-quit` | `{"quitting":true}`, then quits the app as the menubar's Quit item does, through `NSApp.terminate` (dev builds only; ofs-gck) |
/// | `dev-quit-reason=<reason>[:parameter][:run-loop]` | `{"quitting":true,"reason":"rlgo","from":"main-queue"}`, then sends this process the quit Apple Event a logout, restart or shutdown sends, with that `kAEQuitReason` (an attribute, or a parameter with `:parameter`), from a main-queue block or, with `:run-loop`, from a run-loop block; `none` sends it with no reason (dev builds only; ofs-285.11, `QuitEventSender`) |
/// | `dev-hosting=<live\|hidden>:<claude session id>` | `{"hosting":"live","switches":[...]}` after the hosting switch (ofs-3jg.3): live moves the session's current tab live, hidden every tab hidden; `switches` holds each tab's `HostingSwitchReport` (dev builds only) |
/// | `dev-idle=<tier 1 s>[,<tier 2 s>[,<tier 3 s>]]\|default\|status\|unload:<claude session id>` | `{"idle":{"state":"running","idle_since":"...","next_tier":1,"due_at":"...","timeouts":{"tier1_s":3,"tier2_s":1800,"tier3_s":28800,"source":"dev"},...}}` (`SessionIdleStatus`, as `status --json` shows it under the session's `idle`): gives the session its own idle timeouts in seconds (a tier left out keeps the product's value; each at most a day, in order), `default` puts the product's back, both starting a new idle period from now unless a call, a reveal, a handoff or a question holds the clock; `status` only reads it. In memory only, gone with the session. `cap=<1 to 100>` sets the app's loaded-session cap for every session until `cap=default` or a quit (ofs-3jg.8); `unload` takes the session to idle tier 3 at once, as the menu's Unload Now does, and answers its idle state after (ofs-3jg.10) (dev builds only; ofs-3jg.4) |
/// | `dev-store=<store uuid>:<claude session id>` | `{"store":"<uuid>"}`: the session's browser, once created, uses that persistent store (dev builds only; ofs-1t4.22) |
/// | `dev-end-session=<claude session id>` | `{"ended":true}` after the session was ended as `/clear` and End Session end one: hard unload, record forgotten (dev builds only) |
/// | `dev-forget-profile-store=<claude session id>` | `{"forgot":true,"store":"<uuid>"}` after the session was ended as `dev-end-session` ends it and its profile's entry was removed from `profile-stores.json`, so the profile's next browser gets a new, empty store; `{"forgot":false}` when the profile had no entry. The store stays on disk until the caller deletes it after a quit (dev builds only; ofs-5mq.2, the e2e case that makes a profile's store on purpose) |
/// | `dev-input-route=<json>` | `{"session":"<claude session id>","route":"auto\|spi\|nsevent\|script","missing":["sym"],"faults":["whole-text-key-press"]}` pins the session's input route, and injects the named `InputFault`s into its input (`faults` optional; ofs-57v.10); answers `{"route":"nsevent","missing":[...],"applied":"now"}` or `"at browser creation"`, with `faults` when it named any (dev builds only; ofs-5uz.3) |
/// | `dev-spi-disable=<name>[,<name>...]` | `{"entries":[...],"unusable":["persistence.cookie-flush",...]}`: adds the names to this process's SPI disable list, as `OFFSTAGE_SPI_DISABLE` would at launch, until the app quits; `entries` is the list now in effect, `unusable` every `SPIFeature` raw value not usable afterward. A name that matches no header symbol is an error and changes nothing (dev builds only; the e2e harness's cookie-quit stub) |
/// | `dev-force-activation` | `{"posted":true}` after posting the did-become-active notification once |
/// | `dev-silent-sound` | `{"played":true,"sound_id":4097}` after asking the system sound server to play a sound of all-zero samples, which it logs as a request from the app (dev builds only; ofs-285.15, `SilentSystemSound`) |
/// | `dev-opbridge-self-test` | the 1Password SDK core's self-test run inside this app: `{"self_test":{...},"status":0,"process_hardened":true,"archive_api_version":2,...}`; it creates no client and contacts nothing (dev builds only; ofs-57v.2) |
/// | `dev-credential-provider=<1password\|fixture>` | `{"provider":"fixture","previous":"1password","state":"ready","available":["1password","fixture"]}` (plus `detail` when the state has one) after the app's credential provider was switched until it quits; in a build without the fixture provider, `fixture` answers `{"error":"this build has no fixture provider: ..."}` and changes nothing (dev builds only; ofs-57v.3) |
/// | `dev-credentials-probe=<json>` | `{"origin":"https://example.com","resolve":true}`: asks the selected credential provider for the items matching that origin and, with `resolve`, reads the first match's password; answers counts, states and times only (`CredentialProbe.Answer`: no item, name or value, not even a length; an account that did not answer while others did by position, `accounts_unanswered`), so a sitting can watch the approval prompt, a re-prompt and call times (dev builds only; ofs-57v.2, ofs-o8t) |
///
/// `dev-force-activation` is the e2e runner's `OFFSTAGE_TEST_ACTIVATE=1` hook (harness/e2e.zsh). It
/// takes the same counting path as `Offstage --shell-report --force-activation`: the notification
/// is posted and the app is never really activated, so nothing takes the user's focus. `DevHooks`
/// refuses it in builds signed for release.
///
/// `dev-silent-sound` is `OFFSTAGE_TEST_SILENT_SOUND=1` in harness/gate.zsh and harness/e2e.zsh: it shows their
/// sound-server invariant failing with a request nobody can hear. It never plays an alert.
final class AppHostCommands: HostCommandAnswering {
    private static let iconStatePrefix = "dev-icon-state="
    private static let gateRunPrefix = "dev-gate-run="
    private static let hostingPrefix = "dev-hosting="
    private static let idlePrefix = "dev-idle="
    private static let storePrefix = "dev-store="
    private static let endSessionPrefix = "dev-end-session="
    private static let forgetProfileStorePrefix = "dev-forget-profile-store="
    private static let quitReasonPrefix = "dev-quit-reason="
    private static let inputRoutePrefix = "dev-input-route="
    private static let spiDisablePrefix = "dev-spi-disable="
    private static let credentialProviderPrefix = "dev-credential-provider="
    private static let credentialsProbePrefix = "dev-credentials-probe="
    private static let pausePrefix = "dev-pause="
    private static let approvalPrefix = "dev-approval="
    private static let statusItemPrefix = "dev-status-item="
    private static let notificationsPrefix = "dev-notifications="
    private static let notificationClickPrefix = "dev-notification-click="
    private static let loginOfferPrefix = "dev-login-offer="
    private static let notificationActionPrefix = "dev-notification-action="
    private static let handBackPrefix = "dev-handback="

    /// Switches a Claude session's hosting and returns what each tab's switch did; throws what went wrong. Runs off the
    /// main actor.
    typealias HostingSwitch = @Sendable (_ mode: HostingMode, _ claudeSessionID: String) async throws -> [HostingSwitchReport]

    /// The registry calls behind the session dev hooks. Each throws what went wrong.
    struct SessionHooks: Sendable {
        /// Gives a Claude session's browser, once created, the persistent store with this identifier.
        var useStore: @Sendable (_ store: UUID, _ claudeSessionID: String) async throws -> Void
        /// Ends a Claude session with a hard unload.
        var endSession: @Sendable (_ claudeSessionID: String) async throws -> Void
        /// Pins a Claude session's input route (ofs-5uz.3); returns whether it is in effect now (false: at browser
        /// creation).
        var pinInputRoute: @Sendable (_ pin: InputRoutePin, _ claudeSessionID: String) async throws -> Bool =
            { _, _ in throw HostingSwitchError.unavailable }
        /// Ends a Claude session and removes its profile's entry from the store map (ofs-5mq.2); returns the identifier
        /// the entry had, or nil when it had none.
        var forgetProfileStore: @Sendable (_ claudeSessionID: String) async throws -> UUID? = { _ in throw HostingSwitchError.unavailable }
        /// The pending offer of a moved folder's saved logins for a Claude session's profile (ofs-bkw), or nil.
        var loginOffer: @Sendable (_ claudeSessionID: String) -> SavedLoginsOffer? = { _ in nil }
        /// Sets, clears or reads a Claude session's idle timeouts (ofs-3jg.4); returns its idle state.
        var idle: @Sendable (_ request: IdleDevRequest, _ claudeSessionID: String) async throws -> SessionIdleStatus =
            { _, _ in throw HostingSwitchError.unavailable }
        /// Answers an offer as the person's choice in the menu does, through the same handler.
        var answerLoginOffer: @Sendable (_ offer: SessionLoginOfferRow, _ choice: SessionLoginOfferRow.Choice) async
            -> SavedLoginsOfferOutcome = { _, _ in SavedLoginsOfferOutcome(kind: .gone, reason: "this app makes no such offers") }

        static let unavailable = SessionHooks(
            useStore: { _, _ in throw HostingSwitchError.unavailable },
            endSession: { _ in throw HostingSwitchError.unavailable })
    }

    private let shell: HostShell
    private let version: String
    private let hooksAreEnabled: @Sendable () -> Bool
    private let switchHosting: HostingSwitch
    private let sessionHooks: SessionHooks
    /// Plays the dev hook's silent system sound and returns its id (`SilentSystemSound.play`; a stub in tests, which
    /// must make no sound-server request).
    private let playSilentSound: @Sendable () throws -> UInt32
    /// Adds names to the SPI disable list (`SPIRegistry.disable(adding:)`, which runs on the main actor; a stub in tests,
    /// which must not change the process's registry).
    private let disableSPI: @Sendable (_ names: [String]) -> SPIRegistry.DisableOutcome
    /// The credential provider behind `app-status`, `dev-opbridge-self-test` (ofs-57v.2) and `dev-credential-provider`
    /// (ofs-57v.3).
    struct CredentialHooks: Sendable {
        /// The provider's state for `status`, read without creating a client or asking the password manager anything.
        var status: @Sendable () -> CredentialStatus?
        /// The SDK core's self-test, as JSON.
        var selfTest: @Sendable () -> String
        /// The providers this build carries, by name, the default first.
        var available: [String] = []
        /// Makes the named provider the app's until it quits or another is selected, and returns the name of the one it
        /// replaced; throws, changing nothing, when the build carries no provider by that name.
        var select: @Sendable (_ name: String) throws(CredentialSelectionError) -> String = { name throws(CredentialSelectionError) in
            throw .notInThisBuild(name: name, available: [])
        }
        /// The provider `dev-credentials-probe` asks: the app's (`AppCredentials.provider`), which forwards to the selectable
        /// provider, so it follows `select`, and registers a password it reads in the redaction set (ofs-57v.6).
        var provider: (any CredentialProvider)?

        static let unavailable = CredentialHooks(status: { nil }, selfTest: { #"{"error":"this app has no credential provider"}"# })
    }

    private let credentials: CredentialHooks
    /// The person's pause of every session (ofs-ml8.13), for `app-status` and `dev-pause`; nil in an app built without it.
    private let pause: AppPause?
    /// The sessions the person has in a reveal window (ofs-ml8.3), for `app-status` (ofs-925); nil in an app built without it.
    private let reveals: SessionReveals?
    /// The person's approvals (ofs-ml8.8), for `dev-approval`; nil in an app built without them.
    private let approvals: PersonApprovals?
    /// The agent's stored passkeys per site (ofs-0y0.19), for `app-status`, read off the main thread; nil in an app built
    /// without a passkey store.
    private let passkeys: (@Sendable () -> PasskeyStatus)?
    /// The handoffs to the person (ofs-ml8.6), for `dev-handback`; nil in an app built without them.
    private let handBack: DevHandBackHook?
    /// One gate run at a time, for the life of the app.
    @MainActor private static let gate = DevGateHook()

    init(
        shell: HostShell, version: String, hooksAreEnabled: @escaping @Sendable () -> Bool = { DevHooks.isEnabled },
        switchHosting: @escaping HostingSwitch = { _, _ in throw HostingSwitchError.unavailable },
        sessionHooks: SessionHooks = .unavailable,
        playSilentSound: @escaping @Sendable () throws -> UInt32 = { try SilentSystemSound.play() },
        disableSPI: @escaping @Sendable (_ names: [String]) -> SPIRegistry.DisableOutcome = { names in
            DispatchQueue.main.sync { MainActor.assumeIsolated { SPIRegistry.disable(adding: names) } }
        },
        credentials: CredentialHooks = .unavailable,
        pause: AppPause? = nil,
        reveals: SessionReveals? = nil,
        approvals: PersonApprovals? = nil,
        passkeys: (@Sendable () -> PasskeyStatus)? = nil,
        handBack: DevHandBackHook? = nil
    ) {
        self.handBack = handBack
        self.passkeys = passkeys
        self.approvals = approvals
        self.reveals = reveals
        self.pause = pause
        self.credentials = credentials
        self.shell = shell
        self.version = version
        self.hooksAreEnabled = hooksAreEnabled
        self.switchHosting = switchHosting
        self.sessionHooks = sessionHooks
        self.playSilentSound = playSilentSound
        self.disableSPI = disableSPI
    }

    func answer(command: String) -> String? {
        switch command {
        case "counters": countersJSON()
        case "app-status": appStatusJSON(includeWindows: false)
        case "app-status:windows": appStatusJSON(includeWindows: true)
        case "dev-force-activation": forceActivation()
        case "dev-silent-sound": silentSound()
        case "dev-opbridge-self-test": opbridgeSelfTest()
        case "dev-quit": quit()
        case _ where command.hasPrefix(Self.quitReasonPrefix): quit(reason: String(command.dropFirst(Self.quitReasonPrefix.count)))
        case _ where command.hasPrefix(Self.hostingPrefix): setHosting(String(command.dropFirst(Self.hostingPrefix.count)))
        case _ where command.hasPrefix(Self.idlePrefix): setIdle(String(command.dropFirst(Self.idlePrefix.count)))
        case _ where command.hasPrefix(Self.storePrefix): useStore(String(command.dropFirst(Self.storePrefix.count)))
        case _ where command.hasPrefix(Self.endSessionPrefix): endSession(String(command.dropFirst(Self.endSessionPrefix.count)))
        case _ where command.hasPrefix(Self.forgetProfileStorePrefix):
            forgetProfileStore(String(command.dropFirst(Self.forgetProfileStorePrefix.count)))
        case _ where command.hasPrefix(Self.spiDisablePrefix): disableSPI(String(command.dropFirst(Self.spiDisablePrefix.count)))
        case _ where command.hasPrefix(Self.inputRoutePrefix): pinInputRoute(String(command.dropFirst(Self.inputRoutePrefix.count)))
        case _ where command.hasPrefix(Self.credentialProviderPrefix):
            selectCredentialProvider(String(command.dropFirst(Self.credentialProviderPrefix.count)))
        case _ where command.hasPrefix(Self.pausePrefix): setPause(String(command.dropFirst(Self.pausePrefix.count)))
        case _ where command.hasPrefix(Self.approvalPrefix): answerApproval(String(command.dropFirst(Self.approvalPrefix.count)))
        case _ where command.hasPrefix(Self.statusItemPrefix): setStatusItem(String(command.dropFirst(Self.statusItemPrefix.count)))
        case _ where command.hasPrefix(Self.notificationsPrefix): setNotifications(String(command.dropFirst(Self.notificationsPrefix.count)))
        case _ where command.hasPrefix(Self.notificationClickPrefix):
            clickNotification(String(command.dropFirst(Self.notificationClickPrefix.count)))
        case _ where command.hasPrefix(Self.loginOfferPrefix): answerLoginOffer(String(command.dropFirst(Self.loginOfferPrefix.count)))
        case _ where command.hasPrefix(Self.notificationActionPrefix):
            notificationAction(String(command.dropFirst(Self.notificationActionPrefix.count)))
        case _ where command.hasPrefix(Self.handBackPrefix): endHandoff(String(command.dropFirst(Self.handBackPrefix.count)))
        case "dev-gate-status": gateHook { $0.statusJSON() }
        case _ where command.hasPrefix(Self.gateRunPrefix):
            gateHook { [shell] in $0.start(requestJSON: String(command.dropFirst(Self.gateRunPrefix.count)), scopes: shell.counters.scopes) }
        case _ where command.hasPrefix(Self.iconStatePrefix): forceIconState(String(command.dropFirst(Self.iconStatePrefix.count)))
        default: nil
        }
    }

    // MARK: Commands

    /// Called on the listener's queue, so it waits for the main actor, which owns the counters.
    private func countersJSON() -> String {
        let snapshot = DispatchQueue.main.sync { MainActor.assumeIsolated { shell.counters.snapshot() } }
        return Self.encode(snapshot)
    }

    /// The credential state is read here, off the main thread: it reads a small file and the session's lock state, and
    /// never creates a client. So are the passkey counts: the passkey store's kept list, read from the Keychain's attributes
    /// the first time (never a key, never a prompt).
    private func appStatusJSON(includeWindows: Bool) -> String {
        let credentialStatus = credentials.status()
        let pauseStatus = pause?.status()
        let revealStatus = reveals.map(Self.revealStatus(of:))
        let passkeyStatus = passkeys?()
        let status = DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                AppStatusBuilder(shell: shell, version: version, credentials: credentialStatus, pause: pauseStatus, reveal: revealStatus,
                                 passkeys: passkeyStatus)
                    .build(includeWindows: includeWindows)
            }
        }
        return StatusJSON.string(from: status)
    }

    /// The reveals as `status` reports them (ofs-925): counts from `SessionReveals` and the clipboard gate's loans.
    static func revealStatus(of reveals: SessionReveals) -> RevealStatus {
        let snapshot = reveals.snapshot
        return RevealStatus(shown: snapshot.revealed.count, refusedCalls: snapshot.refusedCalls, refusedByTool: snapshot.refusedByTool,
                            personPastes: PasteboardGate.loansMade, refusedPasteCommands: PasteboardGate.refusedPasteCommandCount,
                            cutShortPastes: PasteboardGate.abandonedLoanCount)
    }

    /// Pauses or resumes every session as the status menu does (ofs-ml8.13), or reads the pause. The change is stored and
    /// logged by `AppPause`; the icon and the menu then follow at once, on the main thread, without waiting for this answer.
    private func setPause(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard let pause else { return Self.encode(["error": "this app has no pause"]) }
        let answer: PauseStatus
        switch argument {
        case "on": answer = pause.setPaused(true, from: .devHook)
        case "off": answer = pause.setPaused(false, from: .devHook)
        case "status": answer = pause.status()
        default: return Self.encode(["error": "dev-pause takes on, off or status"])
        }
        if answer.changed == true {
            let shell = shell
            DispatchQueue.main.async { MainActor.assumeIsolated { shell.refreshStatusIcon() } }
        }
        return Self.encode(answer)
    }

    /// Answers a session's oldest pending approval as the person's choice in the status menu would (ofs-ml8.8), or lists
    /// the session's pending approvals. `argument` is `<list|allow|allow-once|deny>:<claude session id>`. The answer is logged by the
    /// approvals as coming from the dev hook; the menu and the icon then follow at once, on the main thread.
    private func answerApproval(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard let approvals else { return Self.encode(["error": "this app has no approvals"]) }
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        let choices: [String: ApprovalChoice] = ["allow": .allowForSession, "allow-once": .allowOnce, "deny": .deny]
        guard parts.count == 2, !parts[1].isEmpty, parts[0] == "list" || choices[parts[0]] != nil else {
            return Self.encode(["error": "dev-approval needs <list|allow|allow-once|deny>:<claude session id>"])
        }
        let session = parts[1]
        var answered: Bool?
        var given: String?
        if let choice = choices[parts[0]] {
            answered = false
            if let oldest = approvals.pending(in: session).first, approvals.answer(oldest.id, with: choice, from: "the dev hook") {
                answered = true
                given = choice.rawValue
                let shell = shell
                DispatchQueue.main.async { MainActor.assumeIsolated { shell.refreshStatusIcon() } }
            }
        }
        return Self.encode(DevApprovalAnswer(answered: answered, choice: given, pending: approvals.pending(in: session).map(ApprovalWiring.devStatus),
                                             allowed: approvals.allowedCount(in: session)))
    }

    /// Ends a session's pending handoff as the window's Hand Back or Couldn't Do It would, or reads it (ofs-ml8.6).
    private func endHandoff(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard let handBack else { return Self.encode(["error": "this app has no handoffs"]) }
        guard let answer = handBack.answer(argument) else {
            return Self.encode(["error": "dev-handback needs <handed-back|couldnt|status>:<claude session id>"])
        }
        return Self.encode(answer)
    }

    /// Counts the menubar icon as hidden for a reopen, or follows the app's own reading again, or reads the switch
    /// (ofs-wfs). The switch lives on the main actor, so the listener's queue waits for it; the change is logged there.
    private func setStatusItem(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        // `status` reads only; a mode sets it.
        let mode = StatusItemDevSwitch.Mode(rawValue: argument)
        guard mode != nil || argument == "status" else { return Self.encode(["error": "dev-status-item takes hidden, auto or status"]) }
        let answer = DispatchQueue.main.sync {
            MainActor.assumeIsolated { [shell] in
                let changed = mode.map { shell.setStatusItemDevSwitch($0) }
                return AppStatusBuilder.statusItemStatus(of: shell, changed: changed)
            }
        }
        return Self.encode(answer)
    }

    /// Turns the notifications of the waits on the person off for a test run, or back on, or reads them (ofs-ml8.5). The
    /// e2e runner and the gate send `off` at the start of a run and after the app restarts, and stop before any case that
    /// can reach a wait unless the answer's `posting` is `off_for_tests`. The notifier lives on the main actor, so the
    /// listener's queue waits for it; the change is logged there.
    private func setNotifications(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard ["off", "on", "status"].contains(argument) else { return Self.encode(["error": "dev-notifications takes off, on or status"]) }
        let answer = DispatchQueue.main.sync {
            MainActor.assumeIsolated { [shell] in
                let changed = argument == "status" ? nil : shell.notifications.setOptedOutForTests(argument == "off")
                return NotificationWiring.status(of: shell.notifications.snapshot(), changed: changed)
            }
        }
        return Self.encode(answer)
    }

    /// Rehearses a click on the notification `id` (ofs-ml8.5): what a click does, the menu at the session inside the
    /// person's span, decided without opening anything or holding the span.
    private func clickNotification(_ id: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard !id.isEmpty else { return Self.encode(["error": "dev-notification-click needs a notification id"]) }
        let answer = DispatchQueue.main.sync {
            MainActor.assumeIsolated { [shell] in
                shell.notifications.click(id: id, rehearsal: true).map { DevNotificationClickAnswer(clicked: true, click: NotificationWiring.clickStatus($0)) }
                    ?? DevNotificationClickAnswer(clicked: false, reason: "no wait on the person has that notification id")
            }
        }
        return Self.encode(answer)
    }

    /// Rehearses an action in the Options of notification `id` (ofs-ab4). `argument` is
    /// `<show-in-menu|allow|allow-once|deny>:<rehearse|answer>:<id>`. Show in Menu is rehearsed as a click; an answer is
    /// decided as the person's would be and answers nothing, and with `answer` the question is then answered through the
    /// dev approval path (`PersonApprovals.answer` from the dev hook, as `dev-approval` answers), never inside a person span.
    private func notificationAction(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        let usage = "dev-notification-action needs <show-in-menu|allow|allow-once|deny>:<rehearse|answer>:<notification id>"
        let parts = argument.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        let choices: [String: SessionApprovalRow.Choice] = ["allow": .allowForSession, "allow-once": .allowOnce, "deny": .deny]
        guard parts.count == 3, !parts[2].isEmpty, ["rehearse", "answer"].contains(parts[1]),
              parts[0] == "show-in-menu" ? parts[1] == "rehearse" : choices[parts[0]] != nil else { return Self.encode(["error": usage]) }
        let (action, id, answering) = (parts[0], parts[2], parts[1] == "answer")
        let missing = DevNotificationClickAnswer(clicked: false, reason: "no wait on the person has that notification id")
        guard let choice = choices[action] else {
            let answer = DispatchQueue.main.sync {
                MainActor.assumeIsolated { [shell] in
                    shell.notifications.click(id: id, rehearsal: true, response: .showInMenu)
                        .map { DevNotificationClickAnswer(clicked: true, click: NotificationWiring.clickStatus($0)) }
                }
            }
            return Self.encode(answer ?? missing)
        }
        guard let rehearsed = DispatchQueue.main.sync(execute: {
            MainActor.assumeIsolated { [shell] in shell.notifications.answer(id: id, choice: choice, rehearsal: true) }
        }) else { return Self.encode(missing) }
        var answered: Bool?
        if answering {
            answered = false
            if rehearsed.reason == nil, let approvalID = rehearsed.approvalID, let approvals,
               approvals.answer(approvalID, with: ApprovalWiring.approvalChoice(choice), from: "the dev hook") {
                answered = true
                let shell = shell
                // `status --json` then agrees with this reply: its last answer says the question was answered.
                DispatchQueue.main.sync { MainActor.assumeIsolated { shell.notifications.recordDevAnswered(id: id) } }
                DispatchQueue.main.async { MainActor.assumeIsolated { shell.refreshStatusIcon() } }
            }
        }
        return Self.encode(DevNotificationClickAnswer(clicked: true, answer: NotificationWiring.answerStatus(rehearsed, answered: answered)))
    }

    /// The SDK core's self-test inside this process (about 0.2 s: it loads the 13 MB core). It runs on the listener's
    /// queue, which waits for it as for the other synchronous hooks.
    private func opbridgeSelfTest() -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        return credentials.selfTest()
    }

    /// Switches the app's credential provider (ofs-57v.3): the e2e runner's `--provider fixture` selects the fixture
    /// provider at the start of a run and `1password` again at the end. It takes the build's providers' names and
    /// `fixture`; `fixture` in a build without it says so, so a run against the formula's build fails with the reason
    /// instead of reaching 1Password.
    private func selectCredentialProvider(_ name: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        let known = Self.knownCredentialProviders(available: credentials.available)
        guard known.contains(name) else {
            return Self.encode(["error": "dev-credential-provider takes one of \(known.joined(separator: ", "))"])
        }
        let previous: String
        do throws(CredentialSelectionError) {
            previous = try credentials.select(name)
        } catch {
            if name == DevCredentialProviders.fixtureName {
                return Self.encode(["error": Self.noFixtureProvider])
            }
            return Self.encode(["error": "\(error)"])
        }
        let status = credentials.status()
        return Self.encode(DevCredentialProviderAnswer(
            provider: status?.provider ?? name, previous: previous, state: status?.state ?? "unknown", detail: status?.detail,
            available: credentials.available))
    }

    /// `dev-credentials-probe` waits on the password manager (an approval prompt can take 60 s for the item list and
    /// again for the read), so the connection answers it from a task, off the listener's queue.
    func answerLater(command: String) -> (@Sendable () async -> String)? {
        guard command.hasPrefix(Self.credentialsProbePrefix) else { return nil }
        return probeCredentials(String(command.dropFirst(Self.credentialsProbePrefix.count)))
    }

    /// Asks the selected provider for one origin's items (`CredentialProbe`). Refusals are decided here, at once; only
    /// the provider's calls run later.
    private func probeCredentials(_ argument: String) -> @Sendable () async -> String {
        guard hooksAreEnabled() else { return { Self.encode(["error": "dev hooks are disabled in this build"]) } }
        guard let provider = credentials.provider else { return { Self.encode(["error": "this app has no credential provider"]) } }
        guard let request = try? JSONDecoder().decode(CredentialProbe.Request.self, from: Data(argument.utf8)),
              let origin = CredentialProbe.origin(of: request.origin) else {
            return { Self.encode(["error": "dev-credentials-probe needs {\"origin\": \"https://<host>\", \"resolve\": false}"]) }
        }
        let resolve = request.resolve ?? false
        return {
            let answer = await CredentialProbe(provider: provider).run(origin: origin, resolve: resolve)
            let unanswered = answer.accountsUnanswered?.map { "account \($0.position) (\($0.errorKind))" }.joined(separator: ", ") ?? "none"
            HostLog.credentials.notice("credentials probe through the dev hook: \(answer.candidates ?? -1, privacy: .public) candidates in \(answer.candidatesMs ?? -1, privacy: .public) ms, resolved \(answer.resolved.map(String.init) ?? "not asked", privacy: .public), error \(answer.errorKind ?? "none", privacy: .public), accounts without an answer \(unanswered, privacy: .public)")
            return Self.encode(answer)
        }
    }

    /// What `dev-credential-provider=fixture` answers in a build without the fixture provider.
    static let noFixtureProvider = "this build has no fixture provider: only dev builds carry it (scripts/swiftpm.zsh build enables the DevFixtureProvider trait; the Homebrew formula's build does not)"

    /// The names the hook takes: the build's providers (1Password's first), and the fixture provider's even in a build
    /// without it, so asking for it gets the reason.
    static func knownCredentialProviders(available: [String]) -> [String] {
        available.contains(DevCredentialProviders.fixtureName) ? available : available + [DevCredentialProviders.fixtureName]
    }

    /// `auto` hands the icon back to the registry; any other value must name a state.
    private func forceIconState(_ name: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        let forced = StatusIconState(rawValue: name)
        guard forced != nil || name == "auto" else {
            return Self.encode(["error": "unknown icon state \(name); use one of \(StatusIconState.allCases.map(\.rawValue).joined(separator: ", ")) or auto"])
        }
        let state = DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                shell.overrideIconState(forced)
                return shell.iconAssessment().state.rawValue
            }
        }
        return Self.encode(["icon_state": state])
    }

    /// The gate runs on the main actor, so the listener's queue waits for it, as for the counters.
    private func gateHook(_ body: @escaping @MainActor (DevGateHook) -> String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { body(Self.gate) } }
    }

    /// Quits through the same path as the menubar item (goodbye to the helpers, then exit), without
    /// AppleScript, which would raise an Automation prompt. The termination starts 100 ms after
    /// this answer is returned, so the reply leaves first: with no helper to tell and no store to
    /// write the quit takes about a millisecond, and an immediate one beat the reply (the caller
    /// saw "Peer Forbidden", in the cookie-quit check).
    private func quit() -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        Wait.onMainQueue(after: .milliseconds(100)) { NSApp.terminate(nil) }
        return Self.encode(["quitting": true])
    }

    /// Sends this process the quit Apple Event of a logout, restart or shutdown, 100 ms after the
    /// answer for the same reason as `dev-quit`. `argument` is a `QuitReason` name (`logout`,
    /// `really-logout`, `restart`, `shutdown`, `restart-dialog`, `shutdown-dialog`, `quit-all`) or
    /// `none`, then optionally `:parameter` (carry the reason as a parameter rather than an
    /// attribute) and `:run-loop` (send from a run-loop block rather than a main-queue block).
    ///
    /// The Apple Event Manager hands an event a process sends itself to AppKit's quit handler inside
    /// the send (measured: the terminate log says "delivered inside the dev hook's send"), so where
    /// the send runs decides what the logout quit's wait can use. From a main-queue block the main
    /// queue cannot drain during the wait, the hardest case; from a run-loop block it can, as when
    /// AppKit dispatches loginwindow's event from its event loop. A failed send is logged: the
    /// answer has already gone.
    private func quit(reason argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard let request = DevQuitReason(argument) else {
            let names = (QuitReason.known.map(\.name) + ["none"]).joined(separator: ", ")
            return Self.encode(["error": "dev-quit-reason needs one of \(names), then optionally :parameter and :run-loop"])
        }
        let send: @Sendable @MainActor () -> Void = {
            let event = QuitEventSender.quitEvent(reason: request.reason, placement: request.placement)
            HostLog.host.info("dev-quit-reason: sending this process a quit event with reason \(request.reason?.description ?? "none", privacy: .public) as \(request.placement.rawValue, privacy: .public) from a \(request.context.rawValue, privacy: .public) block")
            do {
                try QuitEventSender.send(event)
                HostLog.host.info("dev-quit-reason: sent")
            } catch {
                HostLog.host.error("dev-quit-reason: the send failed: \(String(describing: error), privacy: .public)")
            }
        }
        Wait.onMainQueue(after: .milliseconds(100)) {
            switch request.context {
            case .mainQueue: send()
            case .runLoop: MainRunLoopWait.perform(send)
            }
        }
        let reason = request.reason.map { QuitReason.fourCharacters($0.code) } ?? "none"
        return Self.encode(DevQuitAnswer(quitting: true, reason: reason, from: request.context.rawValue))
    }

    /// `argument` is `<live|hidden>:<claude session id>`. The switch is async, so the listener's
    /// queue waits for it; the engine hops to the main actor itself.
    private func setHosting(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let mode = HostingMode(rawValue: parts[0]), !parts[1].isEmpty else {
            return Self.encode(["error": "dev-hosting needs <live|hidden>:<claude session id>"])
        }
        let switchHosting = switchHosting
        return waitForHook("the hosting switch") {
            let reports = try await switchHosting(mode, parts[1])
            return Self.encode(DevHostingAnswer(hosting: mode.rawValue, switches: reports))
        }
    }

    /// `argument` is `<tier 1 s>[,<tier 2 s>[,<tier 3 s>]]|default|status|unload|cap=<sessions>|cap=default:<claude session id>`
    /// (ofs-3jg.4, ofs-3jg.8, ofs-3jg.10). The answer is the session's idle state with ISO 8601 dates, as `status --json` gives it.
    private func setIdle(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[1].isEmpty, let request = IdleDevRequest(parts[0]) else {
            return Self.encode(["error": "dev-idle needs <tier 1 seconds>[,<tier 2 seconds>[,<tier 3 seconds>]], default, "
                + "status, unload, cap=<1 to 100 sessions> or cap=default, then :<claude session id>; each at most a day, the tiers in order"])
        }
        let idle = sessionHooks.idle
        return waitForHook("the idle setting") {
            StatusJSON.string(from: DevIdleAnswer(idle: try await idle(request, parts[1])))
        }
    }

    /// `argument` is `<store uuid>:<claude session id>`.
    private func useStore(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let store = UUID(uuidString: parts[0]), !parts[1].isEmpty else {
            return Self.encode(["error": "dev-store needs <store uuid>:<claude session id>"])
        }
        let useStore = sessionHooks.useStore
        return waitForHook("the store switch") {
            try await useStore(store, parts[1])
            return Self.encode(["store": store.uuidString])
        }
    }

    private func endSession(_ claudeSessionID: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard !claudeSessionID.isEmpty else { return Self.encode(["error": "dev-end-session needs a claude session id"]) }
        let endSession = sessionHooks.endSession
        return waitForHook("ending the session") {
            try await endSession(claudeSessionID)
            return Self.encode(["ended": true])
        }
    }

    /// Lists or answers the offer of a moved folder's saved logins for a session's profile (ofs-bkw), as the person's Carry
    /// Over or Not Now would: `<list|carry|decline>:[<candidate profile>]:<claude session id>`. The candidate may be left out
    /// when the offer has one. The answer names folders by their last component only. It holds no person span: no window
    /// opens, and a span would file the app's last activation as the person's.
    private func answerLoginOffer(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard let request = DevLoginOfferRequest(argument) else {
            return Self.encode(["error": "dev-login-offer needs <list|carry|decline>:[<candidate profile>]:<claude session id>"])
        }
        let hooks = sessionHooks
        let offer = hooks.loginOffer(request.claudeSessionID)
        let listing = offer.map { CarryOverWiring.rows($0).map { SavedLoginsOfferStatus(folder: $0.folderName, profile: $0.candidateProfile) } } ?? []
        guard let choice = request.choice else { return Self.encode(DevLoginOfferAnswer(offers: listing)) }
        let rows = offer.map(CarryOverWiring.rows) ?? []
        let candidates = request.candidate.map { name in rows.filter { $0.candidateProfile == name } } ?? rows
        guard candidates.count == 1, let row = candidates.first else {
            let reason = rows.isEmpty ? "no offer is pending for this session's profile"
                : candidates.isEmpty ? "the offer names no such folder profile" : "the offer has \(rows.count) folders: name one by its profile"
            return Self.encode(DevLoginOfferAnswer(offers: listing, answered: false, outcome: "gone", reason: reason))
        }
        return waitForHook("the offer's answer") {
            let outcome = await hooks.answerLoginOffer(row, choice)
            let after = hooks.loginOffer(request.claudeSessionID).map {
                CarryOverWiring.rows($0).map { SavedLoginsOfferStatus(folder: $0.folderName, profile: $0.candidateProfile) }
            } ?? []
            return Self.encode(DevLoginOfferAnswer(
                offers: after, answered: outcome.kind == .carried || outcome.kind == .declined, outcome: outcome.kind.rawValue,
                reason: outcome.reason, closedBrowsers: outcome.kind == .carried ? outcome.closedBrowsers : nil))
        }
    }

    /// The identifier goes back in the answer, never to the log, so the e2e case can delete the store after its quit.
    private func forgetProfileStore(_ claudeSessionID: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard !claudeSessionID.isEmpty else { return Self.encode(["error": "dev-forget-profile-store needs a claude session id"]) }
        let forget = sessionHooks.forgetProfileStore
        return waitForHook("forgetting the profile's store") {
            let store = try await forget(claudeSessionID)
            return Self.encode(ForgottenStore(forgot: store != nil, store: store?.uuidString))
        }
    }

    /// The answer to `dev-forget-profile-store`; `store` is left out when there was none.
    private struct ForgottenStore: Encodable {
        let forgot: Bool
        let store: String?
    }

    /// `argument` is `{"session": "<claude session id>", "route": "auto|spi|nsevent|script", "missing": ["<symbol>", ...],
    /// "faults": ["whole-text-key-press"]}` (`missing` and `faults` optional): the session's actions take that route alone,
    /// with those interaction symbols treated as missing (ofs-5uz.3) and those faults injected (`InputFault`, ofs-57v.10).
    /// `auto` with no symbols and no faults clears the pin.
    private func pinInputRoute(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        guard let request = DevInputRouteRequest(argument) else {
            let faults = InputFault.allCases.map(\.rawValue).joined(separator: "|")
            return Self.encode(["error": "dev-input-route needs {\"session\": \"<claude session id>\", \"route\": \"auto|spi|nsevent|script\", \"missing\": [\"<symbol>\"], \"faults\": [\"\(faults)\"]}"])
        }
        let pinInputRoute = sessionHooks.pinInputRoute
        return waitForHook("the input route pin") {
            let now = try await pinInputRoute(request.pin, request.claudeSessionID)
            let faults = request.pin.faults.map(\.rawValue)
            return Self.encode(DevInputRouteAnswer(route: request.pin.route?.rawValue ?? "auto", missing: request.pin.missing,
                                                   faults: faults.isEmpty ? nil : faults, applied: now ? "now" : "at browser creation"))
        }
    }

    /// `argument` is the names, separated by commas (each an entry `SPIDisableList` accepts). Applies them to the running
    /// process only; a name that matches no header symbol is an error and nothing changes.
    private func disableSPI(_ argument: String) -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        let names = argument.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !names.isEmpty, names.allSatisfy({ !$0.isEmpty }) else {
            return Self.encode(["error": "dev-spi-disable needs one or more symbol names separated by commas"])
        }
        let outcome = disableSPI(names)
        guard outcome.unmatched.isEmpty else {
            return Self.encode(["error": "dev-spi-disable: no header symbol matches \(outcome.unmatched.joined(separator: ", ")); nothing was changed"])
        }
        return Self.encode(DevSPIDisableAnswer(entries: outcome.entries, unusable: outcome.unusable))
    }

    /// Runs an async hook while the listener's queue waits for its answer; the engine and the
    /// registry hop to their own actors. A thrown error becomes `{"error": ...}`.
    private func waitForHook(_ name: String, _ body: @escaping @Sendable () async throws -> String) -> String {
        let outcome = HookOutcome()
        Task {
            do {
                outcome.finish(try await body())
            } catch {
                outcome.finish(Self.encode(["error": "\(error)"]))
            }
        }
        return outcome.wait() ?? Self.encode(["error": "\(name) did not finish in time"])
    }

    private func forceActivation() -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            }
        }
        return Self.encode(["posted": true])
    }

    /// One inaudible request to the sound server (`SilentSystemSound`). A failure plays nothing.
    private func silentSound() -> String {
        guard hooksAreEnabled() else { return Self.encode(["error": "dev hooks are disabled in this build"]) }
        do {
            let sound = try playSilentSound()
            return #"{"played":true,"sound_id":\#(sound)}"#
        } catch {
            return Self.encode(["error": "\(error)"])
        }
    }

    private static func encode(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// What `dev-quit-reason=` asks for: a reason (or none), where the event carries it, and where
/// the send runs.
struct DevQuitReason: Equatable {
    /// Where the dev hook sends the event from.
    enum Context: String, Equatable {
        case mainQueue = "main-queue"
        case runLoop = "run-loop"
    }

    var reason: QuitReason?
    var placement: QuitEventFacts.Placement
    var context: Context

    init(reason: QuitReason?, placement: QuitEventFacts.Placement = .attribute, context: Context = .mainQueue) {
        self.reason = reason
        self.placement = placement
        self.context = context
    }

    /// `<reason|none>[:parameter][:run-loop]`, each option at most once; `none` has no placement.
    init?(_ argument: String) {
        let parts = argument.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let options = Array(parts.dropFirst())
        let allowed: Set<String> = [QuitEventFacts.Placement.parameter.rawValue, Context.runLoop.rawValue]
        guard let name = parts.first, Set(options).count == options.count, options.allSatisfy(allowed.contains) else { return nil }
        let placement: QuitEventFacts.Placement = options.contains(QuitEventFacts.Placement.parameter.rawValue) ? .parameter : .attribute
        let context: Context = options.contains(Context.runLoop.rawValue) ? .runLoop : .mainQueue
        if name == "none" {
            guard placement == .attribute else { return nil }
            self.init(reason: nil, context: context)
        } else if let known = QuitReason(name: name) {
            self.init(reason: known, placement: placement, context: context)
        } else {
            return nil
        }
    }
}

/// What `dev-input-route=` carries (ofs-5uz.3): a Claude session and the pin for its input route.
struct DevInputRouteRequest: Equatable {
    /// The routes a pin may name: the router's drivers, or `auto` for the automatic order.
    static let routes: [String: ActionRoute?] = ["auto": nil, "spi": .spi, "nsevent": .nsevent, "script": .script]

    var claudeSessionID: String
    var pin: InputRoutePin

    /// Nil for anything but a JSON object with a non-empty session, a known route, an optional list of symbols (each
    /// non-empty, with no comma) and an optional list of fault names (`InputFault`'s raw values, ofs-57v.10).
    init?(_ json: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let session = object["session"] as? String, !session.isEmpty,
              let name = object["route"] as? String, let route = Self.routes[name] else { return nil }
        let missing: [String]
        switch object["missing"] {
        case nil, is NSNull: missing = []
        case let list as [String] where list.allSatisfy({ !$0.isEmpty && !$0.contains(",") }): missing = list
        default: return nil
        }
        let faults: [InputFault]
        switch object["faults"] {
        case nil, is NSNull: faults = []
        case let list as [String]:
            let known = list.compactMap(InputFault.init(rawValue:))
            guard known.count == list.count else { return nil }
            faults = known
        default: return nil
        }
        claudeSessionID = session
        pin = InputRoutePin(route: route, missing: missing, faults: faults)
    }
}

/// What `dev-idle=` answers (ofs-3jg.4).
private struct DevIdleAnswer: Encodable {
    var idle: SessionIdleStatus
}

/// What `dev-hosting=` answers (ofs-3jg.3).
private struct DevHostingAnswer: Encodable {
    var hosting: String
    var switches: [HostingSwitchReport]
}

private struct DevSPIDisableAnswer: Encodable {
    var entries: [String]
    var unusable: [String]
}

private struct DevInputRouteAnswer: Encodable {
    var route: String
    var missing: [String]
    /// The faults the pin injects (ofs-57v.10); left out when it names none.
    var faults: [String]?
    var applied: String
}

/// What `dev-credential-provider=` answers (ofs-57v.3): the provider now selected, the one it replaced, its state and
/// the providers this build carries. `detail` is left out when the state has none.
private struct DevCredentialProviderAnswer: Encodable {
    var provider: String
    var previous: String
    var state: String
    var detail: String?
    var available: [String]
}

private struct DevQuitAnswer: Encodable {
    var quitting: Bool
    var reason: String
    var from: String
}

enum HostingSwitchError: Error, CustomStringConvertible {
    case unavailable
    var description: String { "this app has no session registry to switch" }
}

/// The answer of an async hook, handed back to the listener queue that waits for it.
private final class HookOutcome: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var answer: String?

    func finish(_ json: String) {
        answer = json
        done.signal()
    }

    func wait(seconds: Double = 30) -> String? {
        done.wait(timeout: .now() + seconds) == .success ? answer : nil
    }
}
