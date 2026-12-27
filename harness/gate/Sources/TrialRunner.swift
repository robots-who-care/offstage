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
    /// Longest time to leave the loaded page hidden and untouched before any
    /// input. The dwell stops as soon as WebKit reports the process suspended;
    /// 0 means no dwell.
    let dwellCapSeconds: Int
}

/// Runs one trial: builds a fresh web view in the requested host, drives the
/// fixture through the requested route and records what the page and the
/// system saw.
@MainActor
final class TrialRunner {
    private let fixtureHTML: String
    private let uploadFile: URL
    private let focusWatch: FocusWatch
    private let displayWatch: DisplayWatch
    private var sampler: WindowSampler?
    private let baseURL = URL(string: "https://fixture.offstage.test/")!

    init(fixtureHTML: String, uploadFile: URL, focusWatch: FocusWatch, displayWatch: DisplayWatch) {
        self.fixtureHTML = fixtureHTML
        self.uploadFile = uploadFile
        self.focusWatch = focusWatch
        self.displayWatch = displayWatch
    }

    func run(_ config: TrialConfig) async -> [String: Any] {
        var result: [String: Any] = [
            "mode": config.mode.rawValue,
            "route": config.route.rawValue,
            "policy": config.policyName,
            "forcesActiveApp": config.forcesActiveApp,
            "backgroundExtraction": config.backgroundExtraction,
            "extended": config.extended,
            "dwellCapSeconds": config.dwellCapSeconds,
        ]
        if config.route.needsWindow && !config.mode.hasWindow {
            result["skipped"] = "route needs a window"
            return result
        }
        let displayEventMark = displayWatch.eventCount
        let activeSampler = WindowSampler(displayWatch: displayWatch)
        sampler = activeSampler
        // The control mode shows a window on purpose; every other mode must never be seen.
        if config.mode != .visible { activeSampler.begin() }
        defer {
            activeSampler.end()
            sampler = nil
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

        activeSampler.currentStep = "load"
        let activationsBefore = focusWatch.activationCount
        let resignationsBefore = focusWatch.resignationCount
        let frontmostBefore = FocusWatch.frontmostProcessID()
        guard await observer.load(webView, html: fixtureHTML, baseURL: baseURL, timeout: 10) else {
            result["error"] = "fixture did not load"
            return result
        }
        result["windowFrame"] = window.map { NSStringFromRect($0.frame) } ?? NSNull()
        result["windowIsVisible"] = window?.isVisible ?? false
        if config.dwellCapSeconds > 0 {
            result["processAfterLoad"] = webContentProcessState(for: webView)
            let dwell = await dwellUntilSuspended(webView, capSeconds: config.dwellCapSeconds)
            result["processAfterDwell"] = dwell.state
            result["dwellSeconds"] = dwell.elapsed
            result["dwellHitCap"] = dwell.hitCap
        }
        result.merge(await driveFixture(config, webView: webView, window: window, observer: observer)) { $1 }

        result["windowIsKey"] = window?.isKeyWindow ?? false
        result["appIsActive"] = NSApp.isActive
        result["appActivations"] = focusWatch.activationCount - activationsBefore
        result["appResignations"] = focusWatch.resignationCount - resignationsBefore
        if config.forcesActiveApp { result["activeAppOverride"] = "gate-global" }
        // Another app coming to the front is the user working, not a steal;
        // only this process becoming frontmost counts.
        let frontmostAfter = FocusWatch.frontmostProcessID()
        result["frontmostChanged"] = frontmostAfter != frontmostBefore
        result["frontmostBecameSelf"] = frontmostAfter == ProcessInfo.processInfo.processIdentifier
            && frontmostBefore != frontmostAfter
        result["windowFrameAfter"] = window.map { NSStringFromRect($0.frame) } ?? NSNull()
        result["onScreenWindows"] = ownOnScreenWindows()
        result["displayEventsDuringTrial"] = displayWatch.events(since: displayEventMark)
        result["displaysAtEnd"] = currentDisplays()
        activeSampler.end()
        result["windowSamples"] = activeSampler.sampleCount
        if let violation = activeSampler.violation { result["windowViolation"] = violation }
        result["frontmostBefore"] = FocusWatch.frontmostName(frontmostBefore)
        result["frontmostAfter"] = FocusWatch.frontmostName(frontmostAfter)
        return result
    }

    /// Polls the WebContent process state every 250 ms and stops at the first
    /// "suspended" reading, or at the cap.
    private func dwellUntilSuspended(
        _ webView: WKWebView,
        capSeconds: Int
    ) async -> (state: [String: Any], elapsed: Double, hitCap: Bool) {
        let start = Date()
        var state = webContentProcessState(for: webView)
        sampler?.currentStep = "dwell"
        while (state["state"] as? String) != "suspended", sampler?.violation == nil {
            if Date().timeIntervalSince(start) >= Double(capSeconds) {
                return (state, Date().timeIntervalSince(start), true)
            }
            await pause(milliseconds: 250)
            state = webContentProcessState(for: webView)
        }
        return (state, Date().timeIntervalSince(start), false)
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
        steps["click"] = await step("click", probe, observer) { await driver.click("clickTarget") }
        steps["type"] = await step("type", probe, observer) { await driver.type("Hi!", into: "textField") }
        steps["popup"] = await step("popup", probe, observer) { await driver.click("popupTarget") }
        steps["fileChooser"] = await step("fileChooser", probe, observer) { await driver.click("fileInput") }
        steps["hover"] = await step("hover", probe, observer) { await driver.hover("hoverTarget") }
        if let eventDriver = driver as? NSEventDriver {
            steps["hoverSimulateMouseMove"] = await step("hoverSimulateMouseMove", probe, observer) {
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
        steps["otpKeys"] = await step("otpKeys", probe, observer) { await driver.typeKeys("123456", startingAt: "otp0") }
        _ = await probe.run("document.querySelectorAll('.digit').forEach(d => { d.value = '' }); return true")
        steps["otpPaste"] = await step("otpPaste", probe, observer) { await driver.type("123456", into: "otp0") }
        steps["select"] = await step("select", probe, observer) { await driver.select("Bravo", in: "menu") }
        steps["confirm"] = await step("confirm", probe, observer) { await driver.click("confirmTarget") }
        if let extractionDriver = driver as? TextExtractionDriver {
            steps["clickByIdentifier"] = await step("clickByIdentifier", probe, observer) {
                await extractionDriver.clickByIdentifier("clickTarget")
            }
        }
        return steps
    }

    /// Resets the page log, performs one action, waits for it to settle and
    /// reads back what the page and the delegates saw.
    private func step(
        _ name: String,
        _ probe: PageProbe,
        _ observer: WebViewObserver,
        action: () async -> String?
    ) async -> [String: Any] {
        guard sampler?.violation == nil else {
            return ["note": "not run: a window was on a display, the run is aborted"]
        }
        sampler?.currentStep = name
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
