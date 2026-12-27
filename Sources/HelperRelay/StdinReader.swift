import Darwin
import Foundation

/// Reads standard input on its own thread and hands over each complete line.
enum StdinReader {
    /// Starts the reader. `onFrame` gets every non-empty line without its newline; `onEnd` runs
    /// once, after the last frame, when the input closes.
    static func start(
        descriptor: Int32 = STDIN_FILENO,
        onFrame: @escaping @Sendable (Data) -> Void,
        onEnd: @escaping @Sendable () -> Void
    ) {
        let thread = Thread {
            var framer = LineFramer()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = read(descriptor, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { break }
                for frame in framer.push(Data(buffer[0..<count])) { onFrame(frame) }
            }
            if let rest = framer.finish() { onFrame(rest) }
            onEnd()
        }
        thread.name = "offstage-mcp.stdin"
        thread.start()
    }
}
