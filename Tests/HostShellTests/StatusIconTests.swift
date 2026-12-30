import AppKit
import Foundation
import Testing

@testable import HostShell

@Suite("Status icon state")
struct StatusIconStateTests {
    private func assess(_ inputs: StatusIconInputs, problems: [String] = []) -> StatusIconAssessment {
        StatusIconAssessment.assess(inputs, problems: problems)
    }

    @Test("no sessions, waiting and acting follow the registry")
    func basicStates() {
        #expect(assess(StatusIconInputs()).state == .noSessions)
        #expect(assess(StatusIconInputs(sessionCount: 2)).state == .waiting)
        #expect(assess(StatusIconInputs(sessionCount: 2, callsInFlight: 1)).state == .acting)
    }

    @Test("a session that needs the user outranks acting")
    func needsYou() {
        #expect(assess(StatusIconInputs(sessionCount: 2, callsInFlight: 3, sessionsNeedingYou: 1)).state == .needsYou)
    }

    @Test("paused outranks everything and says why")
    func paused() {
        let assessment = assess(StatusIconInputs(sessionCount: 1, callsInFlight: 1, sessionsNeedingYou: 1, isPausedByUser: true))
        #expect(assessment.state == .pausedOrError)
        #expect(assessment.reasons == ["paused by you"])
    }

    @Test("the person's pause shows the slashed state over every other state, with or without sessions, and leads the reasons (ofs-ml8.13)")
    func pausedOverEverything() {
        let inputs: [StatusIconInputs] = [
            StatusIconInputs(isPausedByUser: true),
            StatusIconInputs(sessionCount: 3, isPausedByUser: true),
            StatusIconInputs(sessionCount: 3, callsInFlight: 2, isPausedByUser: true),
            StatusIconInputs(sessionCount: 3, callsInFlight: 2, sessionsNeedingYou: 2, isPausedByUser: true),
        ]
        for input in inputs {
            #expect(assess(input) == StatusIconAssessment(state: .pausedOrError, reasons: ["paused by you"]), "\(input)")
        }
        let withErrors = assess(StatusIconInputs(sessionCount: 1, isPausedByUser: true, deadHelperPIDs: [42]),
                                problems: ["capability popups.menu-gate is unavailable"])
        #expect(withErrors.state == .pausedOrError)
        #expect(withErrors.reasons == ["paused by you", "capability popups.menu-gate is unavailable", "helper 42 is no longer running"])
        #expect(assess(StatusIconInputs(sessionCount: 3, callsInFlight: 2, sessionsNeedingYou: 2)).state == .needsYou, "resumed, the others come back")
    }

    @Test("a missing capability is an error even with no sessions, and a missing popup menu gate is one (ofs-b29)")
    func capabilityError() {
        let assessment = assess(StatusIconInputs(), problems: ["capability popups.menu-gate is unavailable"])
        #expect(assessment.state == .pausedOrError)
        #expect(assessment.reasons == ["capability popups.menu-gate is unavailable"])
    }

    @Test("a dead helper is an error that names its pid")
    func deadHelper() {
        let assessment = assess(StatusIconInputs(sessionCount: 1, deadHelperPIDs: [4242]))
        #expect(assessment.state == .pausedOrError)
        #expect(assessment.reasons == ["helper 4242 is no longer running"])
    }

    @Test("the state names are the ones the harness reads")
    func names() {
        #expect(StatusIconState.allCases.map(\.rawValue) == ["no_sessions", "waiting", "acting", "needs_you", "paused_or_error"])
    }
}

/// Renders each state to a PNG under `build/status-icon/` (light and dark menubars, 8x) and checks
/// the pixels, because the menubar itself cannot be looked at from a test.
@MainActor
@Suite("Status icon rendering")
struct StatusIconRenderingTests {
    private static let scale = 8
    private static let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func makeRenderer() throws -> StatusIconRenderer {
        let assets = Self.repositoryRoot.appendingPathComponent("assets/menubar")
        let outline = try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-spotlight.svg")))
        let filled = try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-extended-spotlight-filled.svg")))
        return StatusIconRenderer(outline: outline, filled: filled)
    }

