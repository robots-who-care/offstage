import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

extension Probe {
    /// `click --selector CSS | --text VISIBLE | --uid NODE [--nth N] [--frame N] [--route nsevent]`.
    /// Clicks go through the engine's SPI interaction by location (any frame) or by node id.
    func click(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        if let node = arguments.string("uid") {
            let outcome = try await session.engine.perform(.click(.node(node)), in: session.tabID, timeout: .seconds(10))
            var reply: [String: Any] = ["uid": node, "route": "spi", "summary": outcome.summary as Any]
            reply["after"] = try await settleAfterAction(arguments, on: session)
            return reply
        }
        let target = try await locate(in: session, arguments, textKey: "text")
        var reply = target.json(fullURLs: options.showsFullURLs)
        if arguments.string("route") == "nsevent" {
            reply["nsevent"] = try await clickWithEvents(in: session, at: target.point)
            reply["route"] = "nsevent"
        } else {
            let point = ElementTarget.point(x: Double(target.point.x), y: Double(target.point.y))
            let outcome = try await session.engine.perform(.click(point), in: session.tabID, timeout: .seconds(10))
            reply["route"] = "spi"
            reply["summary"] = outcome.summary as Any
        }
        reply["after"] = try await settleAfterAction(arguments, on: session)
        return reply
    }

    /// `type --text T | --secret NAME [--selector CSS | --target-text VISIBLE] [--frame N]`:
    /// clicks the target to focus it, then sends real key presses through the SPI key route, with no focus check between
    /// keys. `readBack` then says whether the focused element (in the main frame) still ends with the text, and its length
    /// (ofs-03s): a page that took the focus away or wrote a stale value back as the keys went in shows there, where it
    /// would otherwise pass for a whole value. Neither the reply nor the action log carries the text.
    func type(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let text = try typedText(arguments)
        var reply: [String: Any] = ["characters": text.count]
        if arguments.string("selector") != nil || arguments.string("target-text") != nil {
            let target = try await locate(in: session, arguments, textKey: "target-text")
            _ = try await session.engine.perform(.click(.point(x: Double(target.point.x), y: Double(target.point.y))),
                                                 in: session.tabID, timeout: .seconds(10))
            reply["focused"] = target.json(fullURLs: options.showsFullURLs)
        }
        _ = try await session.engine.perform(.press(keys: text, target: nil), in: session.tabID, timeout: .seconds(30))
        if let readBack = try? await FrameScripting(webView: try session.webView).run(ProbeScripts.typedReadBack, ["text": text], in: nil) {
            reply["readBack"] = readBack
        }
        reply["after"] = try await settleAfterAction(arguments, on: session)
        return reply
    }

    /// `press --key Enter [--times N]`: one key (or key name) into whatever has focus.
    func press(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let key = try arguments.required("key")
        let times = try arguments.int("times") ?? 1
        for _ in 0..<max(times, 1) {
            _ = try await session.engine.perform(.press(keys: key, target: nil), in: session.tabID, timeout: .seconds(10))
        }
        var reply: [String: Any] = ["key": key, "times": max(times, 1)]
        reply["after"] = try await settleAfterAction(arguments, on: session)
        return reply
    }

    // MARK: Helpers

    private func locate(in session: ProbeSession, _ arguments: ProbeArguments, textKey: String) async throws -> LocatedElement {
        let query = ElementQuery(selector: arguments.string("selector"), text: arguments.string(textKey),
                                 nth: try arguments.int("nth") ?? 0, frameIndex: try arguments.int("frame"))
        guard query.selector != nil || query.text != nil else { throw ProbeError.missingArgument("selector or --\(textKey)") }
        let target = try await ElementLocator(webView: try session.webView).locate(query)
        if target.isPicker, !arguments.flag("allow-picker"), session.placement != .visible {
            throw ProbeError.refused("\(query.summary) is a select, date, color or datalist control; clicking it in a hidden session can open a native picker (ofs-vhe.24). Pass --allow-picker to click anyway")
        }
        return target
    }

    private func typedText(_ arguments: ProbeArguments) throws -> String {
        if let name = arguments.string("secret") {
            guard let value = secrets[name] else { throw ProbeError.notFound("remembered secret \(name); run offstage-probe secret --remember \(name)") }
            return value
        }
        return try arguments.required("text")
    }

    /// The NSEvent route as spike 1 ran it, opted into with `serve --nsevent`: the parked window
    /// made key for the instant, the web view made first responder, a mouse down, 30 ms, a mouse
    /// up. The preparation and the mouse down run in one injection scope and the mouse up in
    /// another. Spike 1's active-app override is not installed (ofs-5uz.1 measured the probe's
    /// scoped one inert; ofs-5uz.27 removed it), so the reply reports whether the window became
    /// key and the app reported active. The app is never activated.
    private func clickWithEvents(in session: ProbeSession, at point: CGPoint) async throws -> [String: Any] {
        guard options.enablesNSEventRoute else { throw ProbeError.refused("start the probe with --nsevent for the NSEvent route") }
        guard session.placement == .offscreen, let window = session.parking.window else {
            throw ProbeError.refused("the NSEvent route needs the page parked offscreen: reveal --to offscreen first")
        }
        let webView = try session.webView
        window.acceptsKeyFocus = true
        defer { window.acceptsKeyFocus = false }
        let viewPoint = NSPoint(x: point.x, y: webView.isFlipped ? point.y : webView.bounds.height - point.y)
        let location = webView.convert(viewPoint, to: nil)
        let prepared = try InjectionScope.injecting {
            window.makeKey()
            window.makeFirstResponder(webView)
            let facts = (isKey: window.isKeyWindow, isFirstResponder: window.firstResponder === webView,
                         reportsActive: NSApp.isActive, isVisible: window.isVisible)
            try send(.leftMouseDown, at: location, to: window)
            return facts
        }
        try await Task.sleep(for: .milliseconds(30))
        try InjectionScope.injecting { try send(.leftMouseUp, at: location, to: window) }
        return ["windowIsKey": prepared.isKey, "webViewIsFirstResponder": prepared.isFirstResponder,
                "applicationClass": String(describing: Swift.type(of: NSApp as NSApplication)),
                "applicationReportsActive": prepared.reportsActive, "windowIsVisible": prepared.isVisible,
                "applicationReportsActiveAfter": NSApp.isActive]
    }

    private func send(_ type: NSEvent.EventType, at location: NSPoint, to window: NSWindow) throws {
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else {
            throw ProbeError.invalid("AppKit made no mouse event")
        }
        window.sendEvent(event)
    }
}
