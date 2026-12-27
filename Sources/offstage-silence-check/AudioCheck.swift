import AppKit
import Darwin
import Foundation
import OffstageEngine
import SPIGuard
@_spi(Check) import WebKitEngine

/// One observation of Core Audio during the audio check.
struct AudioObservation: Codable {
    /// What the session was doing when the page's output was sampled.
    var phase: String
    var isSessionMuted: Bool
    /// The page's audio state, `running` once the fixture's audio has started (it is never reset).
    var pageAudioState: String
    /// The audio element as the page sees it: ready state, paused, network state.
    var pageElementState: String
    /// Pids of this app's WebKit processes that were running output.
    var pidsRunningOutput: [Int32]
    /// Pids outside this app that were running output, for diagnosing a measurement that sees nothing.
    var otherPidsRunningOutput: [Int32]
    /// Seconds a muted phase waited for the page's output stream to open before watching for quiet
    /// (ofs-gj9): 0 when it was already open; nil when none opened within the wait, or for the control.
    var secondsUntilOpen: Double?
    /// Seconds a muted phase waited for the output stream to stop after it opened (or after the wait
    /// for it to open ran out); 0 when it was already quiet. nil for the control.
    var secondsUntilQuiet: Double?
    /// WebKit's own report of the page's audio mute bit; nil when the mute SPI is not in use.
    var webKitReportsMuted: Bool?
    /// True when the phase behaved as required. Unmuted (the control): the app's processes run
    /// output and WebKit does not report the page muted. Muted: none of them runs output once
    /// the stream has wound down, and with the page mute WebKit reports the bit set.
    var isAsExpected: Bool
}

/// What the audio check saw.
struct AudioReport: Codable {
    var muteMethod: AudioMuteMethod
    var observations: [AudioObservation]
    var tabOpenedWhileMutedStaysMuted: Bool
    /// True when some muted phase still showed an output stream after the wind-down. Expected false.
    var streamStaysOpenWhileMuted: Bool
    var passed: Bool
}

/// Plays a silent fixture in a hidden session and asks Core Audio whether the app's WebKit
/// processes run output: with the fallback, none while muted (the default); either way output after
/// the user unmutes (the control case, which proves the measurement can see output), and muted
/// again after muting, after a navigation and in a tab opened later.
@MainActor
final class AudioCheck {
    private static let quietWindow: Duration = .seconds(2)
    /// How long a muted phase waits for the page's stream to open before it watches for quiet. With the page mute
    /// WebKit keeps a stream open carrying silence for a while, and it was seen opening up to about 2 s after the page's
    /// audio started, inside the quiet window, which then saw it (ofs-gj9). Generous, as a phase whose stream does not
    /// open (the fallback mute) pays it in full.
    private static let openTimeout: Duration = .seconds(5)
    private static let outputTimeout: Duration = .seconds(8)
    private static let windDownTimeout: Duration = .seconds(30)

    let engine: WebKitEngine
    private var hostWindows: [NSWindow] = []

    init(engine: WebKitEngine) {
        self.engine = engine
    }

    func run() async throws -> AudioReport {
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await openHostedTab(in: session)
        _ = try await engine.navigate(tab, to: .url(Fixtures.silentAudio), timeout: .seconds(10))
        try await startPageAudio(in: tab)

        var observations: [AudioObservation] = []
        observations.append(try await observe(phase: "muted by default", session: session, tab: tab, expectsOutput: false))
        try await engine.setAudioMuted(false, for: session)
        try await startPageAudio(in: tab, mustPlay: true)
        observations.append(try await observe(phase: "unmuted on request (control)", session: session, tab: tab, expectsOutput: true))
        try await engine.setAudioMuted(true, for: session)
        observations.append(try await observe(phase: "muted again", session: session, tab: tab, expectsOutput: false))
        observations.append(try await observeAfterNavigation(session: session, tab: tab))

        let inherited = try await newTabStaysMuted(session: session)
        let passed = observations.allSatisfy(\.isAsExpected) && inherited
        let method = try await engine.silenceDiagnostics(of: session).audioMuteMethod
        let streamOpen = observations.contains { $0.isSessionMuted && !$0.pidsRunningOutput.isEmpty }
        return AudioReport(muteMethod: method, observations: observations, tabOpenedWhileMutedStaysMuted: inherited,
                           streamStaysOpenWhileMuted: streamOpen, passed: passed)
    }

