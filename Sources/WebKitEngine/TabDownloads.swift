import Foundation
import OffstageEngine
import WebKit

/// One tab's downloads (ofs-xqd.7): a policy, not a tool.
///
/// WebKit turns a navigation response it cannot show (an attachment, a type with no viewer), a link with a `download`
/// attribute and a `blob:` link into a `WKDownload`. Each one is saved in the session's downloads folder under a safe,
/// unique name (`DownloadPolicy`), at most `byteLimit` bytes, and the next tool reply says where (`PageNotice.download`,
/// `PageNoticeText`). Nothing is ever opened: no `NSWorkspace`, no Quick Look, no Launch Services. A session with no
/// downloads folder (an engine made for a probe or a test) refuses every download.
///
/// Each download has its own delegate (`DownloadSaver`), kept here until it ends, since WebKit holds a download's delegate
/// weakly.
@MainActor
final class TabDownloads {
    private let tab: TabID
    private weak var reporter: (any TabPolicyReporting)?
    private var savers: [Int: DownloadSaver] = [:]
    private var lastLocalID = 0

    init(tab: TabID, reporter: (any TabPolicyReporting)?) {
        self.tab = tab
        self.reporter = reporter
    }

    /// Whether downloads are saved: the session has a folder for them.
    var isEnabled: Bool { reporter?.downloadsFolder != nil }

    /// Downloads still arriving, oldest first.
    var openDownloads: [DownloadProgress] {
        savers.values.map(\.progress).sorted { $0.id < $1.id }
    }

    /// A download WebKit made (`navigationResponse(_:didBecome:)`, `navigationAction(_:didBecome:)`): takes it on, or
    /// refuses it when there is no folder.
    func adopt(_ download: WKDownload, sourceURL: URL?) {
        let id = reporter?.newDialogID() ?? { lastLocalID += 1; return lastLocalID }()
        let saver = DownloadSaver(id: id, tab: tab, sourceURL: sourceURL, owner: self)
        saver.download = download
        savers[id] = saver
        download.delegate = saver
    }

    var folder: URL? { reporter?.downloadsFolder }
    var byteLimit: Int64 { reporter?.downloadByteLimit ?? DownloadPolicy.maximumBytes }

    fileprivate func ended(_ saver: DownloadSaver, report: DownloadReport) {
        savers[saver.id] = nil
        reporter?.record(.download(report))
    }

    /// The tab closed or the session was released: every download still arriving stops, its partial file is removed, and the
    /// next reply says so.
    func cancelAll() {
        for saver in savers.values { saver.cancel() }
    }
}

/// One download's WebKit delegate.
@MainActor
final class DownloadSaver: NSObject, WKDownloadDelegate {
    let id: Int
    private let tab: TabID
    private let sourceURL: URL?
    private weak var owner: TabDownloads?
    weak var download: WKDownload?
    private var suggestedName = ""
    private var mimeType: String?
    private var destination: URL?
    private var received: Int64 = 0
    private var finished = false
    private var observation: NSKeyValueObservation?

    init(id: Int, tab: TabID, sourceURL: URL?, owner: TabDownloads) {
        self.id = id
        self.tab = tab
        self.sourceURL = sourceURL
        self.owner = owner
    }

    var progress: DownloadProgress {
        DownloadProgress(id: id, tab: tab, suggestedName: suggestedName, receivedBytes: received)
    }

    // MARK: WKDownloadDelegate

    /// Where the file goes, decided before any byte is written: the response's declared size against the limit, the
    /// session's folder made (mode 0700), and a name that is safe and free.
    @objc(download:decideDestinationUsingResponse:suggestedFilename:completionHandler:)
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        suggestedName = suggestedFilename
        mimeType = response.mimeType
        guard let owner, let folder = owner.folder else {
            completionHandler(nil)
            finish(.noFolder)
            return
        }
        let limit = owner.byteLimit
        if response.expectedContentLength > limit {
            completionHandler(nil)
            finish(.tooLarge(limit: limit))
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            completionHandler(nil)
            finish(.failed(reason: "the downloads folder could not be made"))
            return
        }
        let target = DownloadPolicy.destination(in: folder, suggestedName: suggestedFilename) {
            FileManager.default.fileExists(atPath: folder.appending(path: $0).path)
        }
        destination = target
        // The size as it grows: a response with no length, or a lying one, is stopped past the limit.
        observation = download.progress.observe(\.completedUnitCount) { [weak self] progress, _ in
            let count = progress.completedUnitCount
            Task { @MainActor in self?.progressed(to: count, limit: limit) }
        }
        completionHandler(target)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard !finished, let destination else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? received
        // A body that arrived whole before the progress callback ran is checked here too.
        if let limit = owner?.byteLimit, size > limit {
            removePartialFile()
            finish(.tooLarge(limit: limit))
            return
        }
        // Private to the person, whatever the umask: a download can be a statement or a backup.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        finish(.saved(path: destination.path, byteCount: size))
    }

    @objc(download:didFailWithError:resumeData:)
    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        guard !finished else { return }
        removePartialFile()
        let nsError = error as NSError
        finish(.failed(reason: "the transfer failed (\(nsError.domain) \(nsError.code))"))
    }

    /// A download's own authentication challenge gets what a page's does: no credential, and WebKit's own server-trust
    /// evaluation (`HTTPAuthenticationPolicy`); never default handling, which may consult stored credentials.
    @objc(download:didReceiveAuthenticationChallenge:completionHandler:)
    func download(_ download: WKDownload, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        completionHandler(HTTPAuthenticationPolicy.decide(method: space.authenticationMethod, realm: nil, host: nil).disposition, nil)
    }

    // MARK: Ending

    private func progressed(to count: Int64, limit: Int64) {
        guard !finished else { return }
        received = count
        guard count > limit else { return }
        // Stop at once and report; the cancel's own failure callback is ignored (`finished`).
        download?.cancel { _ in }
        removePartialFile()
        finish(.tooLarge(limit: limit))
    }

    /// The tab closed, or the session was released.
    func cancel() {
        guard !finished else { return }
        download?.cancel { _ in }
        removePartialFile()
        finish(.canceled)
    }

    private func removePartialFile() {
        guard let destination else { return }
        try? FileManager.default.removeItem(at: destination)
    }

    private func finish(_ result: DownloadResult) {
        guard !finished else { return }
        finished = true
        observation = nil
        let report = DownloadReport(id: id, tab: tab, suggestedName: suggestedName, mimeType: mimeType, sourceURL: sourceURL, result: result)
        owner?.ended(self, report: report)
    }
}
