import Foundation
import HostShell
import MCPHost
import RelayWire

/// The app's side of the offers to carry a moved folder's saved logins over (ofs-bkw, ofs-507): the registry's pending
/// offers as the offer's notification and Settings' Profiles pane show them, and the person's answers back. The shell
/// imports no tool layer, so every crossing goes through here.
///
/// - An offer belongs to a profile, not a session: one row per candidate folder, whatever sessions are attached, in the
///   order of the new folders' identities.
/// - The status menu does not show it. One system notification announces each candidate (`PersonWait.loginOffer`), and
///   Settings shows it on the new folder's row until it is answered; nothing waits on the answer, and the agent works on
///   meanwhile (its reply says once that an offer waits in Offstage's Settings).
/// - An answer goes to `SessionRegistry.answerSavedLoginsOffer`; one for an offer that has gone changes nothing.
enum CarryOverWiring {
    /// One row per candidate of each offer, the offers in the order of their new folders' identities.
    static func rows(of offers: [SavedLoginsOffer]) -> [SessionLoginOfferRow] {
        offers.sorted { $0.storeKey < $1.storeKey }.flatMap(rows)
    }

    /// One row per candidate of an offer, with where the new folder is, which titles its row in Settings.
    static func rows(_ offer: SavedLoginsOffer) -> [SessionLoginOfferRow] {
        offer.candidates.map {
            SessionLoginOfferRow(storeKey: offer.storeKey, candidateProfile: $0.profile, folderName: $0.folderName,
                                 location: $0.location, newLocation: offer.location)
        }
    }

    static func offerChoice(_ choice: SessionLoginOfferRow.Choice) -> SavedLoginsOfferChoice {
        switch choice {
        case .carryOver: .carryOver
        case .notNow: .notNow
        }
    }

    /// Answers an offer as the person chose on its notification or in Settings.
    static func answer(_ offer: SessionLoginOfferRow, _ choice: SessionLoginOfferRow.Choice, registry: SessionRegistry) async
        -> SavedLoginsOfferOutcome
    {
        await registry.answerSavedLoginsOffer(offerChoice(choice), storeKey: offer.storeKey, candidate: offer.candidateProfile)
    }

    /// Answers in a task, after the person's span that chose it has ended (it opens no window and needs none), then
    /// refreshes the shell, so the notification is withdrawn and Settings drops the row.
    @MainActor
    static func answerLater(_ offer: SessionLoginOfferRow, _ choice: SessionLoginOfferRow.Choice, registry: SessionRegistry,
                            shell: HostShell?) {
        Task { @MainActor [weak shell] in
            _ = await answer(offer, choice, registry: registry)
            shell?.refreshStatusIcon()
        }
    }
}

/// What `dev-login-offer=` asks for (ofs-bkw): list, or the person's Carry Over or Not Now, for a session, about a candidate.
struct DevLoginOfferRequest: Equatable {
    var choice: SessionLoginOfferRow.Choice?
    var claudeSessionID: String
    var candidate: String?

    /// `<list|carry|decline>:<candidate profile, or nothing>:<claude session id>`, the session id last since it may hold a
    /// colon; nil for anything else.
    init?(_ argument: String) {
        let parts = argument.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts[2].isEmpty else { return nil }
        switch parts[0] {
        case "list": choice = nil
        case "carry": choice = .carryOver
        case "decline": choice = .notNow
        default: return nil
        }
        candidate = parts[1].isEmpty ? nil : parts[1]
        claudeSessionID = parts[2]
    }
}

/// The answer to `dev-login-offer=` (ofs-bkw): the offer's candidates (after the answer, for carry and decline), whether it
/// answered, the outcome and its reason, and the browsers a carry closed. Folder names and profile names only.
struct DevLoginOfferAnswer: Codable, Equatable, Sendable {
    var offers: [SavedLoginsOfferStatus]
    var answered: Bool?
    var outcome: String?
    var reason: String?
    var closedBrowsers: Int?

    init(offers: [SavedLoginsOfferStatus], answered: Bool? = nil, outcome: String? = nil, reason: String? = nil,
         closedBrowsers: Int? = nil) {
        self.offers = offers
        self.answered = answered
        self.outcome = outcome
        self.reason = reason
        self.closedBrowsers = closedBrowsers
    }

    private enum CodingKeys: String, CodingKey {
        case offers, answered, outcome, reason
        case closedBrowsers = "closed_browsers"
    }
}
