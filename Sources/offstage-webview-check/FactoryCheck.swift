import Foundation
import OffstageEngine
@_spi(Check) import WebKitEngine

/// What the page itself reports about the browser, read in the page.
struct PageIdentity: Codable, Equatable {
    var userAgent: String
    var webdriver: Bool
    var visibilityState: String
}

struct CorpusPageResult: Codable {
    var path: String
    var title: String?
    var textLength: Int
    var passed: Bool
}

/// The whole result, as printed.
struct FactoryReport: Codable {
    var expectedApplicationName: String
    var hidden: PageIdentity?
    var live: PageIdentity?
    var hiddenAgain: PageIdentity?
    var corpus: [CorpusPageResult] = []
    var windowsHidden: WindowAuditResult?
    var windowsLive: WindowAuditResult?
    var failures: [String] = []
    var passed: Bool { failures.isEmpty }
}

/// Five varied fixture pages that need no clicks (no pickers, dialogs, popups or audio). The
/// recorded local corpus (ofs-0ry.15) did not exist yet when this check was written.
let corpusPaths = ["/frame.html", "/targeting.html", "/delayed.html", "/states.html", "/login.html"]

/// Drives a real WebKitEngine session through both hosting modes against the fixture server.
@MainActor
struct FactoryCheck {
    let engine: WebKitEngine
    let baseURL: URL

    func run() async throws -> FactoryReport {
        var report = FactoryReport(expectedApplicationName: SafariReference.expectedApplicationName())
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let url = baseURL.appendingPathComponent("/inputs.html")

        report.hidden = try await identity(after: .url(url), in: tab)
        WindowAudit.abortIfOnDisplay(during: "hidden navigation")
        report.windowsHidden = WindowAudit.measure()
        report.corpus = try await readCorpus(in: tab)

        try await engine.setHostingMode(.live, for: session)
        WindowAudit.abortIfOnDisplay(during: "live hosting")
        report.live = try await identity(after: .reload, in: tab)
        report.windowsLive = WindowAudit.measure()
        WindowAudit.abortIfOnDisplay(during: "live navigation")

        try await engine.setHostingMode(.hidden, for: session)
        report.hiddenAgain = try await identity(after: .reload, in: tab)
        try await engine.unload(session, depth: .releasePages)
        report.failures = FactoryVerdict.failures(in: report)
        return report
    }

    private func identity(after target: NavigationTarget, in tab: TabID) async throws -> PageIdentity {
        _ = try await engine.navigate(tab, to: target, timeout: .seconds(15))
        let script = "return { userAgent: navigator.userAgent, webdriver: navigator.webdriver, visibilityState: document.visibilityState }"
        let value = try await engine.evaluate(script, arguments: [:], in: tab, timeout: .seconds(5))
        guard case .object(let fields) = value, case .string(let agent)? = fields["userAgent"],
              case .bool(let webdriver)? = fields["webdriver"], case .string(let state)? = fields["visibilityState"]
        else { throw CheckError("unexpected identity value \(value)") }
        return PageIdentity(userAgent: agent, webdriver: webdriver, visibilityState: state)
    }

    private func readCorpus(in tab: TabID) async throws -> [CorpusPageResult] {
        var results: [CorpusPageResult] = []
        for path in corpusPaths {
            _ = try await engine.navigate(tab, to: .url(baseURL.appendingPathComponent(path)), timeout: .seconds(15))
            let content = try await engine.read(tab, as: .text, timeout: .seconds(10))
            let isReadable = !content.body.isEmpty && content.title?.isEmpty == false && content.url?.path == path
            results.append(CorpusPageResult(path: path, title: content.title, textLength: content.body.count, passed: isReadable))
        }
        return results
    }
}

struct CheckError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
