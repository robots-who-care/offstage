import AppKit
import WebKit

/// One cell of the matrix: a hosting mode, an input route and a scheduling policy.
struct TrialConfig {
    let mode: HostingMode
    let route: InputRoute
    let policyName: String
    let schedulingPolicy: WKPreferences.InactiveSchedulingPolicy
    let forcesActiveApp: Bool
    /// `_backgroundTextExtractionEnabled` (SPI). It turned out to make a hidden
    /// page render as if visible, so it is a matrix axis of its own.
    let backgroundExtraction: Bool
    /// Adds the one-time-code, select, confirm and click-by-identifier steps.
    let extended: Bool
    /// Seconds to leave the loaded page hidden and untouched before any input,
    /// long enough for WebKit to suspend it under the `suspend` policy.
    let dwellSeconds: Int
}

/// Runs one trial: builds a fresh web view in the requested host, drives the
/// fixture through the requested route and records what the page and the
/// system saw.
@MainActor
final class TrialRunner {
    private let fixtureHTML: String
    private let uploadFile: URL
    private let focusWatch: FocusWatch
    private let baseURL = URL(string: "https://fixture.offstage.test/")!

    init(fixtureHTML: String, uploadFile: URL, focusWatch: FocusWatch) {
        self.fixtureHTML = fixtureHTML
        self.uploadFile = uploadFile
        self.focusWatch = focusWatch
    }

    func run(_ config: TrialConfig) async -> [String: Any] {
        var result: [String: Any] = [
            "mode": config.mode.rawValue,
            "route": config.route.rawValue,
            "policy": config.policyName,
            "forcesActiveApp": config.forcesActiveApp,
            "backgroundExtraction": config.backgroundExtraction,
            "extended": config.extended,
            "dwellSeconds": config.dwellSeconds,
        ]
        if config.route.needsWindow && !config.mode.hasWindow {
            result["skipped"] = "route needs a window"
            return result
        }
        let observer = WebViewObserver(uploadFile: uploadFile)
        let settings = WebViewSettings(
            schedulingPolicy: config.schedulingPolicy,
            disablesOcclusionDetection: config.mode.disablesOcclusionDetection,
            enablesBackgroundTextExtraction: config.backgroundExtraction
        )
        let webView = makeWebView(settings, observer: observer)
        let window = makeHostWindow(for: config.mode, containing: webView)
        defer { tearDown(window: window, webView: webView) }

        let activationsBefore = focusWatch.activationCount
        let frontmostBefore = FocusWatch.frontmostProcessID()
        guard await observer.load(webView, html: fixtureHTML, baseURL: baseURL, timeout: 10) else {
            result["error"] = "fixture did not load"
            return result
        }
        result["windowFrame"] = window.map { NSStringFromRect($0.frame) } ?? NSNull()
        result["windowIsVisible"] = window?.isVisible ?? false
        if config.dwellSeconds > 0 {
            result["processAfterLoad"] = webContentProcessState(for: webView)
            await pause(milliseconds: config.dwellSeconds * 1000)
            result["processAfterDwell"] = webContentProcessState(for: webView)
        }
        result.merge(await driveFixture(config, webView: webView, window: window, observer: observer)) { $1 }

        result["windowIsKey"] = window?.isKeyWindow ?? false
        result["appIsActive"] = NSApp.isActive
        result["appActivations"] = focusWatch.activationCount - activationsBefore
        result["frontmostChanged"] = FocusWatch.frontmostProcessID() != frontmostBefore
        result["onScreenWindows"] = ownOnScreenWindows()
        return result
    }

    private func driveFixture(
        _ config: TrialConfig,
        webView: WKWebView,
        window: NSWindow?,
        observer: WebViewObserver
    ) async -> [String: Any] {
        let probe = PageProbe(webView: webView)
        guard let driver = makeDriver(for: config.route, webView: webView, window: window, probe: probe) else {
            return ["error": "no driver for this route and mode"]
        }
        var steps = await baseSteps(driver, probe: probe, observer: observer)
        if config.extended {
            steps.merge(await extendedSteps(driver, probe: probe, observer: observer)) { $1 }
        }
        if let extractionDriver = driver as? TextExtractionDriver {
            steps["spiSummaries"] = extractionDriver.summaries
            steps["spiExtraction"] = extractionDriver.lastExtraction.map { String($0.prefix(4000)) } ?? NSNull()
        }
        return steps
    }

    private func baseSteps(_ driver: InputDriver, probe: PageProbe, observer: WebViewObserver) async -> [String: Any] {
        var steps: [String: Any] = [:]
        steps["pageBefore"] = await probe.report().jsonValue
        steps["cadence"] = await probe.cadence(milliseconds: 1000).jsonValue
        steps["click"] = await step(probe, observer) { await driver.click("clickTarget") }
        steps["type"] = await step(probe, observer) { await driver.type("Hi!", into: "textField") }
        steps["popup"] = await step(probe, observer) { await driver.click("popupTarget") }
        steps["fileChooser"] = await step(probe, observer) { await driver.click("fileInput") }
        steps["hover"] = await step(probe, observer) { await driver.hover("hoverTarget") }
        if let eventDriver = driver as? NSEventDriver {
            steps["hoverSimulateMouseMove"] = await step(probe, observer) {
                await eventDriver.hoverViaSimulateMouseMove("hoverTarget")
            }
        }
        return steps
    }

    /// The steps the feature-priority review asked for: a one-time-code field
    /// typed key by key and pasted, a select menu, a confirm() dialog, and for
    /// the SPI route a click by node identifier instead of by location.
    private func extendedSteps(_ driver: InputDriver, probe: PageProbe, observer: WebViewObserver) async -> [String: Any] {
        var steps: [String: Any] = [:]
        _ = await probe.run("document.querySelectorAll('.digit').forEach(d => { d.value = '' }); return true")
        steps["otpKeys"] = await step(probe, observer) { await driver.typeKeys("123456", startingAt: "otp0") }
        _ = await probe.run("document.querySelectorAll('.digit').forEach(d => { d.value = '' }); return true")
        steps["otpPaste"] = await step(probe, observer) { await driver.type("123456", into: "otp0") }
        steps["select"] = await step(probe, observer) { await driver.select("Bravo", in: "menu") }
        steps["confirm"] = await step(probe, observer) { await driver.click("confirmTarget") }
        if let extractionDriver = driver as? TextExtractionDriver {
            steps["clickByIdentifier"] = await step(probe, observer) {
                await extractionDriver.clickByIdentifier("clickTarget")
            }
        }
        return steps
    }

    /// Resets the page log, performs one action, waits for it to settle and
    /// reads back what the page and the delegates saw.
    private func step(
        _ probe: PageProbe,
        _ observer: WebViewObserver,
        action: () async -> String?
    ) async -> [String: Any] {
        _ = await probe.reset()
        observer.resetCounters()
        let note = await action()
        await pause(milliseconds: 400)
        return [
            "note": note ?? NSNull(),
            "page": await probe.report().jsonValue,
            "popupRequests": observer.popupRequests,
            "openPanelRequests": observer.openPanelRequests,
            "confirmRequests": observer.confirmRequests,
        ]
    }
}
