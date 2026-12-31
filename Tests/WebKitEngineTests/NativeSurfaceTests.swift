import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Native UI surfaces (ofs-5uz.15; docs/architecture.md, "Native UI surfaces"): every native surface a hidden page can ask
/// for reaches a delegate or a gate, is answered by policy, and is reported to the agent as a page notice tied to its tab,
/// on `native-ui.html`, in hidden and live hosting, on the SPI route and, where a page's own handler raises the surface,
/// on the script route.
///
/// Safety, in this order: `NativePopupSuppression` is installed by the factory before any page loads (the rig checks the
/// menu gate before anything is clicked); the print backstop (`PrintGate`) is checked in place before any test lets a page
/// call `window.print()`; a sentinel samples this process's on-screen windows every 10 ms from a background queue for the
/// whole of every test and exits the process (status 3) at the first sighting, as the harness watchdogs do, even while the
/// main thread is held. Each test ends with no window visible (a live session's host window is ordered in, transparent and
/// far off every display; the sentinel's alpha test covers it), no panel, no color panel, no modal session, no print
/// operation, no menu tracking, no beep and the app not active. The tests with a live case run alone (`.runsAlone`): the
/// live host window is ordered in, so other suites' "no window visible" checks would see it. Never here: getUserMedia, geolocation, WebAuthn,
/// notifications, fullscreen requests, clipboard reads, or any panel opened by the test.
@MainActor
@Suite("Native UI surfaces", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct NativeSurfaceTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    // MARK: Sentinel

    /// Samples this process's windows on screen from a background queue, and ends the process at the first one.
    final class ScreenSentinel: Sendable {
        private final class Tally: Sendable {
            let value = Mutex(0)
        }

        nonisolated(unsafe) private let timer: DispatchSourceTimer
        private let tally = Tally()

        init(label: String) {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            self.timer = timer
            let tally = tally
            timer.schedule(deadline: .now(), repeating: .milliseconds(10))
            timer.setEventHandler {
                let seen = Self.ownWindowsOnScreen()
                if !seen.isEmpty {
                    FileHandle.standardError.write(Data("NATIVE-UI-ABORT \(label): \(seen) on screen; exiting\n".utf8))
                    exit(3)
                }
                tally.value.withLock { $0 += 1 }
            }
            timer.resume()
        }

        /// Samples taken so far.
        var samples: Int { tally.value.withLock { $0 } }

        func stop() { timer.cancel() }

        /// RunGuard's test (Sources/offstage-refs): a window of this process on screen below the status bar level and not
        /// transparent. A live session's host window is ordered in at alpha 0, so it is not counted.
        nonisolated static func ownWindowsOnScreen() -> [String] {
            let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
            let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            return listed.compactMap { window in
                guard (window[kCGWindowOwnerPID as String] as? Int32) == getpid(),
                      (window[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel,
                      (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { return nil }
                return "window \(window[kCGWindowNumber as String] as? Int ?? -1) \(window[kCGWindowBounds as String] ?? "")"
            }
        }
    }

    // MARK: Rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        let hosting: HostingMode
        let sentinel: ScreenSentinel
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let printRefusals = PrintGate.refusedCount
        var origin: String { "http://127.0.0.1:\(server.port)" }

        /// The center of the element with this id, in the web view's coordinates.
        func center(_ id: String) async throws -> ElementTarget {
            let value = try await view.callAsyncJavaScript(
                "const r = document.getElementById(id).getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]",
                arguments: ["id": id], in: nil, contentWorld: WebViewFactory.agentWorld) as? [Double] ?? [0, 0]
            return .point(x: value[0], y: value[1])
        }

        @discardableResult
        func click(_ id: String) async throws -> ActionOutcome {
            try await engine.perform(.click(try await center(id)), in: tab, timeout: .seconds(10))
        }

        /// A page-world value as JSON text.
        func page(_ expression: String) async throws -> String? {
            try await view.callAsyncJavaScript("return JSON.stringify(\(expression))", arguments: [:], in: nil, contentWorld: .page) as? String
        }

        func state(_ key: String) async throws -> String? { try await page("__fixture.get('\(key)')") }

        /// The ref of the read's line named `name`, from a fresh read.
        func ref(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) async throws -> String {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil }?.ref,
                                "no line \"\(name)\" with a ref in \(held.lines.compactMap { $0.ref == nil ? nil : "\($0.role) \($0.name)" })",
                                sourceLocation: sourceLocation)
        }

        /// The surface notices queued since the last take, with every other notice.
        func take() async throws -> (surfaces: [SurfaceRefusal], others: [PageNotice]) {
            let notices = try await engine.takePageNotices(in: session)
            var surfaces: [SurfaceRefusal] = []
            var others: [PageNotice] = []
            for event in notices.events {
                if case .surfaceRefused(let refusal) = event { surfaces.append(refusal) } else { others.append(event) }
            }
            return (surfaces, others)
        }

        /// Surface notices gathered over several takes until `done` holds or `limit` passes, repeats merged as the
        /// session merges them within one take.
        func surfaces(until done: ([SurfaceRefusal]) -> Bool, limit: Duration = .seconds(5)) async throws -> [SurfaceRefusal] {
            let deadline = ContinuousClock.now + limit
            var gathered: [SurfaceRefusal] = []
            while true {
                for refusal in try await take().surfaces {
                    if let index = gathered.firstIndex(where: { refusal.isRepeat(of: $0) }) {
                        gathered[index].count += refusal.count
                    } else {
                        gathered.append(refusal)
                    }
                }
                if done(gathered) || ContinuousClock.now >= deadline { return gathered }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        /// Nothing reached AppKit's screen or the user: checked after every step and at the end.
        func checkNothingShown(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(ScreenSentinel.ownWindowsOnScreen().isEmpty, "\(step): a window on screen", sourceLocation: sourceLocation)
            let visible = NSApp.windows.filter { $0.isVisible && !($0 is NativePopupSuppression.HostWindow && $0.alphaValue == 0) }
            #expect(visible.isEmpty, "\(step): visible \(visible)", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "\(step): a panel was made", sourceLocation: sourceLocation)
            #expect(!NSColorPanel.sharedColorPanelExists, "\(step): the color panel was made", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, "\(step): a modal session", sourceLocation: sourceLocation)
            #expect(NSPrintOperation.current == nil, "\(step): a print operation ran", sourceLocation: sourceLocation)
            #expect(PrintGate.refusedCount == printRefusals, "\(step): the print backstop had to refuse", sourceLocation: sourceLocation)
            #expect(menus.trackingStarts == 0, "\(step): a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, "\(step): the menu safety net fired", sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, "\(step): the app became active", sourceLocation: sourceLocation)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "\(step): the page beeped", sourceLocation: sourceLocation)
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            checkNothingShown("end", sourceLocation: sourceLocation)
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(sentinel.samples > 0, "the sentinel never sampled", sourceLocation: sourceLocation)
            sentinel.stop()
        }
    }

    private func rig(_ hosting: HostingMode, routing: InputRouter = .spiOnly, label: String,
                     features: SPIFeatures = .processWide) async throws -> Rig {
        let sentinel = ScreenSentinel(label: label)
        let engine = WebKitEngine(spiFeatures: features)
        engine.inputRouter = routing
        engine.actionabilityCap = .zero
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        if hosting == .live { try await engine.setHostingMode(.live, for: session) }
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        // The popup suppression is in place, menu gate included, before anything clicks a picker (ofs-vhe.24, ofs-b29).
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before a picker is clicked")
        try #require(PrintGate.isInstalled, "the print backstop must be in place before a page can call window.print()")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        let server = try await FixtureServer.start()
        _ = try await engine.navigate(tab, to: .url(server.url("native-ui.html")), timeout: .seconds(30))
        let rig = Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), server: server,
                      hosting: hosting, sentinel: sentinel)
        _ = try await rig.take()
        return rig
    }

    private func picker(_ kind: PickerKind, in surfaces: [SurfaceRefusal]) -> SurfaceRefusal? {
        surfaces.first { $0.surface == .picker(kind) }
    }

    // MARK: Pickers

    @Test("a trusted click on each picker control: the page guard stops it and each is reported, tied to its tab and frame",
          .runLimit(.minutes(2)), .runsAlone, arguments: [HostingMode.hidden, .live])
    func pickersByTrustedClick(hosting: HostingMode) async throws {
        let rig = try await rig(hosting, label: "pickers by click \(hosting)")
        for id in ["date", "time", "color", "fruit", "menu"] {
            let outcome = try await rig.click(id)
            #expect(outcome.route == .spi, "\(id): \(outcome)")
            rig.checkNothingShown("click \(id)")
        }
        let expected: [PickerKind: Int] = [.dateTime: 2, .color: 1, .datalist: 1, .selectMenu: 1]
        let surfaces = try await rig.surfaces { found in expected.allSatisfy { kind, count in found.first { $0.surface == .picker(kind) }?.count == count } }
        print("NATIVE-UI-RECORD pickers by trusted click, \(hosting): \(surfaces.map { "\($0.surface) x\($0.count) \($0.attribution) \($0.origin ?? "-")" })")
        for (kind, count) in expected {
            let refusal = picker(kind, in: surfaces)
            #expect(refusal?.count == count, "\(kind): \(surfaces)")
            #expect(refusal?.tab == rig.tab && refusal?.origin == rig.origin && refusal?.isMainFrame == true && refusal?.attribution == .exact,
                    "\(kind): \(String(describing: refusal))")
        }
        #expect(surfaces.count == expected.count, "nothing else was reported: \(surfaces)")
        let state = try await rig.page("__fixture.liveState()") ?? ""
        #expect(state.contains(#""date":"""#) && state.contains(##""color":"#336699""##) && state.contains(#""menu":"Alpha""#), "values unchanged: \(state)")
        await rig.stop()
    }

    @Test("showPicker() from another element's click handler, per kind: what the page sees, which gate sees it, and the report",
          .runLimit(.minutes(2)), .runsAlone, arguments: [HostingMode.hidden, .live])
    func pickersByShowPicker(hosting: HostingMode) async throws {
        let rig = try await rig(hosting, label: "showPicker \(hosting)")
        let expected: [(id: String, kind: PickerKind)] = [("date", .dateTime), ("time", .dateTime), ("color", .color), ("fruit", .datalist), ("menu", .selectMenu)]
        var reported: [PickerKind: Int] = [:]
        for (id, kind) in expected {
            let requests = PickerRequestGate.requestCount
            let refusedColors = PickerRequestGate.refusedColorPickers
            let popovers = NativePopupSuppression.suppressedPopoverCount
            let childWindows = NativePopupSuppression.refusedChildWindows
            let menus = NativePopupSuppression.suppressedMenuCount
            try await rig.click("open-\(id)")
            try await Task.sleep(for: .milliseconds(300))
            rig.checkNothingShown("showPicker \(id)")
            let said = try await rig.state("show_picker_\(id)") ?? "nil"
            // A picker WebKit was asked for: a picker request (color, date, datalist) or a select menu at the menu gate.
            let asked = { PickerRequestGate.requestCount > requests || NativePopupSuppression.suppressedMenuCount > menus }
            let surfaces = try await rig.surfaces(until: { found in !asked() || found.contains { $0.surface == .picker(kind) } }, limit: .seconds(3))
            for refusal in surfaces { if case .picker(let seen) = refusal.surface { reported[seen, default: 0] += refusal.count } }
            print("NATIVE-UI-RECORD showPicker \(id), \(hosting): page said \(said); picker requests +\(PickerRequestGate.requestCount - requests), "
                + "color pickers refused +\(PickerRequestGate.refusedColorPickers - refusedColors), "
                + "popovers +\(NativePopupSuppression.suppressedPopoverCount - popovers), child windows +\(NativePopupSuppression.refusedChildWindows - childWindows), "
                + "menus +\(NativePopupSuppression.suppressedMenuCount - menus); notices \(surfaces.map { "\($0.surface) x\($0.count) \($0.attribution)" })")
            if asked() {
                let refusal = picker(kind, in: surfaces)
                #expect(refusal?.count == 1 && refusal?.tab == rig.tab && refusal?.attribution == .exact, "\(id): one report, tied to the tab: \(surfaces)")
            } else {
                #expect(surfaces.isEmpty, "\(id): nothing asked, nothing reported: \(surfaces)")
            }
            #expect(surfaces.allSatisfy { $0.surface == .picker(kind) }, "\(id): only its own kind: \(surfaces)")
            if kind == .color, SPIRegistry.isUsable(.pickerRequests) {
                #expect(PickerRequestGate.refusedColorPickers == refusedColors + 1 && NativePopupSuppression.suppressedPopoverCount == popovers,
                        "the color picker is refused before WebKit builds it, so no popover is left to swallow")
            }
        }
        // select.showPicker() is absent from this WebKit (harness/fixtures/notes/native-popups.md): if a later WebKit adds it,
        // the menu gate swallows the menu and the report above checks it.
        let state = try await rig.page("__fixture.liveState()") ?? ""
        print("NATIVE-UI-RECORD showPicker state, \(hosting): \(state)")
        #expect(state.contains(#""date":"""#) && state.contains(##""color":"#336699""##) && state.contains(#""menu":"Alpha""#), "values unchanged: \(state)")
        await rig.stop()
    }

    // MARK: Validation bubbles

    @Test("a form's validation bubble (reportValidity() and a submit with an empty required field) is swallowed and reported",
          .runLimit(.minutes(2)), .runsAlone, arguments: [HostingMode.hidden, .live])
    func validationBubble(hosting: HostingMode) async throws {
        let rig = try await rig(hosting, label: "validation \(hosting)")
        let popovers = NativePopupSuppression.suppressedPopoverCount
        for id in ["validate", "submit-needs"] {
            try await rig.click(id)
            try await Task.sleep(for: .milliseconds(300))
            rig.checkNothingShown("click \(id)")
        }
        let swallowed = NativePopupSuppression.suppressedPopoverCount - popovers
        let surfaces = try await rig.surfaces(until: { found in swallowed == 0 || found.contains { $0.surface == .validationMessage } }, limit: .seconds(3))
        print("NATIVE-UI-RECORD validation, \(hosting): popovers swallowed \(swallowed), valid \(try await rig.state("valid") ?? "nil"), "
            + "invalid events \(try await rig.state("invalid_required") ?? "nil"), submitted \(try await rig.state("needs_submitted") ?? "nil"), "
            + "notices \(surfaces.map { "\($0.surface) x\($0.count) \($0.attribution)" })")
        let valid = try await rig.state("valid")
        let submitted = try await rig.state("needs_submitted")
        #expect(valid == "false" && submitted == nil, "the form stayed invalid and unsent")
        if swallowed > 0 {
            #expect(surfaces.map(\.surface) == [.validationMessage] && surfaces.first?.count == swallowed && surfaces.first?.tab == rig.tab,
                    "each swallowed bubble reported, tied to the tab: \(surfaces)")
        } else {
            #expect(surfaces.isEmpty, "no bubble asked for, nothing reported: \(surfaces)")
        }
        await rig.stop()
    }

    // MARK: File choosers

    @Test("file choosers: a trusted click on each file input and a page's showPicker() and click() are held for the agent, naming multiple, folder and the accepted types, and no panel is made (ofs-xqd.6)",
          .runLimit(.minutes(2)), .runsAlone, arguments: [HostingMode.hidden, .live])
    func fileChoosers(hosting: HostingMode) async throws {
        let rig = try await rig(hosting, label: "file choosers \(hosting)")
        var requests: [String: FileChooserRequest] = [:]
        for id in ["file-one", "file-many", "file-folder", "open-file-one", "open-file-click"] {
            try await rig.click(id)
            rig.checkNothingShown("click \(id)")
            // WebKit lets a page have one chooser open at a time: each is held until the agent's answer (here Cancel).
            var held: [HeldFileChooser] = []
            let deadline = ContinuousClock.now + .seconds(5)
            while held.isEmpty, ContinuousClock.now < deadline {
                held = try await rig.engine.openFileChoosers(in: rig.tab)
                if held.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            }
            let chooser = try #require(held.first, "\(id) held no chooser")
            #expect(held.count == 1 && chooser.tab == rig.tab && chooser.origin == rig.origin && chooser.isMainFrame, "\(id): \(held)")
            requests[id] = chooser.request
            _ = try await rig.engine.answerFileChooser(FileChooserAnswer(files: []), in: rig.tab)
            #expect(try await rig.engine.openFileChoosers(in: rig.tab).isEmpty)
        }
        print("NATIVE-UI-RECORD file choosers, \(hosting): \(requests.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" })")
        #expect(requests["file-one"]?.allowsMultipleSelection == false && requests["file-one"]?.allowsDirectories == false)
        #expect(requests["open-file-one"]?.allowsMultipleSelection == false, "showPicker(): \(String(describing: requests["open-file-one"]))")
        #expect(requests["file-many"]?.allowsMultipleSelection == true && requests["open-file-click"]?.allowsMultipleSelection == true)
        #expect(requests["file-folder"]?.allowsDirectories == true)
        if SPIRegistry.isUsable(.fileChooserTypes) {
            let types = requests["file-one"]?.acceptedTypes ?? []
            #expect(types.contains("image/png") && types.contains { $0.contains("pdf") }, "\(types)")
        }
        #expect(try rig.engine.refusedFileChoosers(in: rig.tab) == 5, "each answered with no files")
        let files = try await rig.page("__fixture.liveState().files") ?? ""
        #expect(files == "[0,0,0]", "no file reached the page: \(files)")
        #expect(!NSApp.windows.contains { $0 is NSSavePanel }, "no open panel was made")
        await rig.stop()
    }

    @Test("an answered file chooser gives the page the file's name and bytes, with the input and change events, and the page's second chooser is held after the first is answered (ofs-xqd.6)",
          .runLimit(.minutes(2)), .runsAlone, arguments: [HostingMode.hidden, .live])
    func fileChooserAnswered(hosting: HostingMode) async throws {
        let rig = try await rig(hosting, label: "file chooser answered \(hosting)")
        let file = FileManager.default.temporaryDirectory.appending(path: "offstage-upload-\(UUID().uuidString).txt")
        try Data("offstage upload fixture".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try await rig.click("file-one")
        var held: [HeldFileChooser] = []
        let deadline = ContinuousClock.now + .seconds(5)
        while held.isEmpty, ContinuousClock.now < deadline {
            held = try await rig.engine.openFileChoosers(in: rig.tab)
            if held.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(held.count == 1)
        let answered = try await rig.engine.answerFileChooser(FileChooserAnswer(files: [file]), in: rig.tab)
        #expect(answered.id == held.first?.id)
        var seen: String?
        let waitUntil = ContinuousClock.now + .seconds(5)
        while seen == nil, ContinuousClock.now < waitUntil {
            seen = try await rig.page("await (async () => { const f = document.getElementById('file-one').files[0]; return f ? { name: f.name, size: f.size, text: await f.text() } : null })()")
            if seen == "null" { seen = nil; try await Task.sleep(for: .milliseconds(50)) }
        }
        print("NATIVE-UI-RECORD file chooser answered, \(hosting): \(seen ?? "nothing")")
        let fields = try JSONSerialization.jsonObject(with: Data((seen ?? "{}").utf8)) as? [String: Any]
        #expect(fields?["name"] as? String == file.lastPathComponent && fields?["size"] as? Int == 23 && fields?["text"] as? String == "offstage upload fixture",
                "\(seen ?? "nil")")
        #expect(try rig.engine.refusedFileChoosers(in: rig.tab) == 0, "an answered chooser is not canceled")
        #expect(!NSApp.windows.contains { $0 is NSSavePanel }, "no open panel was made")
        await rig.stop()
    }

    // MARK: Print

    @Test("window.print() is answered by the UI delegate: nothing printed, no panel, the page goes on, and it is reported",
          .runLimit(.minutes(2)), .runsAlone, arguments: [HostingMode.hidden, .live])
    func printRequest(hosting: HostingMode) async throws {
        // Established before any page calls window.print(): the backstop holds every public way to run a print operation or
        // show a print panel, and WebKit asks the UI delegate's print callback, which prints nothing.
        let rig = try await rig(hosting, label: "print \(hosting)")
        print("NATIVE-UI-RECORD print backstop: \(PrintGate.replacedMethods)")
        try #require(PrintGate.isInstalled && PrintGate.replacedMethods.count == 6, "\(PrintGate.replacedMethods)")
        let printCallback = try #require(SPIFeature.printRequests.delegateCallbacks.first)
        try #require(SPIRegistry.isUsable(.printRequests) == rig.view.uiDelegate?.responds(to: NSSelectorFromString(printCallback)))
        try await rig.click("print")
        rig.checkNothingShown("print")
        let surfaces = try await rig.surfaces { $0.contains { $0.surface == .print } }
        print("NATIVE-UI-RECORD print, \(hosting): returned \(try await rig.state("print_returned") ?? "nil"), notices \(surfaces.map { "\($0.surface) x\($0.count)" }), backstop refusals \(PrintGate.refusedCount - rig.printRefusals)")
        #expect(try await rig.state("print_returned") == "1", "window.print() returned")
        if SPIRegistry.isUsable(.printRequests) {
            #expect(surfaces.map(\.surface) == [.print] && surfaces.first?.tab == rig.tab && surfaces.first?.attribution == .exact, "\(surfaces)")
        } else {
            #expect(surfaces.isEmpty, "without the callback WebKit prints nothing and says nothing")
        }
        await rig.stop()
    }

    @Test("window.print() with the delegate's print callback withheld (dialogs.print stubbed, as on a macOS without it): WebKit completes the request itself, nothing printed, the backstop refuses nothing, no panel, nothing reported",
          .runLimit(.minutes(2)), .runsAlone, arguments: [HostingMode.hidden, .live])
    func printWithCallbackWithheld(hosting: HostingMode) async throws {
        // The backstop is checked in place before the page prints, as in printRequest; this run is what WebKit does when no
        // delegate answers, which the "no panel can appear" argument otherwise took from a reading of WebKit's sources. The
        // feature is stubbed in this test's own engine alone; the test runs alone for its live case's host window.
        let features = RegistrySwap.ownFeatures()
        RegistrySwap.stub(disabling: .printRequests, in: features)
        let rig = try await rig(hosting, label: "print withheld \(hosting)", features: features)
        try #require(PrintGate.isInstalled && PrintGate.replacedMethods.count == 6, "\(PrintGate.replacedMethods)")
        let printCallback = try #require(SPIFeature.printRequests.delegateCallbacks.first)
        try #require(rig.view.uiDelegate?.responds(to: NSSelectorFromString(printCallback)) == false, "the print callback is withheld")
        try await rig.click("print")
        rig.checkNothingShown("print, callback withheld")
        try await Task.sleep(for: .milliseconds(500))
        rig.checkNothingShown("print, callback withheld, 500 ms on")
        let surfaces = try await rig.take().surfaces
        let returned = try await rig.state("print_returned")
        print("NATIVE-UI-RECORD print with the callback withheld, \(hosting): called \(try await rig.state("print_called") ?? "nil"), returned \(returned ?? "nil"), "
            + "backstop refusals \(PrintGate.refusedCount - rig.printRefusals), print operation current \(NSPrintOperation.current != nil), notices \(surfaces)")
        #expect(returned == "1", "window.print() returned with no delegate answer")
        #expect(PrintGate.refusedCount == rig.printRefusals, "WebKit ran no print operation and asked for no print panel through any public entry point")
        #expect(surfaces.isEmpty, "nothing answered, nothing reported: \(surfaces)")
        await rig.stop()
    }

    // MARK: Script route

    @Test("on the script route a click on a picker or file input is still the route's capability error and nothing is reported; a page's handler run by a script click raises its surface, which is reported",
          .runLimit(.minutes(2)))
    func scriptRoute() async throws {
        let rig = try await rig(.hidden, routing: .scriptOnly, label: "script route")
        for name in ["FxDate", "FxTime", "FxColor", "FxPickMenu", "FxFileOne"] {
            let ref = try await rig.ref(name)
            do {
                try await rig.engine.perform(.click(.ref(ref)), in: rig.tab, timeout: .seconds(10))
                Issue.record("\(name) was clicked on the script route")
            } catch {
                guard case .capabilityUnavailable(let detail, .notOnRoute(.script)) = error else {
                    Issue.record("\(name): \(error)"); continue
                }
                #expect(detail.contains("script route"), "\(name): \(detail)")
            }
            rig.checkNothingShown("script click \(name)")
        }
        #expect(try await rig.take().surfaces.isEmpty, "a refused click raises nothing")
        for name in ["FxOpenColor", "FxOpenDate", "FxOpenFileOne", "FxPrint"] {
            let outcome = try await rig.engine.perform(.click(.ref(try await rig.ref(name))), in: rig.tab, timeout: .seconds(10))
            #expect(outcome.route == .script, "\(name): \(outcome)")
            rig.checkNothingShown("script click \(name)")
        }
        let surfaces = try await rig.surfaces { $0.count >= 4 }
        print("NATIVE-UI-RECORD script route handlers: \(surfaces.map { "\($0.surface) x\($0.count) \($0.attribution)" }), "
            + "page said color \(try await rig.state("show_picker_color") ?? "nil"), date \(try await rig.state("show_picker_date") ?? "nil")")
        #expect(picker(.color, in: surfaces) != nil && picker(.dateTime, in: surfaces) != nil, "\(surfaces)")
        #expect(try await rig.engine.openFileChoosers(in: rig.tab).count == 1, "the script click's chooser is held")
        if SPIRegistry.isUsable(.printRequests) { #expect(surfaces.contains { $0.surface == .print }, "\(surfaces)") }
        #expect(surfaces.allSatisfy { $0.tab == rig.tab })
        await rig.stop()
    }

    // MARK: beforeunload

    @Test("beforeunload never blocks: an agent navigation and a reload each report the page's warning with its message; a close fires none",
          .runLimit(.minutes(2)))
    func beforeunloadMessages() async throws {
        let rig = try await rig(.hidden, label: "beforeunload")
        guard SPIRegistry.isUsable(.beforeUnloadPanel) else {
            await rig.stop()
            return
        }
        var warnings: [String: [PageNotice]] = [:]
        for step in ["navigate", "reload"] {
            try await rig.click("arm-leave")
            #expect(try await rig.state("leave_armed") == "true")
            let start = ContinuousClock.now
            if step == "navigate" {
                _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("nav-target.html")), timeout: .seconds(20))
            } else {
                _ = try await rig.engine.navigate(rig.tab, to: .reload, timeout: .seconds(20))
            }
            #expect(ContinuousClock.now - start < .seconds(15), "\(step) waited on the page")
            warnings[step] = try await rig.take().others
            rig.checkNothingShown(step)
            if step == "navigate" { _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("native-ui.html")), timeout: .seconds(20)) }
            _ = try await rig.take()
        }
        print("NATIVE-UI-RECORD beforeunload: \(warnings)")
        for step in ["navigate", "reload"] {
            #expect(warnings[step] == [.leftDespiteWarning(tab: rig.tab, origin: rig.origin, message: "fx-leave-message")], "\(step): \(warnings[step] ?? [])")
        }
        // A close: the tab's delegates are detached and its view released (WebKitTab.close), so WebKit asks nothing.
        try await rig.click("arm-leave")
        let firedBefore = try await rig.page("localStorage.getItem('fx_leave_fired')") ?? "nil"
        try await rig.engine.closeTab(rig.tab)
        #expect(rig.view.navigationDelegate === ClosedTabNavigationDelegate.shared, "a closed tab's view keeps the stand-in that answers challenges")
        try await Task.sleep(for: .milliseconds(500))
        let afterClose = try await rig.take().others
        let other = try await rig.engine.openTab(in: rig.session)
        _ = try await rig.engine.navigate(other, to: .url(rig.server.url("nav-target.html")), timeout: .seconds(20))
        let otherView = try rig.engine.webView(of: other)
        let firedAfter = try await otherView.callAsyncJavaScript("return JSON.stringify(localStorage.getItem('fx_leave_fired'))", arguments: [:],
                                                                 in: nil, contentWorld: .page) as? String ?? "nil"
        print("NATIVE-UI-RECORD beforeunload on close: fired before \(firedBefore), after \(firedAfter), notices \(afterClose)")
        #expect(afterClose.isEmpty, "a close asks nothing, so nothing is reported: \(afterClose)")
        #expect(firedAfter == firedBefore, "the page's handler did not run on the close")
        await rig.stop()
    }

    // MARK: HTTP authentication

    @Test("HTTP sign-in: Basic and Digest challenges get no credentials, the page shows the server's 401, the request is reported with the scheme and realm, also from a frame",
          .runLimit(.minutes(2)))
    func httpAuthentication() async throws {
        let rig = try await rig(.hidden, label: "http auth")
        for (scheme, expected) in [("Basic", HTTPAuthenticationScheme.basic), ("Digest", .digest)] {
            let realm = "fx-realm-\(scheme.lowercased())"
            var failure: EngineError?
            do {
                _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("auth/challenge?scheme=\(scheme)&realm=\(realm)")), timeout: .seconds(20))
            } catch {
                failure = error
            }
            let body = try await rig.page("document.body ? document.body.innerText : ''") ?? ""
            let surfaces = try await rig.surfaces { !$0.isEmpty }
            let served = rig.server.served.filter { $0.path == "/auth/challenge" && $0.target.contains(realm) }
            print("NATIVE-UI-RECORD auth \(scheme): failure \(String(describing: failure)), body \(body), notices \(surfaces), "
                + "requests \(served.count), with Authorization \(served.filter(\.hadAuthorization).count)")
            if case .httpStatus(401, _, _)? = failure {} else { Issue.record("\(scheme): the navigation ends on the 401: \(String(describing: failure))") }
            #expect(body.contains(FixtureServer.authBodyMarker), "\(scheme): the server's 401 page is shown")
            #expect(surfaces.map(\.surface) == [.httpAuthentication(scheme: expected, realm: realm, host: "127.0.0.1")], "\(scheme): \(surfaces)")
            #expect(surfaces.first?.tab == rig.tab && surfaces.first?.attribution == .exact)
            #expect(served.count == 1 && served.allSatisfy { !$0.hadAuthorization }, "\(scheme): sent once, with no credentials")
            rig.checkNothingShown("auth \(scheme)")
        }
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("native-ui.html")), timeout: .seconds(20))
        _ = try await rig.take()
        try await rig.click("auth-frame")
        let surfaces = try await rig.surfaces { !$0.isEmpty }
        print("NATIVE-UI-RECORD auth frame: loaded \(try await rig.state("auth_frame_loaded") ?? "nil"), notices \(surfaces)")
        #expect(surfaces.map(\.surface) == [.httpAuthentication(scheme: .basic, realm: "fx-frame-realm", host: "127.0.0.1")], "\(surfaces)")
        rig.checkNothingShown("auth frame")
        await rig.stop()
    }

    @Test("HTTP sign-in dispositions measured: canceling, rejecting the space and an empty credential all show the 401 page without credentials, and only canceling sends the request once",
          .runLimit(.minutes(2)))
    func httpAuthenticationDispositions() async throws {
        let rig = try await rig(.hidden, label: "auth dispositions")
        defer { HTTPAuthenticationPolicy.passwordDisposition = .cancelAuthenticationChallenge }
        var shown: [String: Bool] = [:]
        var fetchStatus: [String: String] = [:]
        for (name, disposition) in [("reject", URLSession.AuthChallengeDisposition.rejectProtectionSpace), ("cancel", .cancelAuthenticationChallenge),
                                    ("useCredential(nil)", .useCredential)] {
            HTTPAuthenticationPolicy.passwordDisposition = disposition
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("nav-target.html")), timeout: .seconds(20))
            let realm = "fx-measure-\(name.prefix(6))"
            var failure: EngineError?
            do {
                _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("auth/challenge?scheme=Basic&realm=\(realm)")), timeout: .seconds(20))
            } catch {
                failure = error
            }
            let body = try await rig.page("document.body ? document.body.innerText : ''") ?? ""
            let served = rig.server.served.filter { $0.target.contains(realm) }
            shown[name] = body.contains(FixtureServer.authBodyMarker)
            print("NATIVE-UI-RECORD auth disposition \(name): failure \(String(describing: failure)), url \(rig.view.url?.path ?? "nil"), "
                + "401 page shown \(shown[name] ?? false), requests \(served.count), with Authorization \(served.filter(\.hadAuthorization).count)")
            #expect(served.allSatisfy { !$0.hadAuthorization }, "\(name): no credentials were sent")
            // A page's own fetch and POST: what the page's script sees, and how often the server got the request.
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("native-ui.html")), timeout: .seconds(20))
            var fetched: [String] = []
            for method in ["GET", "POST"] {
                let target = "/auth/challenge?scheme=Basic&realm=\(realm)-\(method.lowercased())"
                let result = try await rig.view.callAsyncJavaScript(
                    "try { const r = await fetch(url, { method, body: method === 'POST' ? 'x=1' : undefined, cache: 'no-store' }); "
                        + "return r.status + ' ' + (await r.text()).slice(0, 20); } catch (e) { return 'error ' + e.name; }",
                    arguments: ["url": target, "method": method], in: nil, contentWorld: .page) as? String ?? "nil"
                let count = rig.server.served.filter { $0.target == target }.count
                fetched.append("\(method) -> \(result) (\(count) requests)")
                if name == "reject" || name == "cancel" { fetchStatus[name + method] = result }
            }
            print("NATIVE-UI-RECORD auth disposition \(name), page fetch: \(fetched)")
            _ = try await rig.take()
            rig.checkNothingShown("disposition \(name)")
        }
        #expect(shown["cancel"] == true && shown["reject"] == true, "both show the server's 401 page: \(shown)")
        #expect(fetchStatus["cancelGET"]?.hasPrefix("401 ") == true && fetchStatus["cancelPOST"]?.hasPrefix("401 ") == true,
                "a page's fetch gets the 401 under the product's disposition: \(fetchStatus)")
        let sentTwice = rig.server.served.filter { $0.target.contains("fx-measure-reject-post") }.count
        let sentOnce = rig.server.served.filter { $0.target.contains("fx-measure-cancel-post") }.count
        #expect(sentOnce == 1, "canceling sends a POST once")
        print("NATIVE-UI-RECORD auth disposition POST requests: reject \(sentTwice), cancel \(sentOnce)")
        await rig.stop()
    }

    @Test("the authentication policy: server trust keeps WebKit's default, every password scheme and a client certificate get no credential, each reported with its scheme")
    func authenticationPolicyTable() {
        #expect(HTTPAuthenticationPolicy.decide(method: NSURLAuthenticationMethodServerTrust, realm: nil, host: "lan.test")
                == .init(disposition: .performDefaultHandling, surface: nil))
        for (method, scheme) in [(NSURLAuthenticationMethodHTTPBasic, HTTPAuthenticationScheme.basic), (NSURLAuthenticationMethodHTTPDigest, .digest),
                                 (NSURLAuthenticationMethodNTLM, .ntlm), (NSURLAuthenticationMethodNegotiate, .negotiate),
                                 (NSURLAuthenticationMethodDefault, .basic), (NSURLAuthenticationMethodHTMLForm, .other)] {
            let decision = HTTPAuthenticationPolicy.decide(method: method, realm: "r", host: "h.test")
            #expect(decision.disposition == .cancelAuthenticationChallenge, "\(method)")
            #expect(decision.surface == .httpAuthentication(scheme: scheme, realm: "r", host: "h.test"), "\(method)")
        }
        #expect(HTTPAuthenticationPolicy.decide(method: NSURLAuthenticationMethodHTTPBasic, realm: "", host: "p.test", isProxy: true).surface
                == .httpAuthentication(scheme: .basic, realm: nil, host: "proxy p.test"))
        let certificate = HTTPAuthenticationPolicy.decide(method: NSURLAuthenticationMethodClientCertificate, realm: nil, host: "mtls.test")
        #expect(certificate == .init(disposition: .rejectProtectionSpace, surface: .clientCertificate(host: "mtls.test")))
    }

    /// A challenge's sender. The delegate answers through its completion handler, so nothing here may be called.
    final class UnusedSender: NSObject, URLAuthenticationChallengeSender {
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) { Issue.record("the sender was handed a credential") }
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) { Issue.record("the sender was called") }
        func cancel(_ challenge: URLAuthenticationChallenge) { Issue.record("the sender was called") }
    }

    @MainActor
    final class Answers {
        var list: [String] = []
        func record(_ disposition: URLSession.AuthChallengeDisposition, _ credential: URLCredential?) {
            list.append("\(disposition.rawValue)\(credential == nil ? "" : " with a credential")")
        }
    }

    @Test("challenges through the tab's delegate, built in the test (no network, no credential anywhere): each answered at once with the policy's disposition and no credential, a client certificate rejected without one, server trust left to WebKit, each request reported once per chain; a closed tab's stand-in delegate answers alike and reports nothing")
    func challengesThroughTheDelegate() throws {
        let reporter = TabDialogsTests.SessionStandIn()
        let tab = TabID("tab-challenges")
        let tracker = NavigationTracker(tab: tab, emit: { _ in })
        tracker.surfaces = SurfaceReports.Reporter(tab: tab, policies: reporter)
        let view = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        let sender = UnusedSender()
        let cases: [(method: String, realm: String?, failures: Int, expected: URLSession.AuthChallengeDisposition)] = [
            (NSURLAuthenticationMethodClientCertificate, nil, 0, .rejectProtectionSpace),
            (NSURLAuthenticationMethodHTTPBasic, "fx-r", 0, .cancelAuthenticationChallenge),
            (NSURLAuthenticationMethodHTTPBasic, "fx-r", 1, .cancelAuthenticationChallenge),
            (NSURLAuthenticationMethodNTLM, nil, 0, .cancelAuthenticationChallenge),
            (NSURLAuthenticationMethodNegotiate, nil, 0, .cancelAuthenticationChallenge),
            (NSURLAuthenticationMethodServerTrust, nil, 0, .performDefaultHandling),
        ]
        let delegates: [(name: String, answer: @MainActor (URLAuthenticationChallenge, Answers) -> Void)] = [
            ("tab", { tracker.webView(view, didReceive: $0, completionHandler: $1.record) }),
            ("closed tab", { ClosedTabNavigationDelegate.shared.webView(view, didReceive: $0, completionHandler: $1.record) }),
        ]
        for (name, answer) in delegates {
            let answers = Answers()
            for item in cases {
                let space = URLProtectionSpace(host: "h.test", port: 443, protocol: NSURLProtectionSpaceHTTPS, realm: item.realm,
                                               authenticationMethod: item.method)
                let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: item.failures,
                                                           failureResponse: nil, error: nil, sender: sender)
                let before = answers.list.count
                answer(challenge, answers)
                // At once: before the call returned, with no credential.
                #expect(answers.list.count == before + 1 && answers.list.last == "\(item.expected.rawValue)", "\(name) \(item.method): \(answers.list)")
            }
            print("NATIVE-UI-RECORD challenges through the \(name) delegate: \(answers.list)")
            if name == "tab" {
                let expected: [NativeSurface] = [.clientCertificate(host: "h.test"), .httpAuthentication(scheme: .basic, realm: "fx-r", host: "h.test"),
                                                 .httpAuthentication(scheme: .ntlm, realm: nil, host: "h.test"),
                                                 .httpAuthentication(scheme: .negotiate, realm: nil, host: "h.test")]
                #expect(reporter.notices == expected.map { .surfaceRefused(SurfaceRefusal(tab: tab, surface: $0)) }, "\(reporter.notices)")
            } else {
                #expect(reporter.notices.count == 4, "the closed tab's delegate reported nothing: \(reporter.notices)")
            }
        }
    }

    /// `@concurrent` and async: the scan reads and searches every source file, which held the main thread (every test's
    /// main actor) for 0.9 to 1.7 s in full runs (the main-thread stall recorder, `MainThreadStalls.swift`), and it needs
    /// nothing of the main actor. A synchronous `nonisolated` test in this `@MainActor` suite still ran on the main thread
    /// (the recorder's stacks: the main queue's drain, the test's thunk, `String(contentsOf:)`).
    ///
    /// One file is let through on purpose (ofs-0y0.19): the agent's passkey items, `Credentials/Passkeys/KeychainPasskeyItems.swift`,
    /// the only Keychain code in Offstage. It may name generic password items only, every query begun in one place
    /// (`baseQuery`, its one `kSecClass`), which also names Offstage's passkey service; it names no identity, credential
    /// storage or authentication context. Every other source still names none of them.
    @Test("no Offstage source calls a keychain, identity or credential storage API or makes a credential: Offstage looks up nothing to answer a challenge with")
    @concurrent nonisolated func noCredentialLookups() async throws {
        let (scanned, hits) = try Self.credentialLookups()
        #expect(scanned > 100, "the scan found the sources: \(scanned) files")
        let outside = hits.filter { !$0.hasPrefix(Self.passkeyItemsFile + ":") }
        #expect(outside.isEmpty, "\(outside)")
        let inside = hits.filter { $0.hasPrefix(Self.passkeyItemsFile + ":") }
        #expect(inside.filter { $0.hasSuffix(" kSecClass") }.count == 1, "one kSecClass, in baseQuery: \(inside)")
        let allowed: Set<String> = ["SecItem", "kSecClass", "kSecMatch"]
        #expect(inside.allSatisfy { allowed.contains(String($0.split(separator: " ").last ?? "")) }, "\(inside)")
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/" + Self.passkeyItemsFile), encoding: .utf8)
        #expect(source.contains("[kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]"))
        #expect(!source.contains("kSecClassInternetPassword") && !source.contains("kSecClassIdentity") && !source.contains("kSecClassKey"))
    }

    /// The one source that may call the Keychain: the agent's passkey items (ofs-0y0.19).
    nonisolated static let passkeyItemsFile = "Credentials/Passkeys/KeychainPasskeyItems.swift"

    /// The scan itself, synchronous (a directory enumerator cannot be iterated in an async function): how many source files
    /// it read, and each line that names a banned API.
    private nonisolated static func credentialLookups() throws -> (scanned: Int, hits: [String]) {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let banned = ["SecItem", "SecKeychain", "SecIdentity", "kSecClass", "kSecMatch", "CredentialStorage", "URLCredential(", "credentialWith",
                      "credentialForTrust", "LAContext"]
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var scanned = 0
        var hits: [String] = []
        for case let file as URL in enumerator where ["swift", "h", "m", "mm", "c"].contains(file.pathExtension) {
            scanned += 1
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                // Turning a URL session's credential storage off (fetch's copied-cookie route, ofs-5uz.9) stores and looks up
                // nothing, which is what the rule asks; any other use of the name is still a hit.
                let code = line.components(separatedBy: "//")[0].replacingOccurrences(of: ".urlCredentialStorage = nil", with: "")
                for name in banned where code.contains(name) {
                    hits.append("\(file.path.dropFirst(sources.path.count + 1)):\(index + 1) \(name)")
                }
            }
        }
        return (scanned, hits)
    }

    // MARK: Storage access, fullscreen, delegate answers

    @Test("storage access requests are refused at once without WebKit's prompt and reported; the delegate answers print and storage access itself")
    func storageAccessAndCallbacks() async throws {
        let reporter = TabDialogsTests.SessionStandIn()
        let tab = TabID("tab-surfaces")
        let dialogs = TabDialogs(tab: tab, reporter: reporter, emit: { _ in })
        let delegate = TabUIDelegate(tab: tab, lifecycle: reporter, dialogs: dialogs, emit: { _ in })
        let view = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        var answers: [Bool] = []
        delegate._webView(view, requestStorageAccessPanelForDomain: "frame.test", underCurrentDomain: "top.test") { answers.append($0) }
        delegate._webView(view, requestStorageAccessPanelForDomain: "frame.test", underCurrentDomain: "top.test",
                          forQuirkDomains: ["frame.test": ["a.test"]]) { answers.append($0) }
        var printed = 0
        delegate._webView(view, printFrame: NSNull(), pdfFirstPageSize: .zero) { printed += 1 }
        #expect(answers == [false, false] && printed == 1)
        let access = SurfaceRefusal(tab: tab, surface: .storageAccess(requestingDomain: "frame.test", currentDomain: "top.test"))
        #expect(reporter.notices == [.surfaceRefused(access), .surfaceRefused(access), .surfaceRefused(SurfaceRefusal(tab: tab, surface: .print))])
        for feature in [SPIFeature.printRequests, .storageAccessPanel, .storageAccessQuirks] {
            #expect(feature.delegateCallbacks.count == 1, "\(feature)")
            for selector in feature.delegateCallbacks {
                #expect(delegate.responds(to: NSSelectorFromString(selector)) == SPIRegistry.isUsable(feature), "\(feature)")
            }
        }
        #expect(delegate.responds(to: NSSelectorFromString("webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:")))
    }

    @Test("element fullscreen is off in every product web view, read from the preference and the page, never requested")
    func fullscreenOff() async throws {
        let rig = try await rig(.hidden, label: "fullscreen")
        #expect(rig.view.configuration.preferences.isElementFullscreenEnabled == false)
        let enabled = try await rig.page("document.fullscreenEnabled")
        let api = try await rig.page("[typeof document.documentElement.requestFullscreen, typeof document.documentElement.webkitRequestFullscreen]")
        print("NATIVE-UI-RECORD fullscreen: document.fullscreenEnabled \(enabled ?? "undefined"), request functions \(api ?? "nil")")
        #expect(enabled == nil || enabled == "false", "the page sees fullscreen unavailable: \(enabled ?? "undefined")")
        await rig.stop()
    }

    @Test("the file chooser policy holds a hidden page's chooser for the agent and shows the person a panel only for a revealed one (ofs-ml8.3, ofs-xqd.6)")
    func fileChooserPolicySeam() {
        #expect(FileChooserPolicy.decide(isRevealed: false) == .hold)
        #expect(FileChooserPolicy.decide(isRevealed: true) == .showPanel)
    }
}
