import Foundation
import HostShell
import MCPHost
import RelayWire

/// The app's side of the offers to carry a moved folder's saved logins over (ofs-bkw): the registry's pending offers as the
/// status menu shows them, and the person's answers back. The shell imports no tool layer, so every crossing goes
/// through here.
///
/// - An offer belongs to a profile, not a session, so it is shown once: under the first row of a session on that profile
///   in the menu's order (the order the sessions first attached), with one prompt per candidate folder and Carry Over and
///   Not Now under each.
/// - The row's badge and the icon do not change, and no system notification is posted: nothing waits on the answer, and
///   the agent works on meanwhile (its reply says once that an offer waits in the menu).
/// - An answer goes to `SessionRegistry.answerSavedLoginsOffer`; one for an offer that has gone changes nothing.
enum CarryOverWiring {
    /// The menu's offers by Claude session id: each profile's offer under its first session's row.
    static func rowsBySession(_ sessions: [HostSessionSummary]) -> [String: [SessionLoginOfferRow]] {
        var shown: Set<String> = []
        var rows: [String: [SessionLoginOfferRow]] = [:]
        for summary in sessions {
            guard let offer = summary.savedLoginsOffer, !offer.candidates.isEmpty, shown.insert(offer.storeKey).inserted else {
                continue
            }
            rows[summary.claudeSessionID] = self.rows(offer)
        }
        return rows
    }

    /// One row per candidate of an offer.
    static func rows(_ offer: SavedLoginsOffer) -> [SessionLoginOfferRow] {
        offer.candidates.map {
            SessionLoginOfferRow(storeKey: offer.storeKey, candidateProfile: $0.profile, folderName: $0.folderName,
                                 location: $0.location)
        }
    }

    static func offerChoice(_ choice: SessionLoginOfferRow.Choice) -> SavedLoginsOfferChoice {
        switch choice {
        case .carryOver: .carryOver
        case .notNow: .notNow
        }
    }

    /// Answers an offer as the person chose in the menu.
    static func answer(_ offer: SessionLoginOfferRow, _ choice: SessionLoginOfferRow.Choice, registry: SessionRegistry) async
        -> SavedLoginsOfferOutcome
    {
        await registry.answerSavedLoginsOffer(offerChoice(choice), storeKey: offer.storeKey, candidate: offer.candidateProfile)
    }

    /// The offers as `status --json` reports them in a menu row (`MenuSessionStatus.loginOffers`): the folder's last
    /// component, its profile's name and the answers, never where the folder was. Nil when there are none.
    static func status(of offers: [SessionLoginOfferRow]) -> [MenuLoginOfferStatus]? {
        guard !offers.isEmpty else { return nil }
        return offers.map {
            MenuLoginOfferStatus(folder: $0.folderName, profile: $0.candidateProfile,
                                 choices: SessionLoginOfferRow.Choice.allCases.map(\.title))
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
