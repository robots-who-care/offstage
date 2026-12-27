import Foundation
import SPIGuard
import WebKit

/// The content world the vendored Playwright script runs in: private to the spike, with JS
/// handle creation on so refs can be held as `WKJSHandle`s.
@MainActor
enum ReaderWorld {
    static let world: WKContentWorld = {
        let configuration = WKContentWorld.Configuration()
        configuration.jsHandleCreationEnabled = true
        return WKContentWorld(configuration: configuration)
    }()
}

/// Playwright's injected script in the reader world.
@MainActor
struct PlaywrightReader {
    let page: PageHost
    let source: String

    /// Evaluates the bundle once per document. Returns the reply, with the wall time.
    func install() async throws -> [String: Any] {
        let (reply, ms) = try await Measure.timed {
            try await page.scripts.json(Scripts.installPlaywright(source: source), in: ReaderWorld.world)
        }
        var result = reply as? [String: Any] ?? [:]
        result["wallMs"] = ms
        return result
    }

    /// One AI-mode snapshot of the main frame.
    func snapshot() async throws -> (text: String, wallMs: Double, pageMs: Double, frames: Int) {
        let (reply, ms) = try await Measure.timed {
            try await page.scripts.json(Scripts.playwrightSnapshot, in: ReaderWorld.world, timeout: .seconds(60))
        }
        guard let object = reply as? [String: Any], let text = object["text"] as? String else {
            throw SpikeError.script("snapshot: \((reply as? [String: Any])?["error"] ?? "no text")")
        }
        return (text, ms, (object["ms"] as? Double ?? 0).rounded(toPlaces: 1), object["frames"] as? Int ?? 0)
    }
}

/// WebKit's text extraction through the guarded wrapper, with WebKit's filters off.
@MainActor
struct ExtractionReader {
    let page: PageHost

    enum Variant: String, CaseIterable {
        case treeInteractive = "tree-interactive"
        case treeAll = "tree-all-containers"
        case plainText = "plain-text"
        case markdown
        case markdownInteractive = "markdown-interactive"

        var request: ExtractionRequest {
            switch self {
            case .treeInteractive: ExtractionRequest(format: .textTree, nodeIdentifiers: .interactive)
            case .treeAll: ExtractionRequest(format: .textTree, nodeIdentifiers: .allContainers)
            case .plainText: ExtractionRequest(format: .plainText, nodeIdentifiers: .none)
            case .markdown: ExtractionRequest(format: .markdown, nodeIdentifiers: .none)
            case .markdownInteractive: ExtractionRequest(format: .markdown, nodeIdentifiers: .interactive)
            }
        }
    }

    /// One extraction; the result object also maps its node ids to handles.
    func extract(_ variant: Variant) async throws -> (result: TextExtraction, wallMs: Double) {
        let (result, ms) = try await Measure.timed {
            try await SPIWebView(page.webView).extractText(variant.request, timeout: .seconds(60))
        }
        return (result, ms)
    }
}
