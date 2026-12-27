import Darwin
import Foundation

/// The probe's command socket: one connection at a time, one JSON line in and one out. The
/// socket file is 0600 in a 0700 folder, so only this user can drive the probe.
final class SocketServer: Sendable {
    /// Turns one request line into one reply line, on the main actor.
    typealias Handler = @MainActor @Sendable (Data) async -> Data

    private let listener: Int32
    private let handler: Handler

    /// Binds `path`. Refuses when a probe already answers there; removes a stale socket file.
    init(path: String, handler: @escaping Handler) throws(ProbeError) {
        try Self.clearStaleSocket(at: path)
        guard let address = SocketIO.address(for: path) else { throw .invalid("socket path too long: \(path)") }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw .system("socket", errno) }
        let bound = SocketIO.withSocketAddress(address) { bind(descriptor, $0, $1) }
        guard bound == 0, chmod(path, 0o600) == 0, listen(descriptor, 8) == 0 else {
            let saved = errno
            close(descriptor)
            throw .system("bind \(path)", saved)
        }
        listener = descriptor
        self.handler = handler
    }

    /// Serves connections on a thread of its own until the process exits. Requests run one at
    /// a time, so commands never overlap.
    func start() {
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { continue }
                serve(connection)
                close(connection)
            }
        }
    }

    private func serve(_ connection: Int32) {
        SocketIO.disableSignalOnBrokenPipe(connection)
        SocketIO.setTimeouts(connection, seconds: 30)
        guard let request = SocketIO.readLine(connection) else { return }
        let reply = ReplyBox()
        let handler = self.handler
        Task { @MainActor in
            reply.data = await handler(request)
            reply.ready.signal()
        }
        reply.ready.wait()
        _ = SocketIO.writeAll(connection, reply.data + Data([0x0A]))
    }

    private static func clearStaleSocket(at path: String) throws(ProbeError) {
        let directory = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        var status = stat()
        guard lstat(path, &status) == 0 else { return }
        guard (status.st_mode & S_IFMT) == S_IFSOCK else { throw .refused("\(path) exists and is not a socket") }
        let existing = SocketIO.connect(to: path)
        if existing >= 0 {
            close(existing)
            throw .refused("a probe already answers on \(path); stop it first (scripts/probe.zsh stop)")
        }
        unlink(path)
    }
}

/// Carries one reply from the main actor back to the socket thread.
private final class ReplyBox: @unchecked Sendable {
    var data = Data()
    let ready = DispatchSemaphore(value: 0)
}
