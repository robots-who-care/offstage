import Foundation
import OffstageEngine

extension ReaderBridge {
    /// Resolves a role or text target (ofs-vhe.12; docs/architecture.md, "Targeting") to one ref: a new read of the tab,
    /// which `read` holds, so it replaces the agent's last read as the read refs resolve against; that read as the
    /// snapshot the read tool shows (`PageSnapshot`, the same lines, roles, shown names and refs); then the one element the
    /// locator matches there (`PageSnapshot.resolve`). Throws `invalidRequest` before reading for a locator that fails
    /// `ElementLocator.validate()`, `ambiguousTarget` or `targetNotFound` after it, and whatever the read throws. The answer
    /// carries what the read left out (`IncompleteRead`: frames it could not reach, missing features), which no match saw.
    ///
    /// A new read keeps every ref whose element is still in the page: a uid is WebKit's own number for the node, and a
    /// script ref is the reader's per element and document (`refFor`), so both resolve again from the new read. A ref
    /// whose element the new read lacks becomes stale (`notInLatestRead`), as after any read.
    func locate(_ locator: ElementLocator, timeout: Duration) async throws(EngineError) -> ResolvedTarget {
        try locator.validate()
        let read = try await read(timeout: timeout)
        return try PageSnapshot(read, viewport: webView.bounds.size).resolve(locator)
    }
}
