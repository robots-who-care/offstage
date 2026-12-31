import Foundation

// Downloads (ofs-xqd.7): a policy, not a tool. A response WebKit turns into a download, or a link with a `download`
// attribute, is saved in the session's downloads folder and the next tool reply says where. Nothing is ever opened.

/// A download that is still arriving.
public struct DownloadProgress: Sendable, Equatable, Identifiable {
    /// Unique within its session (it shares the dialogs' counter).
    public let id: Int
    public let tab: TabID
    /// The name the page or server suggested. Untrusted.
    public let suggestedName: String
    /// Bytes received so far.
    public var receivedBytes: Int64

    public init(id: Int, tab: TabID, suggestedName: String, receivedBytes: Int64 = 0) {
        self.id = id
        self.tab = tab
        self.suggestedName = suggestedName
        self.receivedBytes = receivedBytes
    }
}

/// How a download ended.
public enum DownloadResult: Sendable, Equatable {
    /// Saved at `path` (a plain file in the session's folder), `byteCount` bytes long.
    case saved(path: String, byteCount: Int64)
    /// Stopped because it was, or grew, larger than `limit` bytes. Nothing is kept.
    case tooLarge(limit: Int64)
    /// No folder to save in (the engine has none), so the download was refused.
    case noFolder
    /// WebKit or the disk failed it. `reason` is Offstage's or the system's wording, never the page's.
    case failed(reason: String)
    /// The tab closed or the session was released while it arrived.
    case canceled
}

/// One finished download, for the next reply.
public struct DownloadReport: Sendable, Equatable {
    public let id: Int
    public let tab: TabID
    /// The name the page or server suggested. Untrusted.
    public let suggestedName: String
    /// The type the server gave (`Content-Type`), nil when it gave none. Untrusted.
    public let mimeType: String?
    /// The address it came from. Untrusted.
    public let sourceURL: URL?
    public let result: DownloadResult

    public init(id: Int, tab: TabID, suggestedName: String, mimeType: String?, sourceURL: URL?, result: DownloadResult) {
        self.id = id
        self.tab = tab
        self.suggestedName = suggestedName
        self.mimeType = mimeType
        self.sourceURL = sourceURL
        self.result = result
    }
}
