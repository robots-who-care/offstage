import Foundation
import OffstageEngine

// MARK: The requests tool's engine half (ofs-xqd.3; docs/architecture.md, "The requests tool")

extension WebKitEngine {
    /// Every request the tab still holds (`BrowserEngine.requestLog`), from its resource-load tracker
    /// (`ResourceLoadTracker.requestLog(at:)`), which the guarded observer fills. Nothing runs in the page. The fill lock is
    /// checked first, as a read checks it; the records are read at once after, with nothing awaited in between, so no lock
    /// can engage while they are read.
    public func requestLog(in tab: TabID, timeout: Duration) async throws(EngineError) -> RequestLog {
        let (session, page) = try lookup(tab)
        if let lock = await session.fillLock(blocking: page, liftingSpentWithin: min(timeout, Self.filledFieldCheckLimit)) {
            throw .fillLocked(lock)
        }
        let tracker = page.settle.requests
        guard tracker.isObserving else {
            throw .capabilityUnavailable("this tab keeps no request log: \(tracker.unavailableReason ?? "the resource-load observer is not installed")")
        }
        return RequestLog(requests: tracker.requestLog(at: .now), mark: tracker.mark, latestID: tracker.latestSequence,
                          currentDocument: tracker.currentDocumentNumber, url: page.webView.url?.absoluteString, title: page.webView.title)
    }

    /// Sets the tab's mark after its newest request (`BrowserEngine.markRequests`). It reads nothing of the page.
    public func markRequests(in tab: TabID) async throws(EngineError) -> Int {
        let tracker = try self.tab(tab).settle.requests
        guard tracker.isObserving else {
            throw .capabilityUnavailable("this tab keeps no request log: \(tracker.unavailableReason ?? "the resource-load observer is not installed")")
        }
        return tracker.setMark()
    }
}
