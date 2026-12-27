import Foundation
import SPIGuard
import WebKit

/// One frame of the page, as the probe found it.
struct ProbeFrame {
    let index: Int
    let parent: Int?
    /// The frame's position in its parent's `iframe, frame` list.
    let elementIndex: Int?
    let depth: Int
    /// nil for the main frame, which scripts address as nil.
    let info: WKFrameInfo?
    let url: URL?
    let origin: String

    var isMain: Bool { info == nil }

    func json(fullURLs: Bool) -> [String: Any] {
        ["index": index, "parent": parent as Any, "depth": depth, "origin": origin,
         "url": JSONValues.describe(url, full: fullURLs)]
    }
}

/// Runs the probe's scripts in any frame, in the probe's own content world.
@MainActor
struct FrameScripting {
    let webView: WKWebView

    /// Isolated from the page and from the engine's agent world, with JS handles enabled so a
    /// frame element resolves to its `WKFrameInfo` across origins (spike 9). Public API.
    static let world: WKContentWorld = {
        let configuration = WKContentWorld.Configuration()
        configuration.jsHandleCreationEnabled = true
        return WKContentWorld(configuration: configuration)
    }()

    /// Runs `body` in `frame` (nil for the main frame) and returns its value.
    func run(_ body: String, _ arguments: [String: Any] = [:], in frame: WKFrameInfo?,
             timeout: Duration = .seconds(5)) async throws -> Any? {
        let outcome: Unchecked<Result<Any, any Error>>
        do {
            outcome = try await awaitCallback("frame script", timeout: timeout) { done in
                webView.callAsyncJavaScript(body, arguments: arguments, in: frame, in: Self.world) { result in
                    done(Unchecked(result))
                }
            }
        } catch {
            throw ProbeError.timedOut("a script in \(frame == nil ? "the main frame" : "a subframe") (\(timeout))")
        }
        return try outcome.value.get()
    }

    /// Every frame, breadth first from the main frame, at most `limit` and six levels deep.
    func enumerate(limit: Int = 64) async -> [ProbeFrame] {
        var frames = [ProbeFrame(index: 0, parent: nil, elementIndex: nil, depth: 0, info: nil,
                                 url: webView.url, origin: Self.origin(of: webView.url))]
        var cursor = 0
        while cursor < frames.count, frames.count < limit {
            let parent = frames[cursor]
            cursor += 1
            guard parent.depth < 6, let count = (try? await run(ProbeScripts.childFrameCount, in: parent.info)) as? Int else { continue }
            for element in 0..<count where frames.count < limit {
                guard let info = await childFrame(element, of: parent) else { continue }
                frames.append(ProbeFrame(index: frames.count, parent: parent.index, elementIndex: element,
                                         depth: parent.depth + 1, info: info, url: info.request.url,
                                         origin: Self.origin(of: info.securityOrigin)))
            }
        }
        return frames
    }

    /// The `WKFrameInfo` of the `element`th frame element in `parent`.
    private func childFrame(_ element: Int, of parent: ProbeFrame) async -> WKFrameInfo? {
        guard let handle = (try? await run(ProbeScripts.childFrameHandle, ["index": element], in: parent.info)) as? WKJSHandle else {
            return nil
        }
        let box: Unchecked<WKFrameInfo?>? = try? await awaitCallback("window proxy frame", timeout: .seconds(3)) { done in
            handle.getWindowProxyFrame { frame in done(Unchecked(frame)) }
        }
        return box?.value ?? nil
    }

    static func origin(of url: URL?) -> String {
        guard let url, let scheme = url.scheme else { return "none" }
        return "\(scheme)://\(url.host ?? "")" + (url.port.map { ":\($0)" } ?? "")
    }

    static func origin(of origin: WKSecurityOrigin) -> String {
        "\(origin.protocol)://\(origin.host)" + (origin.port != 0 ? ":\(origin.port)" : "")
    }
}
