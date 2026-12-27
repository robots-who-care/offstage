import Foundation
import Logging
import MCP

/// The app's way to send a frame to one helper.
protocol PeerChannel: Sendable {
    /// Sends one JSON-RPC message to the helper. Never blocks; frames arrive in the order sent.
    func send(_ frame: Data)
}

/// The swift-sdk transport for one helper connection.
///
/// Each helper gets its own transport and its own `Server`, so nothing one Claude Code session
/// does can reach another. The transport carries one JSON-RPC message per frame, with no
/// framing of its own: the XPC message is the frame. It implements the SDK's five requirements
/// and none of its optional hooks, because a helper link has no HTTP, authorization or
/// per-request state to attend to.
///
/// The XPC side calls `deliver` and `peerClosed` from its serial queue, in order. They are not
/// actor-isolated: the stream buffers, so frames sent before the server starts reading are kept,
/// and ordering never depends on an actor hop.
actor XPCTransport: Transport {
    nonisolated let logger: Logger
    private let peer: any PeerChannel
    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var isConnected = false
    private var isClosed = false

    init(peer: any PeerChannel, label: String = "offstage.mcp.transport") {
        self.peer = peer
        self.logger = Logger(label: label)
        (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
    }

    func connect() async throws {
        if isClosed { throw MCPError.connectionClosed }
        if isConnected { throw MCPError.alreadyConnected }
        isConnected = true
    }

    func disconnect() async {
        isClosed = true
        isConnected = false
        continuation.finish()
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        if isClosed { throw MCPError.connectionClosed }
        guard isConnected else { throw MCPError.notConnected }
        peer.send(data)
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }

    /// A frame arrived from the helper.
    nonisolated func deliver(_ frame: Data) {
        continuation.yield(frame)
    }

    /// The helper is gone: the server sees the end of its input and stops.
    nonisolated func peerClosed() {
        continuation.finish()
    }
}
