import Foundation
import Testing
@testable import Credentials

/// The marker in front of the app's passkey items (ofs-0y0.19): until a passkey is made, listing never reaches the items
/// (in the app, the login keychain), and the marker is in place before the first item is.
@Suite("Marked passkey items")
struct MarkedPasskeyItemsTests {
    static func scratchMarker() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "marked-passkeys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "passkeys-made")
    }

    static func item(_ account: String) -> PasskeyItem {
        PasskeyItem(account: account, label: "Offstage agent passkey for example.com", metadata: Data("{}".utf8), secret: Data([1, 2, 3]))
    }

    @Test("with no marker, listing answers nothing without asking the items, even items that would fail")
    func noMarkerNoListing() throws {
        let inner = InMemoryPasskeyItems()
        inner.setFailure(.unavailable("the items were asked"), for: .summaries)
        let marked = MarkedPasskeyItems(wrapping: inner, marker: try Self.scratchMarker())
        #expect(!marked.hasMadeAny)
        #expect(try marked.summaries().isEmpty)
    }

    @Test("the first add writes the marker (mode 0600, empty) before the item, and listing then reaches the items")
    func addWritesMarker() throws {
        let inner = InMemoryPasskeyItems()
        let marker = try Self.scratchMarker()
        let marked = MarkedPasskeyItems(wrapping: inner, marker: marker)
        try marked.add(Self.item("a"))
        #expect(marked.hasMadeAny)
        let attributes = try FileManager.default.attributesOfItem(atPath: marker.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect((attributes[.size] as? NSNumber)?.intValue == 0)
        #expect(try marked.summaries().map(\.account) == ["a"])
        inner.setFailure(.unavailable("the items were asked"), for: .summaries)
        #expect(throws: PasskeyStoreError.unavailable("the items were asked")) { try marked.summaries() }
    }

    @Test("a failed add still leaves the marker, so a later passkey is never hidden; a marker that cannot be written refuses the add")
    func markerFirst() throws {
        let inner = InMemoryPasskeyItems()
        inner.setFailure(.unavailable("no"), for: .add)
        let marker = try Self.scratchMarker()
        let marked = MarkedPasskeyItems(wrapping: inner, marker: marker)
        #expect(throws: PasskeyStoreError.unavailable("no")) { try marked.add(Self.item("a")) }
        #expect(marked.hasMadeAny)

        let nowhere = MarkedPasskeyItems(wrapping: InMemoryPasskeyItems(),
                                         marker: marker.deletingLastPathComponent().appending(path: "missing/passkeys-made"))
        #expect(throws: PasskeyStoreError.self) { try nowhere.add(Self.item("b")) }
        #expect(!nowhere.hasMadeAny)
    }

    @Test("a vault over marked items lists nothing before its first passkey and finds it after, across a relaunch")
    func vaultOverMarkedItems() async throws {
        let inner = InMemoryPasskeyItems()
        let marker = try Self.scratchMarker()
        let vault = PasskeyVault(items: MarkedPasskeyItems(wrapping: inner, marker: marker), keys: PasskeyKeys.software,
                                 screenLock: PasskeyVaultTests.Lock())
        #expect(try vault.sites().isEmpty)
        vault.reload()
        let account = PasskeyAccount(userHandle: Data([1]), name: "agent@example.com", displayName: "Agent")
        _ = try await vault.store(scope: "0f6b2c8e-1111-4a5b-9c3d-000000000001").createCredential(relyingPartyID: "example.com", account: account)
        let relaunched = PasskeyVault(items: MarkedPasskeyItems(wrapping: inner, marker: marker), keys: PasskeyKeys.software,
                                      screenLock: PasskeyVaultTests.Lock())
        #expect(try relaunched.sites().map(\.relyingPartyID) == ["example.com"])
    }
}
