import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The primary input route for one tab: trusted clicks, hover, scroll, paste-style text, key
/// presses and select choices through WebKit's text-extraction interaction SPI. Every event is
/// dispatched inside the WebContent process, so no window, key view or active app is involved.
///
/// **Secrets.** WebKit's summary ("Inserted text into input labeled ...") and error text can
/// quote what was typed. For `carriesSecret` actions they are discarded in this file: the result
/// is `ActionOutcome.filledSummary` or an error of the fixed form `fill failed: <category>`, and
/// nothing about the action is logged (this type has no logger on purpose). For ordinary actions
/// both go through `redact` first, so a registered secret that appears in them is replaced.
@MainActor
final class InputActor {
    private var webView: WKWebView

    init(webView: WKWebView) {
        self.webView = webView
    }

    /// Acts on `webView` from now on: the tab's view was replaced by the hosting switch (ofs-3jg.3).
    func rebind(to webView: WKWebView) {
        self.webView = webView
    }

    /// `menuChecked`: the caller has already judged whether the target opens a `<select>` menu, in the target's own
    /// frame (the point route, `ReaderBridge.pointer`; a key press at a ref or at a focus inside a frame), so
    /// `PickerRefusal`'s main-frame probe is skipped.
    func perform(_ action: PageAction, sensitivity: ActionSensitivity, redact: @Sendable (String) -> String,
                 timeout: Duration, menuChecked: Bool = false) async throws(EngineError) -> ActionOutcome {
        do {
            let summary = try await run(action, timeout: timeout, menuChecked: menuChecked)
            return ActionOutcome(summary: sensitivity == .carriesSecret ? ActionOutcome.filledSummary : summary.map(redact))
        } catch {
            throw sensitivity == .carriesSecret ? SecretActionFailure.reduced(error) : error.redacted(by: redact)
        }
    }

    // MARK: Running

    private func run(_ action: PageAction, timeout: Duration, menuChecked: Bool) async throws(EngineError) -> String? {
        guard SPIConfiguration.isTextExtractionSettingOn(in: webView.configuration.preferences, features: SPIFeatures.of(webView)) else {
            throw InputAttempt.routeCannot(.unavailable("text extraction on this web view"),
                                           .capabilityUnavailable("text extraction is not enabled on this web view"))
        }
        if !menuChecked { try await PickerRefusal.check(action, in: webView) }
        let deadline = ContinuousClock.now + timeout
        if case .select(let target, let value) = action { return try await select(target, value: value, deadline: deadline) }
        let plan = try InteractionPlan.make(for: action, viewport: webView.bounds.size)
        var summary: String?
        for request in plan.requests { summary = try await send(request, deadline: deadline) }
        if case .scroll = action { await awaitScrollSettled(deadline: deadline) }
        return summary
    }

    /// One key press of text entry per key (ofs-vhe.11, `ReaderBridge.enterText`), into the element that has the focus:
    /// text entry focuses the field from Offstage's private world and checks the focus before each key, so the request
    /// carries no node id (WebKit would focus the node again, which could undo the page's own focus moves). WebKit's
    /// summary quotes the key, so it is dropped here; a refusal or a missing key route reports that the SPI route cannot
    /// type, as `send` does.
    func typeKey(_ key: String, deadline: ContinuousClock.Instant) async throws(EngineError) {
        guard SPIConfiguration.isTextExtractionSettingOn(in: webView.configuration.preferences, features: SPIFeatures.of(webView)) else {
            throw InputAttempt.routeCannot(.unavailable("text extraction on this web view"),
                                           .capabilityUnavailable("text extraction is not enabled on this web view"))
        }
        _ = try await send(InteractionRequest(action: .keyPress, text: key), deadline: deadline)
    }

