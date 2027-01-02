import Foundation
import OffstageEngine

extension AttachmentLedger {
    /// One tab of a session as the registry last saw it. URL and title are recorded when the
    /// engine reports a change, so a snapshot never has to ask a page.
    struct TabRecord: Codable, Equatable, Sendable {
        var tab: TabID
        var url: URL?
        var title: String?
        /// The tab whose page opened this one (a popup); nil for tabs the agent opened, and for a popup
        /// recorded from the engine's list before its event arrived.
        var openedBy: TabID? = nil
        /// Whether the agent opened the tab: the session's first tab or one from `tabs new`, never a
        /// popup. Only these count toward the rule that a call must name its tab (ofs-5uz.28).
        var openedByAgent: Bool = false
        /// Set once idle tier 2 released the tab with a history state a secret may be in (`ReleasedTab.historyHoldsSecret`),
        /// and kept for the tab's life: a restored view's history is rebuilt from that state, so no later release may write
        /// it to disk, whatever the engine says then (ofs-3jg.8, `SessionRecordsFile`).
        var historyHoldsSecret: Bool = false
    }

    /// Everything Offstage knows about one Claude session: how it attaches, which browser session
    /// and tabs it owns, and how long it is kept after its helper goes away.
    struct SessionRecord: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable { case attached, detached }

        var claudeSessionID: String
        var projectDirectory: String?
        var currentDirectory: String
        var state: State
        var attachCount: Int
        var detachCount: Int
        var lastHelperPID: Int
        var firstAttachedAt: Date
        /// When the last helper went away; nil while attached or never detached. This is the
        /// `detachedAt` of the retention rule.
        var lastDetachedAt: Date?
        /// Calls served per tool name, across all attachments.
        var calls: [String: Int]
        /// The same calls split by the session's hosting mode when each started: tool, then mode
        /// (`hidden`, `live`, or `none` while the session has no browser yet).
        var callsByMode: [String: [String: Int]] = [:]
        /// The calls in `calls` that ran as a steps call's steps (ofs-5uz.10), per tool. Each steps call is in `calls`
        /// under `steps` as well, so the agent's own calls are `calls` less these.
        var callsInSteps: [String: Int] = [:]

        /// The name of the profile the session uses, chosen when its helper attached (ofs-5mq.1); nil when Offstage
        /// refused to choose one (`profileChoice` says why). Mirrors `profileChoice` for the readers.
        var profile: String?
        /// Whether the engine session keeps cookies on disk: on its profile's persistent store (ofs-5mq.2) or a dev store.
        /// False before it has a browser, and for a non-persistent one.
        var isPersistent: Bool
        /// The engine's session, created on first use and nil before.
        var engineSessionID: SessionID?
        /// Open tabs, oldest first.
        var tabs: [TabRecord]
        /// A detached session is ended after this moment. Set on detach; the agent (on the user's
        /// request) or the menubar can move it later, never earlier.
        var keepUntil: Date?
        /// The latest date a keep was extended to on request (`extendKeep`). `keepUntil` is never earlier, and a changed keep
        /// time (`reapplyRetention`) recomputes it from the detach time but never goes below this.
        var extendedUntil: Date? = nil
        /// The tab calls act on when they name none: the one last opened or selected through the
        /// tools. A popup a page opens never takes it over; the agent selects the popup. While more
        /// than one open tab was opened by the agent, a call that names no tab is refused instead
        /// (`requiresNamedTab`, ofs-5uz.28).
        var currentTab: TabID? = nil
        /// The name the agent gave the session (`navigate`'s `session_name`), already sanitized;
        /// nil until it sets one. Unique among the records ignoring case (`assignName`), kept
        /// while the session is detached, and gone with the record when the session ends.
        var sessionName: String? = nil
        /// What the last attach said about the profile and what came of it. Set at every attach, before any call.
        var profileChoice: ProfileChoice? = nil
        /// Offstage's own lines the session's next reply carries once (a browser closed because the profile changed).
        var notices: [String] = []
        /// The ids of the other sessions on its profile that the session's replies last told it about (ofs-5mq.17); nil
        /// until one was said. A change in who is on the profile is said again, in the next reply.
        var announcedPeers: [String]? = nil
        /// Set while the session is read-only (ofs-5uz.32). Kept across browsers: a browser created later (after an unload,
        /// or a profile change) starts read-only. Only the person's control clears it.
        var readOnly: AttachmentLedger.ReadOnlyRecord? = nil
        /// Whether the profile's read-only default has been applied (once per session, and again after a profile change),
        /// so a session the person turned read-only off for stays off.
        var readOnlyDefaultApplied = false
        /// Set when a profile change cleared `readOnlyDefaultApplied` after the default had been applied, so the default
        /// turning read-only on again says so in the next reply.
        var readOnlyDefaultReapplies = false
        /// Why the session keeps no saved logins (ofs-5mq.3); nil when it uses its profile's. The agent's opt-out is set
        /// before the browser opens and kept for the session's life; the profile's is set when a browser is created.
        var savedLoginsOff: SavedLoginsOff? = nil
        /// Set while idle tier 2 has released the session's views (ofs-3jg.8, `IdleUnloadRecords.swift`): what the restore
        /// needs, history included. Nil while its pages are loaded. `tabs` keeps listing every tab meanwhile.
        var idleUnload: AttachmentLedger.TierTwoPass? = nil
        /// The session's last tier 2 and its last restore (ofs-3jg.11), for `status`; the tier 2 without any history.
        var lastTierTwo: AttachmentLedger.TierTwoPass? = nil
        var lastRestore: AttachmentLedger.RestorePass? = nil
        /// Offstage's lines the session's next reply starts with, each once: the restore's note of what was lost.
        var leadingNotices: [String] = []
        /// Set while idle tier 3, Unload Now or a relaunch has left the session with no browser and no store object
        /// (ofs-3jg.10, ofs-3jg.19; `IdleStoreRecords.swift`): the next call makes a new browser on its profile's store and
        /// reopens the tabs `idleUnload` holds. Cleared when a browser is created.
        var storeReleased = false
        /// The session's last tier 3 (or Unload Now, or relaunch restore), for `status`.
        var lastTierThree: AttachmentLedger.TierThreePass? = nil
    }

    /// The profile part of a hello and the profile chosen from it.
    struct ProfileChoice: Codable, Equatable, Sendable {
        var request: ProfileRequest
        var resolution: ProfileResolution
    }

    /// A browser closed because its session attached again with another profile: the registry unloads
    /// `engineSession`, whose tabs the record has already dropped.
    struct ProfileSwitch: Equatable, Sendable {
        var claudeSessionID: String
        var engineSession: SessionID
        var from: String
        var to: String?
        var tabCount: Int
    }
}

