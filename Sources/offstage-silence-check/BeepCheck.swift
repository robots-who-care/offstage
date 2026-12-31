import AppKit
import OffstageEngine
import SPIGuard
import WebKit
@_spi(Check) import WebKitEngine

/// One step of the beep check: what it delivered, what the suppression swallowed meanwhile, and how many sound calls the
/// interposer logged for this process meanwhile (each a beep that would have played without it).
struct StepCount: Codable {
    var step: String
    var delivered: Int
    var suppressed: Int
    var interposedSounds: Int
}

/// What the beep check saw.
struct BeepReport: Codable {
    /// True when the run asked for the suppression (no `--no-suppression`).
    var suppressionRequested: Bool
    /// Whether `AppKitPatches` had replaced any method by the end of the run: the real state, which the control requires
    /// false. (Before ofs-285.13 the control asked for no suppression but got it from `WebViewFactory` with its first tab.)
    var suppressionInstalled: Bool
    /// The proof, taken before anything was pressed, that the sound interposer is loaded in this process.
    var interposer: SoundInterposerProof
    var windowless: WindowlessReport
    var live: LiveReport
    var eventsDelivered: Int
    var suppressedInRun: Int
    var interposedSounds: Int
}

/// The windowless case: hidden views with no window, as the check has driven them since ofs-faf.26.
struct WindowlessReport: Codable {
    var steps: [StepCount]
    var eventsDelivered: Int
    var suppressedInRun: Int
    var interposedSounds: Int
    /// The routes the engine took for the keys typed into the hidden page.
    var engineRoutes: [String]
    var sessionDiagnostics: SilenceDiagnostics
    var standaloneWebViewSuppressed: Int
}

/// The live case (ofs-285.13): a tab hosted live, in the session's parked host window, pressed with unbound Meta chords
/// through the product's NSEvent route, as `NSEventInputTests.metaChords` does. The path that beeped in every test run
/// until 2026-12-26: WebKit re-sends the key the page left unhandled to `-[NSApplication sendEvent:]`, and AppKit, with no
/// key window to deliver it to, beeps.
struct LiveReport: Codable {
    /// The focus click and the plain keys typed before the chords: nothing there should beep.
    var setup: StepCount
    var chords: [ChordResult]
    var eventsDelivered: Int
    var suppressedInRun: Int
    var interposedSounds: Int
    var sessionDiagnostics: SilenceDiagnostics
    /// Beeps credited to the live tab's web view.
    var viewSuppressed: Int
    var hostWindow: HostWindowFacts
    /// `didBecomeActiveNotification` posts while the case ran, and whether a window ever became key or the app active.
    var activations: Int
    var becameKeyOrActive: Bool
}

struct ChordResult: Codable {
    var keys: String
    var route: String?
    /// The page saw a trusted keydown of the key with metaKey, and no input event.
    var pageSawMetaKeydownOnly: Bool
    var count: StepCount
}

struct HostWindowFacts: Codable {
    var className: String
    var alpha: Double
    var isKey: Bool
    var canBecomeKey: Bool
    var isVisible: Bool
    var origin: String
}

/// Types unhandled keys and commands into hidden pages and responders, and presses unbound chords into a live tab, to
/// exercise every route to the system beep: `noResponderFor:`, `doCommandBySelector:`, `interpretKeyEvents:` and
/// `-[NSApplication sendEvent:]` (a windowless key, and a key for the parked host window that is not key).
@MainActor
struct BeepCheck {
    private static let typedKeys = "qwerty asdf ;lkj 12345 zxcv".map(String.init)
    private static let commands: [Selector] = [
        #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)), #selector(NSResponder.cancelOperation(_:)),
        #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:)),
        #selector(NSResponder.pageDown(_:)), #selector(NSResponder.complete(_:)),
    ]
    /// The unbound chords of `NSEventInputTests.metaChords`, with the key the page should see. Offstage (like this
    /// process) has no main menu and no key window, so nothing acts on them once the page leaves them unhandled.
    static let unboundChords = [("Meta+a", "a"), ("Meta+z", "z"), ("Meta+k", "k"), ("Meta+b", "b"), ("Meta+n", "n"),
                                ("Meta+s", "s"), ("Meta+Enter", "Enter")]
    /// The same chords as raw key events (US layout), for the windowless re-send probe.
    private static let chordEvents: [(characters: String, keyCode: UInt16)] = [
        ("a", 0x00), ("z", 0x06), ("k", 0x28), ("b", 0x0B), ("n", 0x2D), ("s", 0x01), ("\r", 0x24),
    ]
    /// The interaction SPI's symbol, treated as missing for the live engine, so nothing reaches the page by the SPI route.
    static let interactionSymbols = ["_performInteraction:"]

    let engine: WebKitEngine
    let proof: SoundInterposerProof

