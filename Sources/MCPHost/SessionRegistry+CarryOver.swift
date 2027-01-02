import Foundation
import MCPTools
import OffstageEngine

/// The person's answer to an offer of a moved folder's saved logins (ofs-bkw), on its notification or in Settings (ofs-507).
public enum SavedLoginsOfferChoice: String, Sendable, Equatable, CaseIterable {
    /// The new folder's profile takes over the old folder's store.
    case carryOver = "carry_over"
    /// The new folder's profile stays as it is, and the pair is never offered again.
    case notNow = "not_now"
}

/// What an answer to an offer did (ofs-bkw). The reason has no path or identifier in it.
public struct SavedLoginsOfferOutcome: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// The new folder's profile now maps to the old folder's store, and the old folder's entry is gone.
        case carried
        /// The pair is declined: never offered again (`reason` says when only until the app quits).
        case declined
        /// There was no such offer or candidate, or the candidate no longer is one (its folder is back, or its entry
        /// changed); nothing changed.
        case gone
        /// The store map could not be written; nothing changed and the offer stays.
        case failed
    }

    public var kind: Kind
    /// The browsers closed because they were open on a store that moved or was replaced.
    public var closedBrowsers: Int
    public var reason: String?

    public init(kind: Kind, closedBrowsers: Int = 0, reason: String? = nil) {
        self.kind = kind
        self.closedBrowsers = closedBrowsers
        self.reason = reason
    }
}

extension AttachmentLedger {
    /// Closes the browsers named (Claude session id to engine session) whose record still holds that engine session: their
    /// store moved to another identity or was replaced (ofs-bkw). The records drop the browser and their tabs, the next
    /// reply says so once, and the switches name the engine sessions for the registry to unload.
    func closeBrowsersAfterCarryOver(_ targets: [String: SessionID]) -> [ProfileSwitch] {
        guard !targets.isEmpty else { return [] }
        let closed = state.withLock { state -> [ProfileSwitch] in
            var closed: [ProfileSwitch] = []
            for (claudeSessionID, session) in targets.sorted(by: { $0.key < $1.key }) {
                guard var record = state.sessions[claudeSessionID], record.engineSessionID == session else { continue }
                let name = record.profile ?? ""
                let switched = ProfileSwitch(claudeSessionID: claudeSessionID, engineSession: session, from: name, to: name,
                                             tabCount: record.tabs.count)
                record.engineSessionID = nil
                record.tabs = []
                record.currentTab = nil
                record.isPersistent = false
                record.idleUnload = nil
                record.notices.append(SessionRecord.carryOverNotice(tabCount: switched.tabCount))
                state.sessions[claudeSessionID] = record
                closed.append(switched)
            }
            return closed
        }
        changes.fire()
        return closed
    }
}

extension AttachmentLedger.SessionRecord {
    /// What a session whose browser an answer closed is told once (ofs-bkw): Offstage's own words, with no folder or store.
    static func carryOverNotice(tabCount: Int) -> String {
        let tabs = tabCount == 1 ? "Its 1 tab is gone" : "Its \(tabCount) tabs are gone"
        return "saved logins: the person using this Mac changed which saved logins this session's profile uses, in Offstage's "
            + "Settings, so Offstage closed this session's browser. \(tabs); the next call that needs a page opens a new browser."
    }
}

/// Offers of a moved folder's saved logins at the registry (ofs-bkw): the agent hears only that an offer waits in Offstage's
/// Settings, and the person's answer, a person action on the offer's notification or in Settings (ofs-507), carries the
/// store over or declines it.
extension SessionRegistry {
    /// What a session on a profile with a pending offer is told once: that it waits in Offstage's Settings, nothing more.
    public static let savedLoginsOfferNotice = "saved logins: an offer about this profile's saved logins is waiting for the "
        + "person using this Mac in Offstage's Settings, under Profiles; only they can answer it there."

    /// Every pending offer, by no order (the offers' notifications and Settings' Profiles pane read them, ofs-507).
    public nonisolated func savedLoginsOffers() -> [SavedLoginsOffer] {
        ledger.carryOver.map { Array($0.offers().values) } ?? []
    }

    /// The pending offer for the session's profile, if any (the dev hook reads it).
    public nonisolated func savedLoginsOffer(ofClaudeSession claudeSessionID: String) -> SavedLoginsOffer? {
        guard let storeKey = ledger.record(for: claudeSessionID)?.profileChoice?.resolution.profile?.identity.storeKey else {
            return nil
        }
        return ledger.carryOver?.offer(for: storeKey)
    }

    /// The line the session's next reply carries the first time its profile has a pending offer; a test session's replies
    /// carry none.
    nonisolated func savedLoginsOfferNotices(for claudeSessionID: String) -> [String] {
        guard let carryOver = ledger.carryOver, let record = ledger.record(for: claudeSessionID),
              record.profileChoice?.request.testEphemeral != true,
              let storeKey = record.profileChoice?.resolution.profile?.identity.storeKey,
              carryOver.tell(claudeSessionID, about: storeKey) else { return [] }
        return [Self.savedLoginsOfferNotice]
    }