    /// A tab whose web view sits in a window that is never shown. A view with no window cannot
    /// load media at all, so it could never play and the measurement would prove nothing. The
    /// window is not ordered in: the window server never lists it.
    private func openHostedTab(in session: SessionID) async throws -> TabID {
        let tab = try await engine.openTab(in: session)
        let window = NSWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1280, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = try engine.webView(of: tab)
        hostWindows.append(window)
        return tab
    }

    /// A trusted click on the fixture's button, which the autoplay policy needs. The page must
    /// start playing when `mustPlay` is set. By default only the page mute is required to let
    /// it play while muted: the fallback suspends playback, so the page is refused (which is the
    /// silence it promises) and only the click is made.
    private func startPageAudio(in tab: TabID, mustPlay: Bool? = nil) async throws {
        _ = try await engine.perform(.click(.point(x: Fixtures.buttonCenter.x, y: Fixtures.buttonCenter.y)), in: tab, timeout: .seconds(5))
        if try mustPlay ?? SPIRegistry.isUsable(.pageAudioMute) { try await waitForPageAudio(in: tab) }
    }

    private func waitForPageAudio(in tab: TabID) async throws {
        let deadline = ContinuousClock.now + Self.outputTimeout
        while ContinuousClock.now < deadline {
            if try await pageAudioState(of: tab) == "running" { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        let state = try await engine.evaluate("return JSON.stringify({...document.body.dataset})", arguments: [:], in: tab, timeout: .seconds(3))
        throw CheckFailure("the fixture's audio element never started; page state \(state)")
    }

    private func pageAudioState(of tab: TabID) async throws -> String {
        try await pageDataset("audio", of: tab)
    }

    private func pageDataset(_ key: String, of tab: TabID) async throws -> String {
        let value = try await engine.evaluate("return document.body.dataset[key] ?? ''", arguments: ["key": .string(key)], in: tab, timeout: .seconds(3))
        if case .string(let state) = value { return state }
        return ""
    }

    private func observe(phase: String, session: SessionID, tab: TabID, expectsOutput: Bool) async throws -> AudioObservation {
        let pids = try webKitProcessIdentifiers()
        var openAfter: Double?
        if !expectsOutput {
            openAfter = await waitForStreamToOpen(among: pids)?.seconds
        }
        let started = ContinuousClock.now
        let running = expectsOutput ? await waitForOutput(among: pids) : await watchQuiet(among: pids)
        let quietAfter = expectsOutput ? nil : (ContinuousClock.now - started - Self.quietWindow).seconds
        WindowGuard.abortIfAnyWindowIsOnScreen(during: phase)
        let reported = try webKitReportsMuted(tab)
        return AudioObservation(
            phase: phase, isSessionMuted: try await engine.isAudioMuted(of: session),
            pageAudioState: try await pageAudioState(of: tab), pageElementState: try await pageDataset("element", of: tab),
            pidsRunningOutput: running.sorted(),
            otherPidsRunningOutput: CoreAudioOutput.processes().filter { $0.isRunningOutput && !pids.contains($0.pid) }.map(\.pid).sorted(),
            secondsUntilOpen: openAfter, secondsUntilQuiet: quietAfter, webKitReportsMuted: reported,
            isAsExpected: isAsExpected(expectsOutput: expectsOutput, running: running, reportedMuted: reported))
    }

    private func isAsExpected(expectsOutput: Bool, running: Set<pid_t>, reportedMuted: Bool?) -> Bool {
        if expectsOutput { return !running.isEmpty && reportedMuted != true }
        return (reportedMuted ?? true) && running.isEmpty
    }

    /// WebKit's report of the page's audio mute bit, or nil when the fallback is in use.
    private func webKitReportsMuted(_ tab: TabID) throws -> Bool? {
        guard SPIRegistry.isUsable(.pageAudioMute) else { return nil }
        return try SPIWebView(engine.webView(of: tab)).isPageAudioMuted()
    }

    /// Navigating a muted page to a fresh fixture keeps it muted: the state belongs to the page.
    private func observeAfterNavigation(session: SessionID, tab: TabID) async throws -> AudioObservation {
        _ = try await engine.navigate(tab, to: .url(Fixtures.silentAudio), timeout: .seconds(10))
        try await startPageAudio(in: tab)
        return try await observe(phase: "muted, after navigating", session: session, tab: tab, expectsOutput: false)
    }

    /// A tab opened in a muted session must not play, with no further call.
    private func newTabStaysMuted(session: SessionID) async throws -> Bool {
        let tab = try await openHostedTab(in: session)
        _ = try await engine.navigate(tab, to: .url(Fixtures.silentAudio), timeout: .seconds(10))
        try await startPageAudio(in: tab)
        if let reported = try webKitReportsMuted(tab) { return reported }
        let pids = try webKitProcessIdentifiers()
        _ = await waitForStreamToOpen(among: pids)
        return await watchQuiet(among: pids).isEmpty
    }

    private func webKitProcessIdentifiers() throws -> Set<pid_t> {
        var pids: Set<pid_t> = [getpid()]
        do {
            pids.formUnion(try SPIProcesses.webContentProcesses().map(\.pid))
            pids.formUnion(try SPIProcesses.gpuProcess().map { [$0.pid] } ?? [])
        } catch {
            throw CheckFailure("cannot list WebKit processes: \(error)")
        }
        return pids
    }

    /// Lets a stream that was just stopped wind down (Core Audio keeps it running for a moment
    /// after the last sample), then samples a fixed window and returns every pid seen running
    /// output in it.
    private func watchQuiet(among pids: Set<pid_t>) async -> Set<pid_t> {
        let windDown = ContinuousClock.now + Self.windDownTimeout
        while ContinuousClock.now < windDown, !CoreAudioOutput.pidsRunningOutput(among: pids).isEmpty {
            try? await Task.sleep(for: .milliseconds(200))
        }
        var seen: Set<pid_t> = []
        let deadline = ContinuousClock.now + Self.quietWindow
        while ContinuousClock.now < deadline {
            seen.formUnion(CoreAudioOutput.pidsRunningOutput(among: pids))
            try? await Task.sleep(for: .milliseconds(100))
        }
        return seen
    }

    /// Waits for a muted page's output stream to open, up to `openTimeout`, so the quiet watch that follows starts from
    /// the stream's wind-down instead of racing its opening (ofs-gj9). Returns how long it took, or nil when none opened.
    private func waitForStreamToOpen(among pids: Set<pid_t>) async -> Duration? {
        let started = ContinuousClock.now
        while ContinuousClock.now - started < Self.openTimeout {
            if !CoreAudioOutput.pidsRunningOutput(among: pids).isEmpty { return ContinuousClock.now - started }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// Waits until some pid runs output, up to the timeout.
    private func waitForOutput(among pids: Set<pid_t>) async -> Set<pid_t> {
        let deadline = ContinuousClock.now + Self.outputTimeout
        while ContinuousClock.now < deadline {
            let running = CoreAudioOutput.pidsRunningOutput(among: pids)
            if !running.isEmpty { return running }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return []
    }
}

/// A check step that could not run, as opposed to a result that came out wrong.
struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private extension Duration {
    /// The duration in seconds, rounded to a tenth.
    var seconds: Double {
        let (whole, attoseconds) = components
        return ((Double(whole) + Double(attoseconds) / 1e18) * 10).rounded() / 10
    }
}
