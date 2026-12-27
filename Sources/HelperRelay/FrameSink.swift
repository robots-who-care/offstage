import Darwin
import Foundation

/// Where frames for Claude Code go: its stdout.
protocol FrameSink: Sendable {
    /// Writes the frame and a newline. Throws when Claude's end of the pipe is gone.
    func write(_ frame: Data) throws
}

/// Writes frames to a file descriptor, whole lines at a time.
struct FileDescriptorSink: FrameSink {
    var descriptor: Int32 = STDOUT_FILENO

    func write(_ frame: Data) throws {
        try writeAll(frame + Data("\n".utf8))
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
        }
    }
}
