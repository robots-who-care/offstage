import Synchronization

/// Every script source this module hands WebKit passes through `sent(_:)` first: each `callAsyncJavaScript` and
/// `evaluateJavaScript` body and each user script (ofs-57v.5). A secret is only ever a call's argument, never part of a
/// source; the tap lets a test see every source a run generated and search it for the value
/// (`SecretFillTests.sourcesNeverHoldTheValue`), and a test of this module's files keeps every call site going through it
/// (`SecretFillTests.everyCallSiteIsTapped`).
enum ScriptSourceTap {
    /// Tests only (nil in the product): sees each source just before it goes to WebKit, on whatever thread sends it.
    static let observer = Mutex<(@Sendable (String) -> Void)?>(nil)

    /// `source`, after the observer (if any) has seen it.
    static func sent(_ source: String) -> String {
        let observe = observer.withLock { $0 }
        observe?(source)
        return source
    }
}