    /// Answers the offer for the profile identity `storeKey` about the candidate named `profile` (its old folder's profile
    /// name), as the person's Carry Over or Not Now on the offer's notification or in Settings.
    ///
    /// - Carry Over checks the candidate again (its folder is still gone, and its identity still maps to the offered store),
    ///   then, in one write of `profile-stores.json`, points `storeKey` at the old store and removes the old identity's
    ///   entry; no cookie is copied. A store the new profile's first browser had made is marked released in the record, so
    ///   the launch's sweep may move it later. Every browser open on the store that moved or the one replaced (sessions on
    ///   either identity, not on a dev store, on a persistent store; a browser being created is waited for) is closed, and
    ///   its session's next reply says so once; the next browser on the new profile opens on the carried store. The offer
    ///   goes, and the candidate leaves any other offer.
    /// - Not Now remembers the pair, so it is never offered again, and takes the candidate out of the offer. The new
    ///   profile is left as it is.
    public func answerSavedLoginsOffer(_ choice: SavedLoginsOfferChoice, storeKey: String, candidate profile: String) async
        -> SavedLoginsOfferOutcome
    {
        guard let carryOver = ledger.carryOver else {
            return SavedLoginsOfferOutcome(kind: .gone, reason: "Offstage makes no such offers in this process")
        }
        guard let offer = carryOver.offer(for: storeKey), offer.candidates.contains(where: { $0.profile == profile }) else {
            return SavedLoginsOfferOutcome(kind: .gone, reason: "no offer for this profile names that folder's logins")
        }
        guard let candidate = carryOver.currentCandidate(profile, of: storeKey) else {
            ledger.changes.fire()
            carryOver.log("saved logins: the offer of profile \(profile)'s logins to profile \(offer.profile) is withdrawn: "
                + "its folder is back, or its entry changed")
            return SavedLoginsOfferOutcome(kind: .gone, reason: "that folder is back, or its saved logins changed, so the offer was withdrawn")
        }
        switch choice {
        case .notNow:
            let failure = carryOver.decline(candidate, for: storeKey)
            ledger.changes.fire()
            let kept = failure.map { ", kept until Offstage quits because \($0)" } ?? ""
            carryOver.log("saved logins: the person declined carrying profile \(candidate.profile)'s logins over to profile "
                + "\(offer.profile)\(kept)")
            return SavedLoginsOfferOutcome(kind: .declined, reason: failure)
        case .carryOver:
            return await carry(candidate, to: offer, using: carryOver)
        }
    }

    private func carry(_ candidate: SavedLoginsOffer.Candidate, to offer: SavedLoginsOffer,
                       using carryOver: SavedLoginsCarryOver) async -> SavedLoginsOfferOutcome {
        let stores = carryOver.stores
        let replaced = stores.existingStoreID(for: offer.storeKey)
        do {
            try stores.update([offer.storeKey: candidate.store, candidate.storeKey: nil])
        } catch {
            carryOver.log("saved logins: profile \(candidate.profile)'s logins could not be carried over to profile \(offer.profile): \(error)")
            return SavedLoginsOfferOutcome(kind: .failed, reason: String(describing: error))
        }
        if let replaced, replaced != candidate.store { storage.noteReleased(replaced) }
        carryOver.carried(candidate, to: offer.storeKey)

        // The browsers that opened before the write are on the store that moved or the one replaced. A creation started
        // after it reads the new entry, so only those in flight now are waited for.
        let identities: Set<String> = [offer.storeKey, candidate.storeKey]
        var targets: [String: SessionID] = [:]
        var inFlight: [String] = []
        for record in ledger.snapshot().sessions {
            guard let key = record.profileChoice?.resolution.profile?.identity.storeKey, identities.contains(key),
                  devStores[record.claudeSessionID] == nil else { continue }
            if creations[record.claudeSessionID] != nil {
                inFlight.append(record.claudeSessionID)
            } else if let session = record.engineSessionID, record.isPersistent {
                targets[record.claudeSessionID] = session
            }
        }
        for claudeSessionID in inFlight {
            await awaitCreation(of: claudeSessionID)
            if let record = ledger.record(for: claudeSessionID), let session = record.engineSessionID, record.isPersistent {
                targets[claudeSessionID] = session
            }
        }
        let closed = ledger.closeBrowsersAfterCarryOver(targets)
        for switched in closed { await engine.endSession(switched.engineSession) }
        ledger.changes.fire()
        carryOver.log("saved logins: the person carried profile \(candidate.profile)'s logins over to profile \(offer.profile); "
            + "\(closed.count) browser(s) closed")
        return SavedLoginsOfferOutcome(kind: .carried, closedBrowsers: closed.count)
    }
}
