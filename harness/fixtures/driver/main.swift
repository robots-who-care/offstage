import AppKit
import WebKit

// Fixture driver: loads every case from cases.json in a hidden WKWebView,
// runs its action list through the text-extraction SPI and writes each case's
// observed report as JSON. Compiled together with harness/lib/hidden-input (spike 1's
// sources minus its main.swift) and harness/lib/spi, which are read-only here.

struct DriverOptions {
    var casesPath = ""
    var outputPath = ""
    var origins = ["http://127.0.0.1:18461", "http://localhost:18462"]
    var mode = HostingMode.offscreenNoOcclusion
    var onlyIDs: Set<String> = []
}

func driverFail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("fixture-driver: \(message)\n".utf8))
    exit(2)
}

func parseOptions(_ arguments: [String]) -> DriverOptions {
    var options = DriverOptions()
    var iterator = arguments.dropFirst().makeIterator()
    while let flag = iterator.next() {
        let value = iterator.next() ?? ""
        switch flag {
        case "--cases": options.casesPath = value
        case "--out": options.outputPath = value
        case "--origins": options.origins = value.split(separator: ",").map(String.init)
        case "--mode":
            guard let mode = HostingMode(rawValue: value) else { driverFail("unknown mode \(value)") }
            options.mode = mode
        case "--only": options.onlyIDs = Set(value.split(separator: ",").map(String.init))
        default: driverFail("unknown option \(flag)")
        }
    }
    if options.casesPath.isEmpty || options.outputPath.isEmpty { driverFail("--cases and --out are required") }
    if options.origins.count != 2 { driverFail("--origins needs two comma-separated origins") }
    return options
}

func loadCases(_ path: String, only: Set<String>) -> [[String: Any]] {
    guard let data = FileManager.default.contents(atPath: path),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let cases = root["cases"] as? [[String: Any]] else { driverFail("cannot read cases from \(path)") }
    return only.isEmpty ? cases : cases.filter { only.contains($0["id"] as? String ?? "") }
}

@MainActor
func makeCaseWebView(observer: FixtureObserver, policy: WKPreferences.InactiveSchedulingPolicy) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.preferences.inactiveSchedulingPolicy = policy
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    if configuration.preferences.responds(to: NSSelectorFromString("_setTextExtractionEnabled:")) {
        configuration.preferences._textExtractionEnabled = true
    }
    let webView = WKWebView(frame: NSRect(origin: .zero, size: viewportSize), configuration: configuration)
    webView.navigationDelegate = observer
    webView.uiDelegate = observer
    // The product's suppression, compiled from Sources/ (build-driver.zsh), on every case.
    NativePopupSuppression.install(on: webView)
    return webView
}

