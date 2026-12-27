import Foundation
import WebKit

/// Input through WebKit's text-extraction SPI, the engine behind Safari 27's
/// agent tools. Events are dispatched inside the WebContent process, so no
/// window is involved.
///
/// Clicks and hovers go by location. Text input needs a node identifier, which
/// only a prior extraction can supply, so typing extracts first and looks up
/// the field by its accessible label.
@MainActor
final class TextExtractionDriver: InputDriver {
    private let webView: WKWebView
    private let probe: PageProbe
    /// The most recent extraction, kept so the results file can show what the SPI saw.
    private(set) var lastExtraction: String?
    private(set) var summaries: [String] = []

    /// Accessible labels in the fixture, used to find node identifiers.
    private static let labels = [
        "clickTarget": "SpikeClickTarget",
        "textField": "SpikeTextField",
        "popupTarget": "SpikePopupTarget",
        "fileInput": "SpikeFileInput",
        "hoverTarget": "SpikeHoverTarget",
        "otp0": "SpikeOtpDigit1",
        "menu": "SpikeMenu",
        "confirmTarget": "SpikeConfirmTarget",
    ]

    init(webView: WKWebView, probe: PageProbe) {
        self.webView = webView
        self.probe = probe
    }

    func click(_ elementID: String) async -> String? {
        guard let center = await probe.center(of: elementID) else { return "element center unavailable" }
        let interaction = _WKTextExtractionInteraction(action: .click)
        interaction.location = center
        return await perform(interaction)
    }

    func type(_ text: String, into elementID: String) async -> String? {
        if let note = await click(elementID) { return "focusing click failed: \(note)" }
        guard let identifier = await nodeIdentifier(for: elementID) else {
            return "no node identifier for \(elementID) in the extraction"
        }
        let interaction = _WKTextExtractionInteraction(action: .textInput)
        interaction.nodeIdentifier = identifier
        interaction.text = text
        interaction.replaceAll = true
        return await perform(interaction)
    }

    func hover(_ elementID: String) async -> String? {
        guard let center = await probe.center(of: elementID) else { return "element center unavailable" }
        let interaction = _WKTextExtractionInteraction(action: .hover)
        interaction.location = center
        return await perform(interaction)
    }

    /// The key-press action with no node identifier types into whatever has
    /// focus; a string that is not a key name is sent one key at a time.
    func typeKeys(_ text: String, startingAt elementID: String) async -> String? {
        if let note = await click(elementID) { return "focusing click failed: \(note)" }
        let interaction = _WKTextExtractionInteraction(action: .keyPress)
        interaction.text = text
        return await perform(interaction)
    }

    func select(_ option: String, in elementID: String) async -> String? {
        guard let identifier = await nodeIdentifier(for: elementID) else {
            return "no node identifier for \(elementID) in the extraction"
        }
        let interaction = _WKTextExtractionInteraction(action: .selectMenuItem)
        interaction.nodeIdentifier = identifier
        interaction.text = option
        return await perform(interaction)
    }

    /// Click by node identifier (found by accessible name), not by location:
    /// the route an agent takes after reading the page.
    func clickByIdentifier(_ elementID: String) async -> String? {
        guard let identifier = await nodeIdentifier(for: elementID) else {
            return "no node identifier for \(elementID) in the extraction"
        }
        let interaction = _WKTextExtractionInteraction(action: .click)
        interaction.nodeIdentifier = identifier
        return await perform(interaction)
    }

    private func perform(_ interaction: _WKTextExtractionInteraction) async -> String? {
        guard SPIGate.responds(webView, "_performInteraction:completionHandler:"),
              SPIGate.hasClass("_WKTextExtractionInteraction") else {
            return "SPI _performInteraction: missing"
        }
        let result = await awaitCallback(timeout: 5) { (done: @escaping (_WKTextExtractionInteractionResult) -> Void) in
            webView.offstagePerformInteraction(interaction) { done($0) }
        }
        guard let result else { return "interaction timed out" }
        if let summary = result.summary { summaries.append(summary) }
        if let error = result.error { return "interaction error: \(error.localizedDescription)" }
        return nil
    }

    /// Runs an extraction with interactive node identifiers and no filtering.
    func extract() async -> String? {
        guard SPIGate.responds(webView, "_extractDebugTextWithConfiguration:completionHandler:") else {
            return nil
        }
        let configuration = _WKTextExtractionConfiguration()
        configuration.outputFormat = .textTree
        configuration.nodeIdentifierInclusion = .interactive
        configuration.filterOptions = []
        let result = await awaitCallback(timeout: 8) { (done: @escaping (_WKTextExtractionResult) -> Void) in
            webView.offstageExtractDebugText(configuration) { done($0) }
        }
        lastExtraction = result?.textContent
        return lastExtraction
    }

    private func nodeIdentifier(for elementID: String) async -> String? {
        guard let label = Self.labels[elementID], let text = await extract() else { return nil }
        let line = text.split(separator: "\n").first { $0.contains(label) && $0.contains("uid=") }
        guard let line, let range = line.range(of: #"uid=([^\s,\]\)"']+)"#, options: .regularExpression) else {
            return nil
        }
        return String(line[range].dropFirst("uid=".count))
    }
}
