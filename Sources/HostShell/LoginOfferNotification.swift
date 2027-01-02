import CryptoKit
import Foundation

// The notification of an offer of a moved folder's saved logins (ofs-507). When a session attaches on a folder profile
// whose folder looks moved, the registry offers the old folder's saved logins to it. The status menu does not show the
// offer: one system notification announces it, and Settings' Profiles pane shows it on the new folder's row until the
// person answers it there or on the notification.

extension PersonWait {
    /// The wait that announces `offer`: one notification per candidate folder, with no session (nothing waits on it). Its
    /// identifier is a digest of the new folder's identity and the old folder's profile, stable across launches, so an
    /// offer found again after a relaunch is known as posted (`AnnouncedNotifications`); no path can be read back from it.
    public static func loginOffer(_ offer: SessionLoginOfferRow) -> PersonWait {
        PersonWait(id: loginOfferID(offer), claudeSessionID: "", sessionTitle: offer.folderName, kind: .loginOffer, loginOffer: offer)
    }

    /// `offstage.login-offer.<16 hex digits>`.
    public static func loginOfferID(_ offer: SessionLoginOfferRow) -> String {
        let digest = SHA256.hash(data: Data("offstage login offer\n\(offer.storeKey)\n\(offer.candidateProfile)".utf8)) // l10n-ok: digest input
        return loginOfferIDPrefix + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// What every offer's identifier starts with, so a response to an offer's notification is known as one after the
    /// offer stopped waiting.
    public static let loginOfferIDPrefix = "offstage.login-offer."


    /// The offer's notification: the title names the old folder ("“shop-site” moved"), the body where it was and the
    /// question ("~/…/archive/shop-site is gone. Use its saved logins in this folder?"), with its category's Carry Over,
    /// Not Now and Open Settings. The old location is shortened (home as `~`, the middle folders elided).
    static func loginOfferNotification(id: String, offer: SessionLoginOfferRow, strings: NotificationStrings = NotificationStrings())
        -> PersonNotification {
        let name = PersonNotification.oneLine(offer.folderName, limit: PersonNotification.maximumItemTitleLength)
        let title = name.map { strings.offerTitle(folder: $0) } ?? strings.offerFallbackTitle
        let location = PersonNotification.oneLine(MenuText.shortPath(offer.location, home: nil, limit: loginOfferLocationLength),
                                                  limit: PersonNotification.maximumSiteLength)
        // The whole body is one string, with the old place or without it.
        let body = location.map { strings.offerBody(location: $0) } ?? strings.offerQuestion
        return PersonNotification(id: id, title: PersonNotification.title(title), body: body, claudeSessionID: "",
                                  categoryIdentifier: PersonWait.Kind.loginOffer.categoryIdentifier)
    }

    /// The question an offer's notification asks.
    public static var loginOfferQuestion: String { NotificationStrings().offerQuestion }
    /// The title when nothing visible is left of the old folder's name.
    public static var loginOfferFallbackTitle: String { NotificationStrings().offerFallbackTitle }
    /// The longest old location the body shows, in characters.
    static let loginOfferLocationLength = 48
}

/// The offers whose notification was posted (ofs-507), kept in the state folder (`announced-notifications.json`, 0600,
/// written atomically) so an offer found again after a relaunch is not announced again while it waits. Each is kept by
/// its wait's identifier, a digest (`PersonWait.loginOfferID`), never a path; the newest `limit` are kept. A file that
/// cannot be read counts as empty; one that cannot be written keeps the new entry until the app quits.
@MainActor
public final class AnnouncedNotifications {
    public static let fileName = "announced-notifications.json"
    /// The most identifiers kept.
    public static let limit = 256

    private struct File: Codable {
        var version = 1
        var announced: [String]
    }

    private let stateDirectory: StateDirectory?
    private let log: @MainActor (String) -> Void
    private var ids: [String]?

    public init(stateDirectory: StateDirectory?, log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.stateDirectory = stateDirectory
        self.log = log
    }

    public func contains(_ id: String) -> Bool {
        load().contains(id)
    }

    /// Remembers `id`, the newest, and saves.
    public func insert(_ id: String) {
        var ids = load().filter { $0 != id }
        ids.append(id)
        if ids.count > Self.limit { ids.removeFirst(ids.count - Self.limit) }
        self.ids = ids
        guard let stateDirectory else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try stateDirectory.write(try encoder.encode(File(announced: ids)), named: Self.fileName)
        } catch {
            log("notification: cannot remember that an offer was announced: \(error)") // l10n-ok: log line
        }
    }

    private func load() -> [String] {
        if let ids { return ids }
        var loaded: [String] = []
        if let url = stateDirectory?.root.appending(path: Self.fileName), let data = try? Data(contentsOf: url),
           let file = try? JSONDecoder().decode(File.self, from: data) {
            loaded = file.announced.filter { $0.hasPrefix("offstage.") }
        }
        ids = loaded
        return loaded
    }
}
