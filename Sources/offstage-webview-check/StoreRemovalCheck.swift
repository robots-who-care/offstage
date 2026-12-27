import Foundation
import WebKit
import WebKitEngine

/// Deletes a data store that never existed as the process's first WebKit call (ofs-bgn).
///
/// Nothing here creates a window or a view, and no WebKit object exists before the removal; that
/// is the condition under which WebKit used to crash. Exits 0 when the removal came back (WebKit
/// may report an error for an unknown identifier, which is fine), 1 when the helper failed.
@MainActor
enum StoreRemovalCheck {
    static func run(unguarded: Bool) -> Never {
        let profile = UUID()
        Task { @MainActor in
            if unguarded {
                WKWebsiteDataStore.remove(forIdentifier: profile) { _ in report("unguarded call returned") }
                return
            }
            do {
                try await PersistentStoreRemoval.remove(profile: profile)
                report("removed \(profile.uuidString)")
            } catch {
                FileHandle.standardError.write(Data("FAILED: \(error)\n".utf8))
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    private static func report(_ message: String) {
        print(#"{"deleteStoreFirst": "\#(message)"}"#)
        exit(0)
    }
}
