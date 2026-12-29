import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Opt-in measurement (ofs-pn5; `OFFSTAGE_MEASURE_KEYS=1`), the source of the table in `KeyPress.keyPressSpellings`:
///
/// - `measure`: what WebKit's key press (`_performInteraction` keyPress, the SPI route) does with each spelling of each
///   named key, sent raw (no `Keystrokes` in the way) into the focused field of `press-named-keys.html` in a hidden
///   product tab. One `KEY-MEASURE` line per spelling: WebKit's answer, the keydowns the page saw (key, code, keyCode, a
///   `!` for an untrusted one), the input events, and the field's value, caret and the page's scrollY after.
/// - `measureNSEvent`: every named key by the NSEvent route on a live tab (pinned to it, the interaction SPI treated as
///   missing, the host window parked at alpha 0 off every display, the on-screen sentinel running), on the same page and
///   then on `press-keys.html`, which cannot scroll, with the beeps AppKit's suppression swallowed. One
///   `KEY-MEASURE-NSEVENT` line per key.
///
/// The regression checks are `PressNamedKeyPageTests`; this suite only prints, for re-measuring on a new macOS.
@MainActor
@Suite("Named keys through WebKit's key press (measurement)", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_KEYS"] == "1"), .registryIsolated, .timeLimit(.hangBackstop))
struct PressNamedKeyMeasureTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    static let candidates: [(name: String, spellings: [String])] = [
        ("Enter", ["Enter", "enter", "\n", "\r"]),
        ("Return", ["Return", "return", "\r", "Enter"]),
        ("Tab", ["Tab", "\t"]),
        ("Escape", ["Escape", "Esc", "\u{1B}"]),
        ("Backspace", ["Backspace", "backspace", "BackSpace", "\u{8}", "\u{7F}", "Delete"]),
        ("Delete", ["Delete", "Del", "ForwardDelete", "\u{F728}", "\u{7F}"]),
        ("Space", ["Space", " ", "Spacebar"]),
        ("ArrowUp", ["ArrowUp", "\u{F700}", "Up"]),
        ("ArrowDown", ["ArrowDown", "\u{F701}", "Down"]),
        ("ArrowLeft", ["ArrowLeft", "\u{F702}", "Left"]),
        ("ArrowRight", ["ArrowRight", "\u{F703}", "Right"]),
        ("Home", ["Home", "home", "HOME", "\u{F729}", "\u{1}"]),
        ("End", ["End", "end", "\u{F72B}", "\u{4}"]),
        ("PageUp", ["PageUp", "Page Up", "Prior", "\u{F72C}", "\u{B}"]),
        ("PageDown", ["PageDown", "Page Down", "Next", "\u{F72D}", "\u{C}"]),
    ]

    @Test("every spelling of every named key, sent raw by WebKit's key press: what the page saw", .runLimit(.minutes(5)))
    func measure() async throws {
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url("press-named-keys.html")), timeout: .seconds(30))

        func state() async throws -> [String: Any] {
            let text = try await view.callAsyncJavaScript("return JSON.stringify(__fixture.report().state)", arguments: [:],
                                                          in: nil, contentWorld: .page) as? String ?? "{}"
            return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
        }

        for (name, spellings) in Self.candidates {
            for spelling in spellings {
                _ = try await view.callAsyncJavaScript("__fixture.reset(); return true", arguments: [:], in: nil, contentWorld: .page)
                try await Task.sleep(for: .milliseconds(100))
                let before = try await state()
                var answer: String
                do {
                    let outcome = try await SPIWebView(view).perform(InteractionRequest(action: .keyPress, text: spelling), timeout: .seconds(5))
                    answer = "ok \(outcome.summary.map { "\"\($0)\"" } ?? "-")"
                } catch {
                    answer = "error \(error)"
                }
                try await Task.sleep(for: .milliseconds(700))
                let after = try await state()
                let log = after["log"] as? [[String: Any]] ?? []
                let downs = log.filter { $0["type"] as? String == "keydown" }.map { entry in
                    "\(entry["key"] ?? "?")/\(entry["code"] ?? "?")/\(entry["keyCode"] ?? "?")\(entry["isTrusted"] as? Bool == true ? "" : "!")"
                }
                let presses = log.filter { $0["type"] as? String == "keypress" }.count
                let inputs = log.filter { $0["type"] as? String == "input" }.map { "\($0["inputType"] ?? "?")" }
                let shown = spelling.unicodeScalars.map { $0.value < 0x20 || $0.value > 0x7E ? String(format: "U+%04X", $0.value) : String($0) }.joined()
                print("KEY-MEASURE \(name) [\(shown)]: \(answer); keydowns \(downs); keypress \(presses); input \(inputs); "
                    + "value \(after["value"] ?? "?") caret \(before["caret"] ?? "?")->\(after["caret"] ?? "?") "
                    + "scrollY \(before["scrollY"] ?? "?")->\(after["scrollY"] ?? "?") focus \(after["focused"] ?? "?")")
            }
        }
        print("KEY-MEASURE beeps \(BeepAttribution.suppressedBeepCount(for: view)); windows visible \(NSApp.windows.filter(\.isVisible).count)")
        try? await engine.closeTab(tab)
        server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
        #expect(!NSApp.isActive)
    }

    @Test("every named key by the NSEvent route on a live tab (parked at alpha 0 off every display): what the page saw",
          .runLimit(.minutes(3)), .runsAlone)
    func measureNSEvent() async throws {
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: "named keys nsevent")
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.pinInputRoute(.nsevent)
        engine.treatAsMissing(SPIDisableList(entries: ["_performInteraction:"]))
        engine.actionabilityCap = .zero
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        try await engine.setHostingMode(.live, for: session)
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        defer {
            view.window?.orderOut(nil)
            sentinel.stop()
            server.stop()
        }
        try #require(NativePopupSuppression.menuRoute == .menuGate)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url("press-named-keys.html")), timeout: .seconds(30))
        try #require(view.window is NativePopupSuppression.HostWindow)

        func state() async throws -> [String: Any] {
            let text = try await view.callAsyncJavaScript("return JSON.stringify(__fixture.report().state)", arguments: [:],
                                                          in: nil, contentWorld: .page) as? String ?? "{}"
            return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
        }
        for name in KeyPress.namedKeys {
            _ = try await view.callAsyncJavaScript("__fixture.reset(); return true", arguments: [:], in: nil, contentWorld: .page)
            try await Task.sleep(for: .milliseconds(100))
            let before = try await state()
            let beeps = AppKitPatches.suppressedBeepCount
            var answer: String
            do {
                let outcome = try await engine.perform(.press(keys: name, target: nil), in: tab, timeout: .seconds(10))
                answer = "ok \(outcome.route?.rawValue ?? "-") \(outcome.summary ?? "-")"
            } catch {
                answer = "error \(error)"
            }
            try await Task.sleep(for: .milliseconds(700))
            let after = try await state()
            let log = after["log"] as? [[String: Any]] ?? []
            let downs = log.filter { $0["type"] as? String == "keydown" }.map { entry in
                "\(entry["key"] ?? "?")/\(entry["code"] ?? "?")/\(entry["keyCode"] ?? "?")\(entry["isTrusted"] as? Bool == true ? "" : "!")"
            }
            let presses = log.filter { $0["type"] as? String == "keypress" }.count
            let inputs = log.filter { $0["type"] as? String == "input" }.map { "\($0["inputType"] ?? "?")" }
            print("KEY-MEASURE-NSEVENT \(name): \(answer); keydowns \(downs); keypress \(presses); input \(inputs); "
                + "value \(after["value"] ?? "?") caret \(before["caret"] ?? "?")->\(after["caret"] ?? "?") "
                + "scrollY \(before["scrollY"] ?? "?")->\(after["scrollY"] ?? "?") focus \(after["focused"] ?? "?") "
                + "beeps swallowed \(AppKitPatches.suppressedBeepCount - beeps)")
        }
        // Pages that cannot scroll: the scrolling keys then have nothing to do. press-named-keys.html?short=1 leaves them
        // unhandled; press-keys.html handles them in the field (preventDefault).
        for page in ["press-named-keys.html?short=1", "press-keys.html"] {
            _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
            for name in ["Home", "End", "PageUp", "PageDown", "Space", "Backspace"] {
                _ = try await view.callAsyncJavaScript("__fixture.reset(); return true", arguments: [:], in: nil, contentWorld: .page)
                try await Task.sleep(for: .milliseconds(100))
                let before = try await state()
                let beeps = AppKitPatches.suppressedBeepCount
                let attributed = BeepAttribution.suppressedBeepCount(for: view)
                let outcome = try? await engine.perform(.press(keys: name, target: nil), in: tab, timeout: .seconds(10))
                try await Task.sleep(for: .milliseconds(700))
                let after = try await state()
                let logged = after["keys"] as? [[String: Any]] ?? after["log"] as? [[String: Any]] ?? []
                let downs = logged.filter { $0["type"] as? String == "keydown" }.map { "\($0["key"] ?? "?")/\($0["code"] ?? "?")" }
                func length(_ state: [String: Any]) -> Int { state["length"] as? Int ?? (state["value"] as? String)?.count ?? -1 }
                print("KEY-MEASURE-NSEVENT \(page) \(name): \(outcome?.route?.rawValue ?? "failed"); keydowns \(downs); caret "
                    + "\(before["caret"] ?? "?")->\(after["caret"] ?? "?") length \(length(before))->\(length(after)) scrollY \(after["scrollY"] ?? "-") "
                    + "beeps swallowed \(AppKitPatches.suppressedBeepCount - beeps), attributed \(BeepAttribution.suppressedBeepCount(for: view) - attributed)")
            }
        }
        #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty)
        #expect(!NSApp.isActive)
        for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
    }
}