    /// The icon drawn on a transparent bitmap, tinted for a menubar when it is a template.
    private func bitmap(of icon: StatusIcon, tint: NSColor, appearance: NSAppearance.Name = .aqua, scale: Int = StatusIconRenderingTests.scale) throws -> NSBitmapImageRep {
        let side = Int(StatusIconRenderer.pointSize.width) * scale
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        // The drawing appearance decides which orange systemOrange resolves to (Increase Contrast has its own).
        try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            icon.image.draw(in: rect)
            if icon.image.isTemplate {
                tint.set()
                rect.fill(using: .sourceIn)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private func alpha(_ rep: NSBitmapImageRep, x: Double, y: Double) -> CGFloat {
        let pixelX = Int(x * Double(Self.scale)), pixelY = rep.pixelsHigh - 1 - Int(y * Double(Self.scale))
        return rep.colorAt(x: pixelX, y: pixelY)?.alphaComponent ?? 0
    }

    /// Pixels with ink between 0.95 and 1.65 pt from the slash line (top left to bottom right, 2.5 pt in).
    private func inkNearSlash(_ rep: NSBitmapImageRep) -> Int {
        let scale = Double(Self.scale), side = Double(rep.pixelsHigh) / scale
        let start = (x: 2.5, y: side - 2.5), end = (x: side - 2.5, y: 2.5)
        var count = 0
        for row in 0..<rep.pixelsHigh {
            for column in 0..<rep.pixelsWide {
                let x = (Double(column) + 0.5) / scale, y = (Double(rep.pixelsHigh - 1 - row) + 0.5) / scale
                let along = ((x - start.x) * (end.x - start.x) + (y - start.y) * (end.y - start.y)) / (2 * (side - 5) * (side - 5))
                guard along > 0, along < 1 else { continue }
                let distance = abs((x - start.x) * (end.y - start.y) - (y - start.y) * (end.x - start.x)) / ((side - 5) * 2.0.squareRoot())
                if distance > 0.95, distance < 1.65, (rep.colorAt(x: column, y: row)?.alphaComponent ?? 0) > 0.05 { count += 1 }
            }
        }
        return count
    }

    private func coverage(_ rep: NSBitmapImageRep) -> Int {
        (0..<rep.pixelsHigh).reduce(0) { total, y in
            total + (0..<rep.pixelsWide).filter { (rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.05 }.count
        }
    }

    private func writePreview(_ icons: [(StatusIconState, StatusIcon)]) throws {
        let directory = Self.repositoryRoot.appendingPathComponent("build/status-icon")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (appearance, background, tint) in [("light", NSColor.white, NSColor.black), ("dark", NSColor(white: 0.12, alpha: 1), NSColor.white)] {
            for (state, icon) in icons {
                let glyph = try bitmap(of: icon, tint: tint)
                let side = glyph.pixelsWide
                let composite = try #require(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                let context = try #require(NSGraphicsContext(bitmapImageRep: composite))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                background.setFill()
                NSRect(x: 0, y: 0, width: side, height: side).fill()
                let dim: CGFloat = icon.appearsDisabled ? 0.4 : 1
                glyph.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .sourceOver, fraction: dim, respectFlipped: false, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                let png = try #require(composite.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("\(state.rawValue)-\(appearance).png"))
            }
        }
    }

    /// The five states in one row per menu bar appearance (light, dark, and each with Increase Contrast), on a mock 24 pt
    /// bar at 4x, written to `build/status-icon/states-preview.png`. Nothing is captured from the screen.
    private func writeStatesPreview(_ icons: [(StatusIconState, StatusIcon)]) throws {
        let scale = 4, barHeight = 24 * scale, cell = 36 * scale, glyph = Int(StatusIconRenderer.pointSize.width) * scale
        let rows: [(NSAppearance.Name, NSColor, NSColor)] = [
            (.aqua, NSColor(white: 0.93, alpha: 1), .black),
            (.darkAqua, NSColor(white: 0.16, alpha: 1), .white),
            (.accessibilityHighContrastAqua, .white, .black),
            (.accessibilityHighContrastDarkAqua, .black, .white),
        ]
        let width = cell * icons.count, height = barHeight * rows.count
        let sheet = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: sheet))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        for (row, (appearance, background, tint)) in rows.enumerated() {
            let bottom = height - (row + 1) * barHeight
            background.setFill()
            NSRect(x: 0, y: bottom, width: width, height: barHeight).fill()
            for (column, (_, icon)) in icons.enumerated() {
                let image = try bitmap(of: icon, tint: tint, appearance: appearance, scale: scale)
                let target = NSRect(x: column * cell + (cell - glyph) / 2, y: bottom + (barHeight - glyph) / 2, width: glyph, height: glyph)
                image.draw(in: target, from: .zero, operation: .sourceOver, fraction: icon.appearsDisabled ? 0.4 : 1, respectFlipped: false, hints: nil)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let directory = Self.repositoryRoot.appendingPathComponent("build/status-icon")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #require(sheet.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("states-preview.png"))
    }

    /// Pixels where the alpha mask is set in one image and not the other.
    private func maskDifference(_ first: NSBitmapImageRep, _ second: NSBitmapImageRep) -> Int {
        var count = 0
        for y in 0..<first.pixelsHigh {
            for x in 0..<first.pixelsWide {
                let inFirst = (first.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5
                let inSecond = (second.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5
                if inFirst != inSecond { count += 1 }
            }
        }
        return count
    }

    @Test("needs-you differs from acting in the alpha mask: a dot in the top right corner and a gap around it (ofs-ml8.17)")
    func needsYouShape() throws {
        let renderer = try makeRenderer()
        let acting = try bitmap(of: renderer.icon(for: .acting), tint: .black)
        let needs = try bitmap(of: renderer.icon(for: .needsYou), tint: .black)
        // Shape, not colour: the acting glyph tinted orange would still match the mask, so compare masks only.
        let differing = maskDifference(acting, needs)
        let dotArea = Double.pi * Double(StatusIconRenderer.badgeRadius * StatusIconRenderer.badgeRadius) * Double(Self.scale * Self.scale)
        #expect(Double(differing) > dotArea * 0.9, "the masks differ by \(differing) px, the dot alone is about \(Int(dotArea))")
        let inset = Double(StatusIconRenderer.badgeInset)
        #expect(alpha(acting, x: 18 - inset, y: 18 - inset) < 0.05, "the corner is empty in acting, so the dot adds shape")
        #expect(alpha(needs, x: 18 - inset, y: 18 - inset) > 0.95, "the dot is solid in needs-you")
        // Legible at menu bar size: at 1x the dot still covers whole pixels.
        let small = try bitmap(of: renderer.icon(for: .needsYou), tint: .black, scale: 1)
        // (The point 14.25, 14.25 from the bottom left is pixel 14, row 3 from the top.)
        #expect((small.colorAt(x: 14, y: 3)?.alphaComponent ?? 0) > 0.9, "the dot is solid at 1x")
        // No other state matches needs-you's mask either.
        for state in [StatusIconState.noSessions, .waiting, .pausedOrError] {
            let other = try bitmap(of: renderer.icon(for: state), tint: .black)
            #expect(maskDifference(other, needs) > 100, "\(state) differs from needs-you")
        }
    }

    @Test("each state has its own concise, sentence case description that names no page content")
    func descriptions() {
        let expected: [StatusIconState: String] = [
            .noSessions: "Offstage, no sessions",
            .waiting: "Offstage, sessions are waiting",
            .acting: "Offstage, an agent is acting",
            .needsYou: "Offstage, a session needs you",
            .pausedOrError: "Offstage, paused or needs attention",
        ]
        for state in StatusIconState.allCases {
            #expect(state.accessibilityDescription == expected[state])
            #expect(state.accessibilityDescription.count < 45)
            #expect(state.accessibilityDescription.hasPrefix("Offstage, "))
            #expect(!state.accessibilityDescription.hasSuffix("."))
        }
        #expect(Set(StatusIconState.allCases.map(\.accessibilityDescription)).count == 5)
    }

    @Test("each state renders as specified, and the PNGs are written for inspection")
    func rendersAllStates() throws {
        let renderer = try makeRenderer()
        let icons = StatusIconState.allCases.map { ($0, renderer.icon(for: $0)) }
        try writePreview(icons)
        try writeStatesPreview(icons)
        let byState = Dictionary(uniqueKeysWithValues: icons)

        #expect(byState[.noSessions]?.appearsDisabled == true)
        #expect(byState[.waiting]?.appearsDisabled == false)
        for state in [StatusIconState.noSessions, .waiting, .acting, .pausedOrError] {
            #expect(byState[state]?.image.isTemplate == true, "\(state) is a template image")
        }
        #expect(byState[.needsYou]?.image.isTemplate == false)

        let outline = try bitmap(of: try #require(byState[.waiting]), tint: .black)
        let filled = try bitmap(of: try #require(byState[.acting]), tint: .black)
        #expect(coverage(filled) > coverage(outline) * 13 / 10, "filled covers clearly more than the outline")
    }

    @Test("needs-you is orange and opaque")
    func orange() throws {
        let rep = try bitmap(of: try makeRenderer().icon(for: .needsYou), tint: .black)
        let opaque = (0..<rep.pixelsHigh).flatMap { y in (0..<rep.pixelsWide).compactMap { rep.colorAt(x: $0, y: y) } }.filter { $0.alphaComponent > 0.95 }
        #expect(opaque.count > 100)
        let orange = NSColor.systemOrange.usingColorSpace(.deviceRGB)!
        for color in opaque.prefix(2000) {
            let rgb = try #require(color.usingColorSpace(.deviceRGB))
            #expect(abs(rgb.redComponent - orange.redComponent) < 0.05 && abs(rgb.greenComponent - orange.greenComponent) < 0.05
                    && abs(rgb.blueComponent - orange.blueComponent) < 0.05)
        }
    }

    @Test("the slashed state is at 75% alpha with the slash through the middle and a gap around it")
    func slashed() throws {
        let renderer = try makeRenderer()
        let slashed = try bitmap(of: renderer.icon(for: .pausedOrError), tint: .black)
        let outline = try bitmap(of: renderer.icon(for: .waiting), tint: .black)
        let maximum = (0..<slashed.pixelsHigh).flatMap { y in (0..<slashed.pixelsWide).map { slashed.colorAt(x: $0, y: y)?.alphaComponent ?? 0 } }.max() ?? 0
        #expect(abs(maximum - StatusIconRenderer.slashedAlpha) < 0.03, "peak alpha \(maximum)")
        #expect(alpha(slashed, x: 9, y: 9) > 0.7, "the slash crosses the middle")
        // The gap: ink within 0.95 to 1.65 pt of the slash line, which the outline has and the slashed icon cut away.
        let slashedInk = inkNearSlash(slashed), outlineInk = inkNearSlash(outline)
        #expect(outlineInk > 50, "the outline has ink where the gap will be (\(outlineInk))")
        #expect(slashedInk * 5 < outlineInk, "gap ink \(slashedInk) vs outline \(outlineInk)")
    }
}
