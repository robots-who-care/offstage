import CoreGraphics
import Foundation
import SPIGuard
import WebKit

/// Takes sampled refs or uids from a reader's output and checks, for each, that it resolves to
/// the node the line describes and that the input route built on it lands there: a trusted SPI
/// hover (no navigation, unlike a click), read back by a recorder in the reader world.
@MainActor
struct RefSampler {
    let page: PageHost

    /// Installs the hover recorder in the reader world of the current document.
    func prepare() async throws {
        _ = try await page.scripts.json(Scripts.installHoverRecorder, in: ReaderWorld.world)
    }

    // MARK: Playwright refs: aria-ref, then a main-frame point

    /// A ref becomes an input target the way `ofs-1t4.2` proposes: resolved in the isolated
    /// world, mapped to a main-frame point, sent as `_performInteraction` at that location.
    func checkPlaywright(_ line: SnapshotLine) async -> [String: Any] {
        var record = line.json
        do {
            let (reply, resolveMs) = try await Measure.timed {
                try await page.scripts.json(Scripts.playwrightPrepare, arguments(for: line, key: "ref"), in: ReaderWorld.world)
            }
            let prepared = reply as? [String: Any] ?? [:]
            record["resolveMs"] = resolveMs
            record["description"] = prepared["description"]
            record["target"] = prepared["target"]
            if let error = prepared["error"] { record["error"] = error }
            record["jsHandle"] = (try? await page.scripts.handle(Scripts.playwrightHandle, ["ref": line.id], in: ReaderWorld.world)) != nil
            if let target = prepared["target"] as? [String: Any], let point = target["point"] as? [Double], point.count == 2 {
                let request = InteractionRequest(action: .hover, location: CGPoint(x: point[0], y: point[1]))
                record["hover"] = await hover(request)
            }
        } catch {
            record["error"] = String(describing: error)
        }
        return record
    }

    // MARK: Extraction uids: handle, marker bridge, then the uid or a point

    /// How an extraction uid becomes the input target.
    enum UIDRoute: String {
        /// `_performInteraction` with the uid as its node identifier: WebKit picks the spot.
        case node
        /// The isolated-world point of the element the uid resolved to, as for Playwright refs.
        case point
    }

    /// A uid resolves through the extraction's handle lookup (page world only), the marker bridge
    /// carries it to the reader world for judging, and the hover goes by `route`.
    func checkExtraction(_ line: SnapshotLine, in extraction: TextExtraction, route: UIDRoute) async -> [String: Any] {
        var record = line.json
        let marker = UUID().uuidString
        do {
            let resolveStarted = ContinuousClock.now
            let handle = try await extraction.handle(forNodeIdentifier: line.id)
            record["handle"] = handle != nil
            var pageWorld = "null"
            if let handle {
                pageWorld = try await page.scripts.string(Scripts.markInPageWorld, ["element": handle, "marker": marker], in: .page)
            }
            record["pageWorld"] = pageWorld
            let reply = try await page.scripts.json(Scripts.extractionPrepare, arguments(for: line, key: "marker", value: marker),
                                                    in: ReaderWorld.world)
            record["resolveMs"] = resolveStarted.duration(to: .now).milliseconds
            let prepared = reply as? [String: Any] ?? [:]
            record["description"] = prepared["description"]
            record["target"] = prepared["target"]
            switch route {
            case .node:
                record["hover"] = await hover(InteractionRequest(action: .hover, nodeIdentifier: line.id))
            case .point:
                if let target = prepared["target"] as? [String: Any], let point = target["point"] as? [Double], point.count == 2 {
                    record["hover"] = await hover(InteractionRequest(action: .hover, location: CGPoint(x: point[0], y: point[1])))
                }
            }
        } catch {
            record["error"] = String(describing: error)
        }
        return record
    }

    // MARK: Shared

    /// Sends the hover and reads where the recorder saw it land.
    private func hover(_ request: InteractionRequest) async -> [String: Any] {
        var result: [String: Any] = [:]
        do {
            let (outcome, ms) = try await Measure.timed { try await SPIWebView(page.webView).perform(request, timeout: .seconds(5)) }
            result["ms"] = ms
            if let bounds = outcome.interactedElementBounds {
                result["bounds"] = [bounds.origin.x, bounds.origin.y, bounds.width, bounds.height].map { $0.rounded() }
            }
        } catch {
            result["spiError"] = String(describing: error)
        }
        if let verdict = try? await page.scripts.json(Scripts.hoverVerdict, in: ReaderWorld.world) as? [String: Any] {
            result.merge(verdict) { _, new in new }
        }
        return result
    }

    private func arguments(for line: SnapshotLine, key: String, value: String? = nil) -> [String: Any] {
        [key: value ?? line.id, "name": line.name, "role": line.role, "url": line.url ?? NSNull()]
    }
}

/// Shares and counts over a list of sample records, for the summary table.
enum SampleTally {
    static func summarize(_ records: [[String: Any]]) -> [String: Any] {
        let descriptions = records.map { $0["description"] as? [String: Any] ?? [:] }
        let hovers = records.map { $0["hover"] as? [String: Any] ?? [:] }
        let resolved = descriptions.filter { ($0["resolved"] as? Bool ?? false) && ($0["connected"] as? Bool ?? false) }
        let targets = records.map { $0["target"] as? [String: Any] ?? [:] }
        let checked = resolved.filter { checks(of: $0).contains { $0 != nil } }
        let intended = resolved.filter { !checks(of: $0).contains(false) }
        let hits = hovers.filter { $0["hit"] as? Bool ?? false }
        let trusted = hovers.filter { $0["trusted"] as? Bool ?? false }
        return [
            "samples": records.count,
            "resolved": resolved.count,
            "withACheck": checked.count,
            "intended": intended.count,
            "nameMismatch": resolved.filter { $0["nameMatches"] as? Bool == false }.count,
            "roleMismatch": resolved.filter { $0["roleMatches"] as? Bool == false }.count,
            "hrefMismatch": resolved.filter { $0["hrefMatches"] as? Bool == false }.count,
            "visible": resolved.filter { $0["visible"] as? Bool ?? false }.count,
            // The isolated-world hit test at the target point: the topmost element there is the
            // target or inside it (false behind an overlay).
            "hitTestOk": targets.filter { $0["hitOk"] as? Bool ?? false }.count,
            "hoverHit": hits.count,
            "hoverTrusted": trusted.count,
            "hoverSpiErrors": hovers.filter { $0["spiError"] != nil }.count,
            // Playwright: a reader-world WKJSHandle made for the element; extraction: the uid's handle lookup.
            "handles": records.filter { ($0["jsHandle"] as? Bool ?? false) || ($0["handle"] as? Bool ?? false) }.count,
            "medianResolveMs": Measure.median(records.compactMap { $0["resolveMs"] as? Double }) as Any,
            "medianHoverMs": Measure.median(hovers.compactMap { $0["ms"] as? Double }) as Any,
        ]
    }

    /// The name, role and link checks: true, false, or nil when the line gives nothing to check.
    private static func checks(of description: [String: Any]) -> [Bool?] {
        ["nameMatches", "roleMatches", "hrefMatches"].map { description[$0] as? Bool }
    }
}