    func run(suppressionRequested: Bool) async throws -> BeepReport {
        let windowless = try await runWindowless()
        let live = try await runLive()
        return BeepReport(
            suppressionRequested: suppressionRequested, suppressionInstalled: AppKitPatches.isSuppressingAlertBeeps,
            interposer: proof, windowless: windowless, live: live,
            eventsDelivered: windowless.eventsDelivered + live.eventsDelivered,
            suppressedInRun: windowless.suppressedInRun + live.suppressedInRun,
            interposedSounds: windowless.interposedSounds + live.interposedSounds)
    }

    // MARK: Measuring

    /// Runs `body` (which returns how many events it delivered), waits `settle` for WebKit's asynchronous re-sends, and
    /// counts what the suppression swallowed and the interposer logged meanwhile. Writes `PRESS <step>` to stderr first,
    /// so a run's stderr shows whether anything was pressed at all.
    private func measure(_ step: String, settle: Duration = .milliseconds(300),
                         _ body: () async throws -> Int) async throws -> StepCount {
        let suppressedBefore = AppKitPatches.suppressedBeepCount
        let soundsBefore = proof.soundCalls()
        FileHandle.standardError.write(Data("PRESS \(step)\n".utf8))
        let delivered = try await body()
        try await Task.sleep(for: settle)
        WindowGuard.abortIfAnyWindowIsOnScreen(during: step)
        return StepCount(step: step, delivered: delivered, suppressed: AppKitPatches.suppressedBeepCount - suppressedBefore,
                         interposedSounds: proof.soundCalls() - soundsBefore)
    }

    // MARK: Windowless