extension AttachmentLedger.SessionRecord {
    /// Whether the session's browser keeps no logins and shares none: a test harness's session (`OFFSTAGE_TEST_EPHEMERAL=1`),
    /// or one that keeps no saved logins (ofs-5mq.3) and has no browser on its profile's store.
    var sharesNothing: Bool { profileChoice?.request.testEphemeral == true || (savedLoginsOff != nil && !isPersistent) }

    /// How many open tabs the agent opened (`TabRecord.openedByAgent`); popups are left out.
    var agentTabCount: Int { tabs.count(where: \.openedByAgent) }

    /// Whether a call must name its tab (ofs-5uz.28): subagents share the session and Offstage cannot tell
    /// them apart, so once the agent has more than one tab open, the current tab may be another agent's.
    var requiresNamedTab: Bool { agentTabCount > 1 }

    /// Records a tab the agent opened and makes it current. A tab already recorded (the engine's own
    /// list can win the race) is not added twice, but is marked as the agent's.
    mutating func addAgentTab(_ tab: TabID) {
        addTabIfMissing(AttachmentLedger.TabRecord(tab: tab, url: nil, title: nil))
        if let index = tabs.firstIndex(where: { $0.tab == tab }) { tabs[index].openedByAgent = true }
        currentTab = tab
    }

    /// Takes the profile chosen at an attach. A browser never changes profile: when the session has one on another
    /// profile (or the new choice was refused), the browser's state leaves the record, the next reply says so once,
    /// and the switch names the engine session for the registry to close. Without a browser the record just changes.
    /// Either way the new profile's defaults apply to the next browser (`takeNewProfileDefaults`).
    mutating func adopt(_ choice: AttachmentLedger.ProfileChoice) -> AttachmentLedger.ProfileSwitch? {
        let previous = profileChoice?.resolution.profile
        profileChoice = choice
        profile = choice.resolution.profile?.name
        guard let previous, previous.identity != choice.resolution.profile?.identity else { return nil }
        takeNewProfileDefaults()
        // Tabs idle tier 3 or a relaunch left with no browser were the old profile's too (`IdleStoreRecords.swift`).
        guard let session = engineSessionID else {
            dropStoreReleasedTabs(from: previous.name, to: choice)
            return nil
        }
        let closed = AttachmentLedger.ProfileSwitch(
            claudeSessionID: claudeSessionID, engineSession: session, from: previous.name,
            to: choice.resolution.profile?.name, tabCount: tabs.count)
        engineSessionID = nil
        tabs = []
        currentTab = nil
        isPersistent = false
        // The released tabs were the old browser's; nothing restores them now.
        idleUnload = nil
        notices.append(Self.switchNotice(closed, source: choice.resolution.source))
        return closed
    }

    /// After a profile change, with a browser closed for it or none (idle tier 3, Unload Now or a relaunch left the session
    /// without one): the new profile's read-only default applies to the next browser, and read-only already on stays on; the
    /// reply says so when the default turns it on again, also after two changes with no browser between them. That
    /// browser's store follows the new profile's saved-logins setting; the agent's own opt-out stays.
    mutating func takeNewProfileDefaults() {
        readOnlyDefaultReapplies = readOnlyDefaultReapplies || readOnlyDefaultApplied
        readOnlyDefaultApplied = false
        if savedLoginsOff != .agent { savedLoginsOff = nil }
    }

    static func switchNotice(_ closed: AttachmentLedger.ProfileSwitch, source: ProfileSource) -> String {
        let tabs = closed.tabCount == 1 ? "Its 1 tab is gone" : "Its \(closed.tabCount) tabs are gone"
        guard let to = closed.to else {
            return "profile: Offstage closed this session's browser on profile \"\(closed.from)\" because the session attached "
                + "again and no profile could be chosen for it. \(tabs)."
        }
        return "profile: Offstage closed this session's browser on profile \"\(closed.from)\" because the session attached again "
            + "with profile \"\(to)\" (from \(source.words)), and a browser never changes profile. \(tabs); the next call that "
            + "needs a page opens a new browser on \"\(to)\"."
    }
}
