import Darwin

/// A secret value: a password, a username on its way into a fill, a one-time code.
///
/// Every way Swift prints a value is redacted: `description`, `debugDescription`, string interpolation, `print`,
/// `dump` and `Mirror` (no children). It is not `Encodable`, `Equatable` or `Hashable`, so it cannot be logged as JSON
/// or compared in a way that prints it. The bytes live in one buffer that is zeroed when the last copy goes away. The
/// value comes out only through `withUnsafeBytes` or `revealedString()`, at the fill (ofs-57v.5); ofs-57v.6 adds every
/// resolved value to the process-wide redaction set.
public struct SecretValue: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// What every description of a secret prints.
    public static let redacted = "<redacted secret>"

    private let storage: Storage

    /// Copies the bytes into the secret's own buffer.
    public init(bytes: some Collection<UInt8>) {
        storage = Storage(Array(bytes))
    }

    /// Copies the string's UTF-8 bytes into the secret's own buffer.
    public init(_ string: String) {
        self.init(bytes: string.utf8)
    }

    /// Copies the bytes a buffer holds.
    public init(copying buffer: UnsafeRawBufferPointer) {
        self.init(bytes: buffer)
    }

    /// The length in bytes.
    public var count: Int { storage.bytes.count }

    public var isEmpty: Bool { storage.bytes.isEmpty }

    /// Lends the bytes to `body`, which must not keep the pointer.
    public func withUnsafeBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        try storage.bytes.withUnsafeBytes(body)
    }

    /// The value as a string, for the one place that fills it. The caller owns the copy.
    public func revealedString() -> String {
        String(decoding: storage.bytes, as: UTF8.self)
    }

    public var description: String { Self.redacted }
    public var debugDescription: String { Self.redacted }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    /// The buffer, zeroed when freed.
    private final class Storage: @unchecked Sendable {
        // Never mutated after init, except to zero it in deinit.
        var bytes: [UInt8]

        init(_ bytes: [UInt8]) {
            self.bytes = bytes
        }

        deinit {
            let count = bytes.count
            bytes.withUnsafeMutableBytes { buffer in
                if let base = buffer.baseAddress { _ = memset_s(base, count, 0, count) }
            }
        }
    }
}
