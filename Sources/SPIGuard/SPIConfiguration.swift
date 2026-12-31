import OffstageSPI
import WebKit

/// Guarded private settings on preferences, configurations and data stores, and the data
/// store's process and cookie-jar calls. Each reads `features`: the process-wide `SPIRegistry` by default, or the view of
/// the engine that made the configuration or the store's session (`SPIFeatures`).
@MainActor
public enum SPIConfiguration {
    /// Turns on WebKit's text extraction setting, which reading and SPI input each need. Either is enough to turn it on
    /// (ofs-xqd.23): on a WebKit whose extraction call is gone but whose interaction SPI is there, trusted input still
    /// needs the setting, and the reader falls back to Offstage's own DOM reader.
    public static func enableTextExtraction(in preferences: WKPreferences, features: SPIFeatures = .processWide) throws(SPIError) {
        guard settingFeatures.contains(where: { features.isUsable($0) }) else {
            try features.require(.textExtraction)
            return
        }
        preferences._textExtractionEnabled = true
    }

    /// The features that need the text extraction setting. Each lists the setting's own symbol
    /// (`-[WKPreferences _textExtractionEnabled]`), so any of them usable means the setting can be read and written.
    public static let settingFeatures: [SPIFeature] = [.textExtraction, .interactionClick, .interactionKeyPress, .interactionByNode]

    /// True when text extraction can read pages made from `preferences`: `read.text-extraction` usable and the setting on.
    /// Reading does not depend on WebKit's default, so the engine checks the setting it made.
    public static func isTextExtractionEnabled(in preferences: WKPreferences, features: SPIFeatures = .processWide) -> Bool {
        features.isUsable(.textExtraction) && preferences._textExtractionEnabled
    }

    /// True when the text extraction setting is on for web views made from `preferences`: what WebKit's interaction SPI
    /// (trusted input) needs, whether or not the extraction call itself is usable (ofs-xqd.23). Each input request still
    /// checks its own interaction feature.
    public static func isTextExtractionSettingOn(in preferences: WKPreferences, features: SPIFeatures = .processWide) -> Bool {
        settingFeatures.contains(where: { features.isUsable($0) }) && preferences._textExtractionEnabled
    }

    /// Lets text extraction run while the page is in the background.
    public static func enableBackgroundTextExtraction(in configuration: WKWebViewConfiguration, features: SPIFeatures = .processWide) throws(SPIError) {
        try features.require(.backgroundTextExtraction)
        configuration._backgroundTextExtractionEnabled = true
    }

    /// Sets whether a hidden page's DOM timers are throttled and its process suppressed.
    public static func setHiddenPageThrottling(_ isEnabled: Bool, in preferences: WKPreferences, features: SPIFeatures = .processWide) throws(SPIError) {
        try features.require(.hiddenPageThrottling)
        preferences._hiddenPageDOMTimerThrottlingEnabled = isEnabled
        preferences._pageVisibilityBasedProcessSuppressionEnabled = isEnabled
    }

    /// Whether a hidden page's DOM timers are throttled (WebKit's default: on), or nil when the feature is
    /// unavailable.
    public static func isHiddenPageTimerThrottlingEnabled(in preferences: WKPreferences, features: SPIFeatures = .processWide) -> Bool? {
        guard features.isUsable(.hiddenPageThrottling) else { return nil }
        return preferences._hiddenPageDOMTimerThrottlingEnabled
    }

    /// Sets only whether a hidden page's DOM timers are throttled; process suppression is left alone. It
    /// applies to a page already loaded, at once (the idle-transition spike). The settle wait turns it off while
    /// it runs (ofs-vhe.14).
    public static func setHiddenPageTimerThrottling(_ isEnabled: Bool, in preferences: WKPreferences, features: SPIFeatures = .processWide) throws(SPIError) {
        try features.require(.hiddenPageThrottling)
        preferences._hiddenPageDOMTimerThrottlingEnabled = isEnabled
    }

    /// Turns WebKit's `MediaDevicesEnabled` setting off, so pages made from `preferences` have no
    /// `navigator.mediaDevices` and no legacy `getUserMedia` (ofs-vhe.17). There is deliberately no
    /// way to turn it on: getUserMedia asks the system for camera or microphone access before it
    /// asks the UI delegate, so a page that could call it could raise a TCC prompt.
    public static func disableMediaDevices(in preferences: WKPreferences, features: SPIFeatures = .processWide) throws(SPIError) {
        try features.require(.mediaDevicesOff)
        preferences._mediaDevicesEnabled = false
    }

    /// Whether pages made from `preferences` get `navigator.mediaDevices`; nil when the setting
    /// cannot be read, and WebKit's default (off outside Safari) applies unseen.
    public static func isMediaDevicesEnabled(in preferences: WKPreferences, features: SPIFeatures = .processWide) -> Bool? {
        guard features.isUsable(.mediaDevicesOff) else { return nil }
        return preferences._mediaDevicesEnabled
    }

    /// Terminates the data store's network process: the hard tier of idle unload, once no
    /// session on the store is loaded.
    public static func terminateNetworkProcess(of dataStore: WKWebsiteDataStore, features: SPIFeatures = .processWide) throws(SPIError) {
        try features.require(.hardUnload)
        dataStore._terminateNetworkProcess()
    }

    /// Asks the data store's network process to write its cookies to disk, and returns once it
    /// has. A persistent cookie set seconds before the network process ends or the app quits can
    /// otherwise be lost (ofs-1t4.22, macOS 27.3). With no network process running (one that
    /// `terminateNetworkProcess` ended, or one that was killed) WebKit answers at once, starts none
    /// and writes nothing; changes a killed process held are already gone (measured on macOS 27.3,
    /// ofs-9q7, `CookieChangeFlushTests.flushWithNoNetworkProcess`).
    public static func flushCookiesToDisk(of dataStore: WKWebsiteDataStore, timeout: Duration = .seconds(5),
                                         features: SPIFeatures = .processWide) async throws(SPIError) {
        try features.require(.cookieFlush)
        try await awaitCallback("cookie flush", timeout: timeout) { done in
            dataStore.httpCookieStore.offstageFlushCookiesToDisk { done(()) }
        }
    }

    /// The same flush with a plain callback and no timeout, for a caller that waits on the main
    /// thread and cannot rely on the main dispatch queue: the quit for a logout, restart or shutdown
    /// (ofs-285.11, `MainRunLoopWait`). WebKit calls `completion` on the main thread once the jar
    /// is written, from the run loop rather than the main queue (measured in
    /// `CookieDurabilityTests`), or at once when no network process runs, as above; the caller
    /// bounds its own wait.
    public static func startCookieFlush(of dataStore: WKWebsiteDataStore, features: SPIFeatures = .processWide,
                                        completion: @escaping @Sendable () -> Void) throws(SPIError) {
        try features.require(.cookieFlush)
        dataStore.httpCookieStore.offstageFlushCookiesToDisk { completion() }
    }
}