    private func runWindowless() async throws -> WindowlessReport {
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        _ = try await engine.navigate(tab, to: .url(Fixtures.plain), timeout: .seconds(10))
        var steps: [StepCount] = []
        var routes: Set<String> = []

        // Keys through the engine's trusted-input route, with nothing focused on the page.
        steps.append(try await measure("engine press: hidden session page", settle: .seconds(1)) {
            for key in Self.typedKeys {
                let outcome = try await engine.perform(.press(keys: key, target: nil), in: tab, timeout: .seconds(5))
                routes.insert(outcome.route?.rawValue ?? "none")
            }
            return Self.typedKeys.count
        })

        let standalone = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        BeepAttribution.track(standalone)
        standalone.loadHTMLString("<title>standalone</title><button>b</button>", baseURL: nil)
        try await Task.sleep(for: .milliseconds(500))
        let responders: [(label: String, view: NSView, isWebView: Bool)] = [
            ("session web view", try engine.webView(of: tab), true), ("standalone web view", standalone, true),
            ("bare view", NSView(frame: .zero), false),
        ]
        for (label, view, isWebView) in responders {
            let settle: Duration = isWebView ? .seconds(1) : .milliseconds(200)
            steps.append(try await measure("keyDown: \(label)", settle: settle) {
                for (index, key) in Self.typedKeys.enumerated() { view.keyDown(with: Self.keyEvent(key, keyCode: UInt16(index % 40))) }
                return Self.typedKeys.count
            })
            steps.append(try await measure("interpretKeyEvents: \(label)", settle: settle) {
                for (index, key) in Self.typedKeys.enumerated() { view.interpretKeyEvents([Self.keyEvent(key, keyCode: UInt16(index % 40))]) }
                return Self.typedKeys.count
            })
            steps.append(try await measure("doCommandBySelector: \(label)", settle: settle) {
                for selector in Self.commands { view.doCommand(by: selector) }
                return Self.commands.count
            })
        }

        // Probes for any other windowless route to the alert (ofs-285.13): the unbound chords into the windowless session
        // view (WebKit re-sends what the page leaves unhandled, with no window), a windowless key straight to
        // -[NSApplication sendEvent:], and the end of the responder chain for a key event on a bare responder.
        let sessionView = try engine.webView(of: tab)
        steps.append(try await measure("unbound Meta chords keyDown: session web view", settle: .seconds(1)) {
            for chord in Self.chordEvents {
                sessionView.keyDown(with: Self.keyEvent(chord.characters, keyCode: chord.keyCode, modifiers: .command))
            }
            return Self.chordEvents.count
        })
        steps.append(try await measure("windowless key: -[NSApplication sendEvent:]") {
            for (index, key) in Self.typedKeys.enumerated() { NSApp.sendEvent(Self.keyEvent(key, keyCode: UInt16(index % 40))) }
            for chord in Self.chordEvents { NSApp.sendEvent(Self.keyEvent(chord.characters, keyCode: chord.keyCode, modifiers: .command)) }
            return Self.typedKeys.count + Self.chordEvents.count
        })
        steps.append(try await measure("noResponderFor: keyDown: bare responder") {
            let responder = NSResponder()
            for _ in Self.typedKeys { responder.noResponder(for: #selector(NSResponder.keyDown(with:))) }
            return Self.typedKeys.count
        })

        let report = WindowlessReport(
            steps: steps, eventsDelivered: steps.map(\.delivered).reduce(0, +), suppressedInRun: steps.map(\.suppressed).reduce(0, +),
            interposedSounds: steps.map(\.interposedSounds).reduce(0, +), engineRoutes: routes.sorted(),
            sessionDiagnostics: try await engine.silenceDiagnostics(of: session),
            standaloneWebViewSuppressed: BeepAttribution.suppressedBeepCount(for: standalone))
        BeepAttribution.untrack(standalone)
        return report
    }

    // MARK: Live

    private func runLive() async throws -> LiveReport {
        let live = WebKitEngine()
        live.pinInputRoute(.nsevent)
        live.treatAsMissing(SPIDisableList(entries: Self.interactionSymbols))
        live.setActionabilityCap(.zero)
        let session = try await live.createSession(SessionOptions(storage: .ephemeral))
        try await live.setHostingMode(.live, for: session)
        let tab = try await live.openTab(in: session)
        defer { Self.takeDownHostWindows() }
        let view = try live.webView(of: tab)
        // Only a text field is clicked, but the rule holds for every live click: the menu gate first (a rule of this project's test views).
        guard NativePopupSuppression.menuRoute == .menuGate else {
            throw CheckFailure("the native menu gate is not in place, so the live case clicks nothing")
        }
        _ = try await live.navigate(tab, to: .url(Fixtures.keyField), timeout: .seconds(10))
        guard let window = view.window as? NativePopupSuppression.HostWindow else {
            throw CheckFailure("the live tab is not in its parked host window (\(String(describing: view.window)))")
        }
        guard window.alphaValue == 0, !window.isKeyWindow, !window.canBecomeKey else {
            throw CheckFailure("the host window is not parked: alpha \(window.alphaValue), key \(window.isKeyWindow)")
        }
        WindowGuard.abortIfAnyWindowIsOnScreen(during: "the live tab's load")
        let activation = ActivationWatch()
        var becameKeyOrActive = false
        func noteFocus() {
            if window.isKeyWindow || NSApp.keyWindow != nil || NSApp.isActive || NSRunningApplication.current.isActive {
                becameKeyOrActive = true
            }
        }

        let setup = try await measure("live: focus click and plain keys") {
            _ = try await live.perform(.click(.point(x: Fixtures.keyFieldCenter.x, y: Fixtures.keyFieldCenter.y)), in: tab,
                                       timeout: .seconds(10))
            _ = try await live.perform(.press(keys: "abc", target: nil), in: tab, timeout: .seconds(10))
            return 4
        }
        noteFocus()
        var chords: [ChordResult] = []
        for (keys, key) in Self.unboundChords {
            _ = try await view.callAsyncJavaScript("window.__keys = []; return true", arguments: [:], in: nil, contentWorld: .page)
            var route: String?
            let count = try await measure("live: \(keys)") {
                route = try await live.perform(.press(keys: keys, target: nil), in: tab, timeout: .seconds(10)).route?.rawValue
                return 1
            }
            noteFocus()
            let log = try await view.callAsyncJavaScript("return JSON.stringify(window.__keys)", arguments: [:], in: nil,
                                                         contentWorld: .page) as? String ?? "[]"
            let entries = (try? JSONSerialization.jsonObject(with: Data(log.utf8))) as? [[String: Any]] ?? []
            let sawMeta = entries.contains {
                $0["type"] as? String == "keydown" && $0["key"] as? String == key && $0["meta"] as? Bool == true
            } && entries.allSatisfy { $0["trusted"] as? Bool == true } && !entries.contains { $0["type"] as? String == "input" }
            chords.append(ChordResult(keys: keys, route: route, pageSawMetaKeydownOnly: sawMeta, count: count))
        }
        let facts = HostWindowFacts(
            className: String(describing: type(of: window)), alpha: window.alphaValue, isKey: window.isKeyWindow,
            canBecomeKey: window.canBecomeKey, isVisible: window.isVisible, origin: "\(window.frame.origin)")
        let counts = [setup] + chords.map(\.count)
        let report = LiveReport(
            setup: setup, chords: chords, eventsDelivered: counts.map(\.delivered).reduce(0, +),
            suppressedInRun: counts.map(\.suppressed).reduce(0, +), interposedSounds: counts.map(\.interposedSounds).reduce(0, +),
            sessionDiagnostics: try await live.silenceDiagnostics(of: session),
            viewSuppressed: BeepAttribution.suppressedBeepCount(for: view), hostWindow: facts,
            activations: activation.activations, becameKeyOrActive: becameKeyOrActive)
        try? await live.closeTab(tab)
        return report
    }

    /// Orders out any host window still in the window list when the live case ends, however it ends.
    private static func takeDownHostWindows() {
        for window in NSApp.windows where window is NativePopupSuppression.HostWindow && window.isVisible {
            window.orderOut(nil)
        }
    }

    private static func keyEvent(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }
}

/// Counts the app's `didBecomeActiveNotification` posts for as long as it lives.
@MainActor
final class ActivationWatch {
    private(set) var activations = 0
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.activations += 1 }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