@MainActor
final class DriverDelegate: NSObject, NSApplicationDelegate {
    let options: DriverOptions
    private let visibleWindowWatch = VisibleWindowWatch()
    private let caseDeadline = CaseDeadline()
    init(options: DriverOptions) { self.options = options }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let output = await runAll()
            do {
                let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: URL(fileURLWithPath: options.outputPath))
            } catch { driverFail("cannot write results: \(error)") }
            exit(0)
        }
    }

    private func runAll() async -> [String: Any] {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-fixtures-\(getpid())")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let upload = scratch.appendingPathComponent("upload-fixture.txt")
        try? Data("offstage fixture upload\n".utf8).write(to: upload)
        let focusWatch = FocusWatch()
        caseDeadline.watch(limitSeconds: 60)
        var results: [[String: Any]] = []
        for testCase in loadCases(options.casesPath, only: options.onlyIDs) {
            let id = testCase["id"] as? String ?? "?"
            FileHandle.standardError.write(Data("case \(id)\n".utf8))
            caseDeadline.begin(id)
            var result = await runCase(testCase, upload: upload, scratch: scratch, focusWatch: focusWatch)
            await pause(milliseconds: 50)
            let audit = WindowAudit.snapshot()
            result["teardownAudit"] = ["leftoverHostWindows": audit.leftoverHostWindows, "windowServerWindows": audit.windowServerWindows,
                                       "appKitWindows": audit.appKitWindows, "childProcesses": audit.childProcesses]
            FileHandle.standardError.write(Data("audit \(id) \(audit.summary)\n".utf8))
            if ProcessInfo.processInfo.environment["FIXTURE_AUDIT_DETAIL"] != nil { WindowAudit.dump() }
            results.append(result)
            if !audit.isClean {
                FileHandle.standardError.write(Data("fixture-driver: host window leaked after \(id); aborting\n".utf8))
                exit(6)
            }
        }
        try? FileManager.default.removeItem(at: scratch)
        return [
            "mode": options.mode.rawValue, "policy": "suspend (default; a case can set \"policy\")",
            "webKitVersion": Bundle(for: WKWebView.self).infoDictionary?["CFBundleVersion"] ?? NSNull(),
            "cases": results,
        ]
    }

    private func expandedURL(_ template: String) -> URL? {
        URL(string: template.replacingOccurrences(of: "{o1}", with: options.origins[0])
                .replacingOccurrences(of: "{o2}", with: options.origins[1]))
    }

    private func runCase(_ testCase: [String: Any], upload: URL, scratch: URL, focusWatch: FocusWatch) async -> [String: Any] {
        let id = testCase["id"] as? String ?? "?"
        var result: [String: Any] = ["id": id]
        guard let template = testCase["url"] as? String, let url = expandedURL(template) else {
            result["error"] = "bad url"
            return result
        }
        let beforeUnloadPolicy = FixtureObserver.BeforeUnloadPolicy(rawValue: testCase["beforeunload_panel"] as? String ?? "leave") ?? .leave
        let observer = FixtureObserver(uploadFile: upload, downloadDirectory: scratch, beforeUnloadPolicy: beforeUnloadPolicy)
        let webView = makeCaseWebView(observer: observer, policy: schedulingPolicy(named: testCase["policy"] as? String))
        let window = makeFixtureHostWindow(for: options.mode, containing: webView)
        if options.mode.disablesOcclusionDetection,
           webView.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) {
            webView._windowOcclusionDetectionEnabled = false
        }
        defer {
            observer.closePopups(); tearDownFixtureWindow(window, webView: webView)
        }

        await clearServerMarks(for: url)
        let activationsBefore = focusWatch.activationCount
        visibleWindowWatch.start()
        defer { visibleWindowWatch.stop() }
        guard await observer.load(webView, url: url, timeout: 10) else {
            result["error"] = "page did not load: \(url) (\(observer.lastLoadError ?? "timed out"))"
            return result
        }
        await pause(milliseconds: 300)
        let popupGuard = PopupGuardProbe(webView: webView)
        if testCase["popup_guard"] as? String == "page-off" { await popupGuard.disablePageGuard() }
        let runner = ActionRunner(webView: webView, window: window, observer: observer, expandURL: { self.expandedURL($0) })
        await runner.run(testCase["actions"] as? [[String: Any]] ?? [])
        await pause(milliseconds: 300)

        let probe = PageProbe(webView: webView)
        result["report"] = await probe.run("return __fixture.report()").jsonValue
        var native = observer.nativeReport
        let marks = await serverMarks(for: url)
        native["serverMarks"] = marks
        native["serverMarkNames"] = marks.compactMap { $0["name"] as? String }
        native["driver"] = ["notes": runner.notes, "found": runner.found, "summaries": runner.interactionSummaries,
                            "extractions": runner.extractions]
        native["popupGuard"] = await popupGuard.report()
        result["native"] = native
        result["appActivations"] = focusWatch.activationCount - activationsBefore
        result["visibleToUser"] = !ownWindowsOverAnyDisplay().isEmpty
        result["visibleSightings"] = visibleWindowWatch.seen
        result["visibleDuringRun"] = !visibleWindowWatch.seen.isEmpty
        return result
    }

    private func schedulingPolicy(named name: String?) -> WKPreferences.InactiveSchedulingPolicy {
        switch name {
        case "none": return .none
        case "throttle": return .throttle
        default: return .suspend
        }
    }

    private func markTag(of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "tag" })?.value
    }

    /// Marks outlive a run on a long-lived server, so each case starts from none.
    private func clearServerMarks(for url: URL) async {
        guard let tag = markTag(of: url), let clearURL = URL(string: "\(options.origins[0])/api/marks-clear?tag=\(tag)") else { return }
        _ = try? await URLSession.shared.data(from: clearURL)
    }

    /// Rows the page left on the server with `/api/mark` under the URL's `tag=`, which survive
    /// navigation, unload and a closed page. Empty when the URL has no tag.
    private func serverMarks(for url: URL) async -> [[String: Any]] {
        guard let tag = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "tag" })?.value,
              let marksURL = URL(string: "\(options.origins[0])/api/marks?tag=\(tag)"),
              let (data, _) = try? await URLSession.shared.data(from: marksURL),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return rows.map { ["name": $0["name"] ?? "", "value": $0["value"] ?? ""] }
    }
}

let options = parseOptions(CommandLine.arguments)
AlertBeepSuppression.install()
MainActor.assumeIsolated {
    PopupSafetyNet.install()
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let delegate = DriverDelegate(options: options)
    application.delegate = delegate
    application.run()
}
