import Foundation
import Testing

@testable import WebKitEngine

/// A test's own persistent store on disk (CookieDurabilityTests, CookieChangeFlushTests): where WebKit keeps this test
/// process's stores, whether a store's cookie file holds a test cookie (looked up by a token the test made up, never a
/// real cookie), and its removal. Only stores a test created on a fresh UUID are ever read or removed.
@MainActor
enum CookieStoreFiles {
    /// Where WebKit keeps this process's persistent stores: ~/Library/WebKit/<bundle id, or the
    /// process name when there is none>/WebsiteDataStore.
    static var storeRoots: [URL] {
        let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/WebKit")
        let owners = [Bundle.main.bundleIdentifier, ProcessInfo.processInfo.processName].compactMap(\.self)
        return Array(Set(owners)).sorted().map { root.appending(path: $0).appending(path: "WebsiteDataStore") }
    }

    /// The store's folder, matched without regard to case: WebKit names it in lower case, and a
    /// volume can be case-sensitive.
    static func storeFolder(_ profile: UUID) -> URL? {
        let name = profile.uuidString.lowercased()
        for root in storeRoots {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            if let entry = entries.first(where: { $0.lowercased() == name }) { return root.appending(path: entry) }
        }
        return nil
    }

    /// True when the store's cookie file on disk holds `token` (a test cookie's name or value).
    static func isOnDisk(_ token: String, profile: UUID) -> Bool {
        guard let folder = storeFolder(profile),
              let data = try? Data(contentsOf: folder.appending(path: "Cookies/Cookies.binarycookies")) else { return false }
        return data.range(of: Data(token.utf8)) != nil
    }

    /// Polls briefly, for the file system: far below the network process's own 2 s delay.
    static func becomesOnDisk(_ token: String, profile: UUID, within limit: Duration = .milliseconds(300)) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if isOnDisk(token, profile: profile) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return isOnDisk(token, profile: profile)
    }

    static func notOnDisk(_ profile: UUID) -> Comment {
        "not on disk; looked for store \(profile.uuidString.lowercased()) under \(storeRoots.map(\.path))"
    }

    /// Deletes the store through WebKit, then its folder if WebKit left it (it refuses a store a live web view uses). The
    /// folder is deleted off the main actor: under other worktrees' load the deletion held it for 0.79 s (the opt-in stall
    /// recorder, `MainThreadStalls.swift`), and the page tests running alongside need it.
    static func remove(_ profile: UUID) async {
        try? await PersistentStoreRemoval.remove(profile: profile)
        guard let folder = storeFolder(profile) else { return }
        await Task.detached { try? FileManager.default.removeItem(at: folder) }.value
    }
}
