import Foundation
import WebKit

/// A step of the launch probe. Each one gates one input route.
public enum LaunchProbeStep: String, CaseIterable, Sendable, Codable {
    /// One `_performInteraction` click on a button.
    case click
    /// One key press into a focused field.
    case keyPress = "key-press"
}

/// What one probe step found.
public struct LaunchProbeOutcome: Sendable, Equatable, Codable {
    public enum Result: String, Sendable, Codable {
        /// The page saw the trusted event and its effect.
        case passed
        /// The call ran but the page did not see the expected effect, or the call failed.
        case failed
        /// The step could not run: a symbol it needs is unavailable, or setup failed.
        case skipped
    }

    public let step: LaunchProbeStep
    public let result: Result
    public let detail: String
    /// True when `OFFSTAGE_SPI_PROBE_FAIL` sabotaged the step.
    public let wasForcedToFail: Bool
    public let milliseconds: Int
}

/// Proves the input routes work before anything relies on them: a selector can exist and still
/// do nothing after a macOS update. The probe loads an in-memory page into a windowless web
/// view (nothing is ever on screen), sends one SPI click and one SPI key press, and reads back
/// what the page saw. A failed step marks its route unavailable through `SPIRegistry`.
///
/// `OFFSTAGE_SPI_PROBE_FAIL=click,key-press` (or `all`) sabotages steps for testing: the click
/// goes to an empty spot and the key press goes to an unfocused page, so the real detection
/// path reports the failure.
@MainActor
public enum LaunchProbe {
    /// The environment variable that forces probe steps to fail.
    public static let forcedFailureVariable = "OFFSTAGE_SPI_PROBE_FAIL"

    /// The steps `OFFSTAGE_SPI_PROBE_FAIL` names.
    public static func forcedFailures(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Set<LaunchProbeStep> {
        let entries = (environment[forcedFailureVariable] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if entries.contains("all") { return Set(LaunchProbeStep.allCases) }
        return Set(entries.compactMap(LaunchProbeStep.init(rawValue:)))
    }

    /// Runs every step, records the outcomes in `SPIRegistry` and returns them.
    @discardableResult
    public static func run(forcing forcedFailures: Set<LaunchProbeStep> = forcedFailures()) async -> [LaunchProbeOutcome] {
        let outcomes = await ProbeSession.run(forcing: forcedFailures)
        SPIRegistry.record(outcomes)
        return outcomes
    }

    /// The probe web view's configuration. It is the one product web view not made by the engine's factory, so it gets
    /// WebKit's DOM paste requests switched off here (ofs-vhe.34, `DOMPasteGate`) like every other web view. The probe's
    /// fixed page never reads the clipboard; if the switch is unavailable, the gate's context-menu backstop, which the app
    /// installs before the probe, stands alone and the gate's status says so, so the probe itself does not fail over it.
    static func webViewConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        try? DOMPasteGate.turnOffRequests(in: configuration.preferences)
        return configuration
    }
}

/// One probe run: the web view, the fixture and the two steps.
@MainActor
private final class ProbeSession: NSObject, WKNavigationDelegate {
    /// A button and a field at fixed places, each recording only trusted events.
    private static let fixture = """
    <!doctype html><meta charset="utf-8"><title>Offstage launch probe</title>
    <body style="margin:0">
    <button id="target" style="position:absolute;left:20px;top:20px;width:120px;height:40px">Probe</button>
    <input id="field" aria-label="Probe field" style="position:absolute;left:20px;top:80px;width:120px;height:30px">
    <script>
    window.offstageProbe = { clicked: false, keyDown: false };
    target.addEventListener('click', e => { if (e.isTrusted) offstageProbe.clicked = true; });
    field.addEventListener('keydown', e => { if (e.isTrusted) offstageProbe.keyDown = true; });
    </script>
    """
    private static let buttonCenter = CGPoint(x: 80, y: 40)
    private static let emptySpot = CGPoint(x: 360, y: 260)
    private static let probeKey = "k"

    private let webView: WKWebView
    private var loadFinished: (@Sendable (Bool) -> Void)?

    private override init() {
        // Usually the app's first web view: WebKit's text checker reads its settings then (ofs-vhe.11).
        TextSubstitution.disableForProcess()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: LaunchProbe.webViewConfiguration())
        super.init()
        webView.navigationDelegate = self
    }

