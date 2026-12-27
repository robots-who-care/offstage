import Foundation

/// Splits a byte stream into newline-delimited frames.
///
/// A frame is the bytes between two newlines, unchanged: no trimming, no parsing, so what goes
/// in comes out byte for byte. Blank lines produce no frame.
struct LineFramer {
    private var pending = Data()

    /// Adds bytes from the stream and returns every frame they completed, in order.
    mutating func push(_ chunk: Data) -> [Data] {
        pending.append(chunk)
        var frames: [Data] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = Data(pending[pending.startIndex..<newline])
            pending.removeSubrange(pending.startIndex...newline)
            if !line.isEmpty { frames.append(line) }
        }
        return frames
    }

    /// The unterminated rest of the stream, at its end. A final line without a newline is still a frame.
    mutating func finish() -> Data? {
        defer { pending.removeAll() }
        return pending.isEmpty ? nil : pending
    }
}
