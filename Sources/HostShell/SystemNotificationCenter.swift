import Foundation
import UserNotifications

/// The app's notification center (ofs-ml8.5): `NotificationPosting` over `UNUserNotificationCenter`.
///
/// Only a bundled app has a notification center: `UNUserNotificationCenter.current()` raises in any other process (a test
/// runner, a command-line tool), so `makeIfUsable` returns nil there and nothing here is touched. Making one reads no
/// permission and asks nothing; it registers the question categories (their Options, ofs-ab4) and sets the center's
/// delegate, so a click or an action reaches the app.
///
/// Each notification is titled with the session's name, its body says what waits (for a question, what it approves), and
/// its thread is the session, so a session's notifications group together. A question's notification carries its kind's
/// category: the answers the menu offers, which never bring Offstage forward and need the Mac unlocked to allow, then Show
/// in Menu, which opens the menu as a click does. It plays no sound and is Active, not Time Sensitive: that level needs an
/// entitlement this build does not carry. The permission asked for covers alerts and sounds, so the person can turn a
/// sound on in System Settings; none is played unless they do.
@MainActor
public final class SystemNotificationCenter: NotificationPosting {
    /// The user info key that names the session a click opens the menu at.
    nonisolated static let sessionKey = "session"

    public var onResponse: (@MainActor (_ id: String, _ claudeSessionID: String?, _ response: PersonNotificationResponse) -> Void)?

    private let center: UNUserNotificationCenter
    private let delegate = ClickDelegate()
    /// The identifiers posted and not withdrawn: a post whose confirmation comes after its withdrawal is taken away again.
    private var live: Set<String> = []
    private let log: @MainActor (String) -> Void

    /// The center for this process, or nil when it is not a bundled app (`isUsable`).
    public static func makeIfUsable(bundle: Bundle = .main, log: @escaping @MainActor (String) -> Void = { _ in }) -> SystemNotificationCenter? {
        guard isUsable(bundleIdentifier: bundle.bundleIdentifier, bundleURL: bundle.bundleURL) else { return nil }
        return SystemNotificationCenter(log: log)
    }

    /// Whether a process with this bundle can have a notification center: an `.app` bundle with an identifier.
    public nonisolated static func isUsable(bundleIdentifier: String?, bundleURL: URL) -> Bool {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return false }
        return bundleURL.pathExtension == "app"
    }

    private init(log: @escaping @MainActor (String) -> Void) {
        self.log = log
        center = UNUserNotificationCenter.current()
        // The categories come first, so a notification posted later always finds its Options.
        center.setNotificationCategories(Self.categories(PersonNotificationCategory.all))
        // The response handler is set before the delegate is installed: the center calls the delegate on a queue of its
        // own, and a click that launched the app can come as soon as there is a delegate.
        delegate.responded = { [weak self] id, session, response in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onResponse?(id, session, response) } }
        }
        center.delegate = delegate
    }

    /// The system's categories for Offstage's: an answer is a background action (Offstage is not brought forward), an allow
    /// needs the Mac unlocked, and Show in Menu brings Offstage forward as a click does.
    nonisolated static func categories(_ categories: [PersonNotificationCategory]) -> Set<UNNotificationCategory> {
        Set(categories.map { category in
            let actions = category.actions.map { action in
                var options: UNNotificationActionOptions = []
                if action.opensApp { options.insert(.foreground) }
                if action.needsUnlock { options.insert(.authenticationRequired) }
                return UNNotificationAction(identifier: action.identifier, title: action.title, options: options)
            }
            return UNNotificationCategory(identifier: category.identifier, actions: actions, intentIdentifiers: [],
                                          hiddenPreviewsBodyPlaceholder: category.hiddenPreviewBody, options: [])
        })
    }

    public func currentAuthorization(_ done: @escaping @MainActor (NotificationAuthorization) -> Void) {
        center.getNotificationSettings { settings in
            let reading = Self.authorization(of: settings.authorizationStatus)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(reading) } }
        }
    }

    public func requestAuthorization(_ done: @escaping @MainActor (NotificationAuthorization) -> Void) {
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            let problem = error.map { String(describing: $0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    if let problem { self?.log("notification: the permission request failed: \(problem)") }
                    done(problem != nil ? .unavailable : (granted ? .authorized : .denied))
                }
            }
        }
    }

    public func post(_ notification: PersonNotification) {
        live.insert(notification.id)
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.threadIdentifier = notification.claudeSessionID
        content.userInfo = [Self.sessionKey: notification.claudeSessionID]
        if let category = notification.categoryIdentifier { content.categoryIdentifier = category }
        content.sound = nil
        content.interruptionLevel = .active
        let id = notification.id
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
            let problem = error.map { String(describing: $0) }
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.added(id, problem: problem) } }
        }
    }

    private func added(_ id: String, problem: String?) {
        if let problem {
            log("notification: the system did not take it: \(problem)")
            return
        }
        guard !live.contains(id) else { return }
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    public func withdraw(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        live.subtract(ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    public func withdrawAll() {
        live = []
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }

    nonisolated static func authorization(of status: UNAuthorizationStatus) -> NotificationAuthorization {
        switch status {
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .authorized, .ephemeral: .authorized
        case .provisional: .provisional
        @unknown default: .denied
        }
    }
}

/// The center's delegate: a click on a notification (its default action) and the actions in its Options go to the app
/// (dismissing it does nothing); a notification that arrives while Offstage is the active app shows as a banner as it
/// would otherwise.
private final class ClickDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    /// Set once, before the delegate is installed (`SystemNotificationCenter.init`), and only read after.
    var responded: (@Sendable (_ id: String, _ claudeSessionID: String?, _ response: PersonNotificationResponse) -> Void)?

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let answer: PersonNotificationResponse? = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? .click : PersonNotificationResponse(actionIdentifier: response.actionIdentifier)
        if let answer {
            let request = response.notification.request
            responded?(request.identifier, request.content.userInfo[SystemNotificationCenter.sessionKey] as? String, answer)
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
