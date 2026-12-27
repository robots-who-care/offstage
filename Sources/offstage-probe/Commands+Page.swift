import Foundation
import OffstageEngine
import SPIGuard
import WebKit
@_spi(Check) import WebKitEngine

extension Probe {
    /// `navigate --url U` or `--back`, `--forward`, `--reload`.
    func navigate(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let target = try navigationTarget(arguments)
        let outcome = try await session.engine.navigate(session.tabID, to: target,
                                                        timeout: try arguments.seconds("timeout", default: 60))
        session.afterMainFrameLoad()
        var reply: [String: Any] = ["url": JSONValues.describe(outcome.url, full: options.showsFullURLs), "title": outcome.title as Any,
                                    "navigation": session.counters.json, "process": PageProcess.describe(try session.webView)]
        reply["after"] = try await settleAfterAction(arguments, on: session)
        return reply
    }

    /// The session, plus what the page reports about itself unless `--no-page` (reading the page
    /// wakes a suspended process).
    func state(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        var reply = describe(session)
        reply["title"] = (try? session.webView.title) as Any
        reply["windowsOnDisplay"] = WindowCensus.ownWindowsOnDisplay()
        reply["focus"] = focus.json
        if !arguments.flag("no-page") {
            reply["page"] = try await FrameScripting(webView: try session.webView).run(ProbeScripts.pageState, in: nil)
        }
        return reply
    }

    /// Frame rate and timer ticks over `--ms` (default 1000), with the visibility state.
    func cadence(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let milliseconds = try arguments.int("ms") ?? 1000
        let value = try await FrameScripting(webView: try session.webView)
            .run(ProbeScripts.cadence, ["ms": milliseconds], in: nil, timeout: .milliseconds(milliseconds + 15_000))
        return ["cadence": value as Any, "process": PageProcess.describe(try session.webView)]
    }

    func frames(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let frames = await FrameScripting(webView: try session(arguments).webView).enumerate()
        return ["count": frames.count, "frames": frames.map { $0.json(fullURLs: options.showsFullURLs) }]
    }

    /// Every frame's innerText from an isolated world (the main frame through the engine's
    /// `read`), written to a file; the reply has the path, per-frame sizes and a preview.
    func text(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let scripting = FrameScripting(webView: try session.webView)
        let frames = await scripting.enumerate()
        var sections: [String] = []
        var sizes: [[String: Any]] = []
        for frame in frames {
            let body = try await frameText(frame, session: session, scripting: scripting)
            sections.append("=== frame \(frame.index) \(frame.origin) ===\n\(body)")
            sizes.append(["index": frame.index, "origin": frame.origin, "characters": body.count])
        }
        let combined = sections.joined(separator: "\n\n")
        let file = output.file("text", session: session.name, extension: "txt")
        try output.write(Data(combined.utf8), to: file)
        return ["path": file.path, "frames": sizes, "preview": String(combined.prefix(try arguments.int("preview") ?? 1500))]
    }

    /// WebKit's own text extraction with every subframe passed in, written to a file. Node ids
    /// in it work with `click --uid`.
    func snapshot(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let webView = try session.webView
        let subframes = await FrameScripting(webView: webView).enumerate().compactMap(\.info)
        let request = ExtractionRequest(format: .textTree, nodeIdentifiers: .interactive, includesRects: arguments.flag("rects"))
        let extraction = try await SPIWebView(webView).extractText(request, additionalFrames: subframes, timeout: .seconds(20))
        let file = output.file("snapshot", session: session.name, extension: "txt")
        try output.write(Data(extraction.text.utf8), to: file)
        return ["path": file.path, "characters": extraction.text.count, "subframes": subframes.count,
                "preview": String(extraction.text.prefix(try arguments.int("preview") ?? 1500))]
    }

    /// `eval --js BODY`: the engine's isolated-world evaluate in the main frame, or with
    /// `--frame N` the probe's isolated world in that frame.
    func evaluate(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let script = try arguments.required("js")
        let timeout = try arguments.seconds("timeout", default: 30)
        guard let frameIndex = try arguments.int("frame") else {
            let value = try await session.engine.evaluate(script, arguments: [:], in: session.tabID, timeout: timeout)
            return ["value": JSONValues.value(value), "world": "engine agent world, main frame"]
        }
        let scripting = FrameScripting(webView: try session.webView)
        let frames = await scripting.enumerate()
        guard frames.indices.contains(frameIndex) else { throw ProbeError.notFound("frame \(frameIndex); the page has \(frames.count)") }
        let value = try await scripting.run(script, in: frames[frameIndex].info, timeout: timeout)
        return ["value": value as Any, "world": "probe world, frame \(frameIndex)"]
    }

    /// `eval-all --sessions A,B --js BODY`: starts the script in every session at once and
    /// waits for all, so the pages run it concurrently.
    func evaluateConcurrently(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let targets = try arguments.required("sessions").split(separator: ",").map { name throws(ProbeError) in
            try session(named: String(name))
        }
        let script = try arguments.required("js")
        let timeout = try arguments.seconds("timeout", default: 30)
        let runs = targets.map { target in
            Task { @MainActor in
                await ConcurrentEvaluation.run(script, in: target, timeout: timeout)
            }
        }
        var results: [String: Any] = [:]
        for run in runs {
            let evaluation = await run.value
            results[evaluation.session] = evaluation.json
        }
        return ["results": results]
    }

    // MARK: Helpers

    private func navigationTarget(_ arguments: ProbeArguments) throws(ProbeError) -> NavigationTarget {
        if arguments.flag("back") { return .back }
        if arguments.flag("forward") { return .forward }
        if arguments.flag("reload") { return .reload }
        let text = try arguments.required("url")
        guard let url = URL(string: text), url.scheme != nil else { throw .invalid("--url needs a full URL, not \(text)") }
        return .url(url)
    }

    private func frameText(_ frame: ProbeFrame, session: ProbeSession, scripting: FrameScripting) async throws -> String {
        if frame.isMain {
            return try await session.engine.read(session.tabID, as: .text, timeout: .seconds(15)).body
        }
        do {
            return try await scripting.run(ProbeScripts.innerText, in: frame.info, timeout: .seconds(5)) as? String ?? ""
        } catch {
            return "(unreadable: \(error))"
        }
    }
}

/// One session's part of `eval-all`.
struct ConcurrentEvaluation: Sendable {
    let session: String
    let value: ScriptValue?
    let error: String?
    let milliseconds: Double

    @MainActor
    static func run(_ script: String, in target: ProbeSession, timeout: Duration) async -> ConcurrentEvaluation {
        let started = ContinuousClock.now
        do {
            let value = try await target.engine.evaluate(script, arguments: [:], in: target.tabID, timeout: timeout)
            return ConcurrentEvaluation(session: target.name, value: value, error: nil,
                                        milliseconds: started.duration(to: .now).milliseconds)
        } catch {
            return ConcurrentEvaluation(session: target.name, value: nil, error: String(describing: error),
                                        milliseconds: started.duration(to: .now).milliseconds)
        }
    }

    var json: [String: Any] {
        ["value": value.map(JSONValues.value) as Any, "error": error as Any, "ms": milliseconds]
    }
}
