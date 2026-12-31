import WebKit

/// The SPI availability a guard reads: the process-wide `SPIRegistry` (`processWide`), or a view of it that belongs to one
/// engine.
///
/// Every view reads the registry live, so the launch probe's outcomes and the dev hook's `SPIRegistry.disable(adding:)`
/// reach it as they reach the registry. A view other than `processWide` can also be stubbed by itself
/// (`reevaluate(disableList:)`, as `OFFSTAGE_SPI_DISABLE` would), which changes what the guards reading that view see and
/// nothing else: a test stubs its own engine's view and runs beside the other tests in its process, where a stub of the
/// registry changes what every one of them sees. The product makes no view of its own and never stubs one.
///
/// Guards on a web view read the view attached to it (`of(_:)`): an engine attaches its view to each web view it makes, and
/// a web view with none attached reads `processWide`. Guards without a web view take the view as a parameter, `processWide`
/// by default.
@MainActor
public final class SPIFeatures {
    /// The process-wide registry itself. It cannot be stubbed: `SPIRegistry.reevaluate(disableList:)` is the process-wide stub.
    public static let processWide = SPIFeatures(isProcessWide: true)

    /// True for `processWide`.
    public let isProcessWide: Bool

    /// The snapshot that replaces the registry's for this view, while stubbed.
    private var stubbed: SPIAvailability?

    /// A view of its own: it reads the registry until it is stubbed.
    public convenience init() {
        self.init(isProcessWide: false)
    }

    private init(isProcessWide: Bool) {
        self.isProcessWide = isProcessWide
    }

    /// The snapshot the guards reading this view see.
    public var availability: SPIAvailability { stubbed ?? SPIRegistry.availability }

    /// True while `reevaluate` has replaced the registry's snapshot for this view.
    public var isStubbed: Bool { stubbed != nil }

    /// Throws unless every symbol the feature needs is usable in this view and its probe has not failed.
    public func require(_ feature: SPIFeature) throws(SPIError) {
        let status = availability.status(of: feature)
        guard status.isUsable else { throw .unavailable(feature, reasons: status.reasons) }
    }

    /// True when `require(feature)` would not throw.
    public func isUsable(_ feature: SPIFeature) -> Bool {
        availability.status(of: feature).isUsable
    }

    // MARK: Stubbing one view

    /// Replaces this view's snapshot with one computed from `disableList`, as `SPIRegistry.reevaluate(disableList:)` does
    /// for the process; the registry and every other view are left alone. For tests. Stopping on `processWide`, which would
    /// be the process-wide stub under another name.
    public func reevaluate(disableList: SPIDisableList) {
        precondition(!isProcessWide, "SPIFeatures.processWide cannot be stubbed; give the engine a view of its own")
        stubbed = SPIAvailability.evaluate(disableList: disableList)
    }

    /// As `reevaluate(disableList:)`, stubbing the symbols `feature` needs, so tests never spell a private selector.
    public func reevaluate(disabling feature: SPIFeature) {
        let names = feature.requiredSymbols.compactMap(SPISymbolTable.declaration).map(\.identifier)
        reevaluate(disableList: SPIDisableList(entries: names))
    }

    /// Drops the stub: the view reads the registry again.
    public func restore() {
        stubbed = nil
    }

    // MARK: The view a web view carries

    private static let attached = NSMapTable<WKWebView, SPIFeatures>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    /// The view the guards on `webView` read: the one attached to it, else `processWide`.
    public static func of(_ webView: WKWebView) -> SPIFeatures {
        attached.object(forKey: webView) ?? processWide
    }

    /// Makes this the view the guards on `webView` read. Attaching `processWide` detaches any other.
    public func attach(to webView: WKWebView) {
        if isProcessWide {
            Self.attached.removeObject(forKey: webView)
        } else {
            Self.attached.setObject(self, forKey: webView)
        }
    }
}
