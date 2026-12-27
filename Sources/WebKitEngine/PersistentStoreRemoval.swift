import Foundation
import SPIGuard
import WebKit

/// The one way the product deletes a persistent data store (a profile's cookies and site data).
///
/// WebKit 22625.1.29.11.28 crashes with SIGSEGV in its run-loop dispatch when
/// `WKWebsiteDataStore.remove(forIdentifier:)` is the first WebKit call a process makes (found by
/// the M2 probe, ofs-bgn). Creating any WebKit object first avoids it, so every deletion goes
/// through here and `prepareWebKit()` runs before the removal. WebKit also refuses a store that a
/// live web view still uses; that error is passed on.
@MainActor
public enum PersistentStoreRemoval {
    public struct Failure: Error, CustomStringConvertible, Equatable {
        public let profile: UUID
        public let reason: String
        public var description: String { "could not remove data store \(profile.uuidString): \(reason)" }
    }

    /// Makes sure WebKit has initialized in this process. A non-persistent store is the cheapest
    /// WebKit object: it touches no disk and starts no helper process.
    public static func prepareWebKit() {
        _ = WKWebsiteDataStore.nonPersistent()
    }

    /// Removes the persistent store for `profile`.
    ///
    /// - Parameter timeout: How long to wait for WebKit's completion before giving up.
    /// - Throws: `Failure` when WebKit reports an error (for instance while the store is in use)
    ///   or does not answer in time.
    public static func remove(profile: UUID, timeout: Duration = .seconds(10)) async throws(Failure) {
        prepareWebKit()
        // An empty message means WebKit reported success.
        let errorMessage: String
        do {
            errorMessage = try await awaitCallback("data store removal", timeout: timeout) { (done: @escaping @Sendable (String) -> Void) in
                WKWebsiteDataStore.remove(forIdentifier: profile) { error in done(error?.localizedDescription ?? "") }
            }
        } catch {
            throw Failure(profile: profile, reason: String(describing: error))
        }
        if !errorMessage.isEmpty { throw Failure(profile: profile, reason: errorMessage) }
    }
}