    static func run(forcing forcedFailures: Set<LaunchProbeStep>) async -> [LaunchProbeOutcome] {
        let session = ProbeSession()
        if let setupProblem = await session.loadFixture() {
            return LaunchProbeStep.allCases.map {
                LaunchProbeOutcome(step: $0, result: .skipped, detail: setupProblem,
                                   wasForcedToFail: forcedFailures.contains($0), milliseconds: 0)
            }
        }
        var outcomes: [LaunchProbeOutcome] = []
        for step in LaunchProbeStep.allCases {
            outcomes.append(await session.measure(step, isForcedToFail: forcedFailures.contains(step)))
        }
        return outcomes
    }

    // MARK: Setup

    /// Loads the fixture. Returns a reason when the probe cannot run at all.
    private func loadFixture() async -> String? {
        do {
            try SPIConfiguration.enableTextExtraction(in: webView.configuration.preferences)
        } catch {
            return "text extraction cannot be enabled: \(error)"
        }
        do {
            let didLoad: Bool = try await awaitCallback("probe fixture load", timeout: .seconds(5)) { done in
                loadFinished = done
                webView.loadHTMLString(Self.fixture, baseURL: URL(string: "https://probe.offstage.invalid/"))
            }
            return didLoad ? nil : "the fixture failed to load"
        } catch {
            return "\(error)"
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { loadFinished?(true) }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        MainActor.assumeIsolated { loadFinished?(false) }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        MainActor.assumeIsolated { loadFinished?(false) }
    }

    // MARK: Steps

    private func measure(_ step: LaunchProbeStep, isForcedToFail: Bool) async -> LaunchProbeOutcome {
        let started = ContinuousClock.now
        let (result, detail) = await perform(step, isForcedToFail: isForcedToFail)
        let elapsed = ContinuousClock.now - started
        return LaunchProbeOutcome(step: step, result: result, detail: detail, wasForcedToFail: isForcedToFail,
                                  milliseconds: Int(elapsed.seconds * 1000))
    }

    private func perform(_ step: LaunchProbeStep, isForcedToFail: Bool) async -> (LaunchProbeOutcome.Result, String) {
        let feature: SPIFeature = step == .click ? .interactionClick : .interactionKeyPress
        let problems = SPIRegistry.availability.symbolProblems(for: feature)
        guard problems.isEmpty else { return (.skipped, problems.joined(separator: "; ")) }
        do {
            switch step {
            case .click: return try await probeClick(isForcedToFail: isForcedToFail)
            case .keyPress: return try await probeKeyPress(isForcedToFail: isForcedToFail)
            }
        } catch {
            return (.failed, "\(error)")
        }
    }

    private func probeClick(isForcedToFail: Bool) async throws(SPIError) -> (LaunchProbeOutcome.Result, String) {
        let location = isForcedToFail ? Self.emptySpot : Self.buttonCenter
        _ = try await SPIWebView(webView).perform(InteractionRequest(action: .click, location: location), timeout: .seconds(3))
        let clicked = try await pageFlag("offstageProbe.clicked")
        return clicked ? (.passed, "the page saw a trusted click") : (.failed, "the page saw no trusted click")
    }

    private func probeKeyPress(isForcedToFail: Bool) async throws(SPIError) -> (LaunchProbeOutcome.Result, String) {
        let focusScript = isForcedToFail ? "document.activeElement?.blur(); return true" : "field.focus(); return true"
        _ = try await pageFlag(focusScript, isStatement: true)
        _ = try await SPIWebView(webView).perform(InteractionRequest(action: .keyPress, text: Self.probeKey), timeout: .seconds(3))
        let typed = try await pageFlag("offstageProbe.keyDown && field.value === '\(Self.probeKey)'")
        return typed ? (.passed, "the field got a trusted keydown and its value") : (.failed, "the field saw no trusted key press")
    }

    /// Evaluates `expression` (or a statement body) in the page and returns it as a Bool.
    private func pageFlag(_ script: String, isStatement: Bool = false) async throws(SPIError) -> Bool {
        let body = isStatement ? script : "return Boolean(\(script))"
        return try await awaitCallback("probe page check", timeout: .seconds(2)) { done in
            webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
                done((try? result.get()) as? Bool ?? false)
            }
        }
    }
}