    /// Sends one request. For the input router (ofs-vhe.10): a missing feature is found before the request leaves, and a
    /// request WebKit refuses reached nothing, so both report that the SPI route cannot do the action; from the moment the
    /// request is handed to WebKit it counts as sent, so a timeout after it is never retried by another route.
    private func send(_ request: InteractionRequest, deadline: ContinuousClock.Instant) async throws(EngineError) -> String? {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw .timedOut(operation: "interaction") }
        do throws(SPIError) {
            try SPIFeatures.of(webView).require(request.feature)
        } catch {
            throw InputAttempt.routeCannot(.unavailable(request.feature.rawValue), EngineError(error))
        }
        try InputAttempt.checkSecretBinding()
        let sentBefore = InputAttempt.willSend()
        do {
            return try await SPIWebView(webView).perform(request, timeout: remaining).summary
        } catch {
            guard case .webKitFailure = error else { throw EngineError(error) }
            throw InputAttempt.routeCannot(.refusedByWebKit, EngineError(error), afterSending: sentBefore)
        }
    }

    /// WebKit reports a scroll as done before the page has finished moving (the offset reaches its
    /// target a few hundred milliseconds later), so wait for the main frame's offset to hold still
    /// for two samples. Scrollers inside the page are not watched; the settle wait covers them. A
    /// canceled action (its caller gone, or cut short by a dialog) stops waiting.
    private func awaitScrollSettled(deadline: ContinuousClock.Instant) async {
        var previous: [Double]?
        while ContinuousClock.now < deadline, !Task.isCancelled {
            let offset = try? await webView.callAsyncJavaScript(ScriptSourceTap.sent("return [scrollX, scrollY]"), arguments: [:], in: nil,
                                                               contentWorld: WebViewFactory.agentWorld) as? [Double]
            if let offset, offset == previous { return }
            previous = offset
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    // MARK: Select

    /// Picks the option with `selectMenuItem`, then tells the page with `input` and `change` from
    /// the agent's isolated world. `selectMenuItem` alone changes the value and fires nothing
    /// (harness/fixtures/notes/select-change.md), and the select is never clicked: a click
    /// would open the native menu. The option is found by the reader's rule (`offstageReader.matchOption`: by value, else
    /// by trimmed label; ofs-6kw, ofs-pel), so a text that names none, a disabled one or several fails as at a ref, and the
    /// matched option is made the selected one by its index when WebKit took another with its value.
    private func select(_ target: ElementTarget, value: String, deadline: ContinuousClock.Instant) async throws(EngineError) -> String? {
        let request = try InteractionPlan.make(for: .select(target, value: value), viewport: webView.bounds.size).requests[0]
        let marker = try await markElement(node: request.nodeIdentifier)
        let result: Result<String?, EngineError>
        do {
            result = .success(try await choose(value, with: request, marker: marker, deadline: deadline))
        } catch {
            result = .failure(error)
        }
        await ElementMarker.removeMarker(marker, in: webView)
        return try result.get()
    }

    private func choose(_ wanted: String, with request: InteractionRequest, marker: String,
                        deadline: ContinuousClock.Instant) async throws(EngineError) -> String? {
        guard let answer = try await script(Script.findOption, ["marker": marker, "wanted": wanted]) as? [String: Any] else {
            throw .actionFailed("the select is not in the page's current snapshot")
        }
        if answer["status"] as? String == "not-select" { throw SelectRules.notASelect }
        let option = try ReaderOptionMatch.require(answer, wanted: wanted)
        var chosen = request
        chosen.text = option.value
        let summary = try await send(chosen, deadline: deadline)
        _ = try await script(Script.announceChange, ["marker": marker, "chosen": option.value, "index": option.index,
                                                     "before": option.selectedBefore])
        return summary
    }

    private func markElement(node: String?) async throws(EngineError) -> String {
        try await ElementMarker.mark(node: node, in: webView, unresolved: "the select is not in the page's current snapshot")
    }

    private func script(_ body: String, _ arguments: [String: Any]) async throws(EngineError) -> Any? {
        var arguments = arguments
        let marker = arguments.removeValue(forKey: "marker") as? String ?? ""
        return try await ElementMarker.run(body, marker: marker, extra: arguments, in: webView)
    }

    private enum Script {
        /// The reader's answer for the marked select (the reader installed first in a frame that lacks it): null when the
        /// mark is gone, `not-select` for another element.
        @MainActor static var findOption: String {
            """
            if (!element) return null;
            if (element.tagName !== 'SELECT') return { status: 'not-select' };
            if (!(globalThis.\(ReaderScript.globalName) && globalThis.\(ReaderScript.globalName).version === \(ReaderScript.version))) {
            \(ReaderScript.source)
            }
            return \(ReaderScript.globalName).matchOption(element, wanted);
            """
        }

        /// After WebKit's choice by value: the option at `index` made the selected one when WebKit took another with the
        /// same value (as `ReaderBridge.Script.announce` does), then `input` and `change`.
        static let announceChange = """
            const match = element.options[index];
            if (match && match.value === chosen) {
              if (!element.multiple) {
                if (element.selectedIndex !== index) element.selectedIndex = index;
              } else if (!match.selected) {
                for (const option of Array.from(element.options)) {
                  if (option !== match && option.selected && option.value === chosen && !before.includes(option.index)) option.selected = false;
                }
                match.selected = true;
              }
            }
            element.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
            element.dispatchEvent(new Event('change', { bubbles: true }));
            return true;
            """

    }
}

extension EngineError {
    /// The error with every free-text payload passed through `redact` (ordinary actions here; the agent's script in
    /// `WebKitEngine.evaluate`).
    func redacted(by redact: (String) -> String) -> EngineError {
        switch self {
        case .actionFailed(let message): .actionFailed(redact(message))
        case .scriptFailed(let message): .scriptFailed(redact(message))
        case .invalidRequest(let message): .invalidRequest(redact(message))
        case .capabilityUnavailable(let message, let gap): .capabilityUnavailable(redact(message), gap: gap)
        case .scriptException(let exception): .scriptException(exception.redacted(by: redact))
        case .optionMismatch(let miss): .optionMismatch(miss.redacted(by: redact))
        default: self
        }
    }
}
