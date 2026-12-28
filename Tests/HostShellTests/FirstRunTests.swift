import Foundation
import Testing

@testable import HostShell

/// A state folder of its own under the system temporary directory, never the real one.
private func scratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-first-run-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

@Suite("First run state (ofs-ml8.18)")
struct FirstRunTests {
    @Test("a person's launch with no record shows the first run")
    func showsOnFirstPersonLaunch() {
        #expect(FirstRun.decide(origin: .person, stored: .none) == .show)
    }

    @Test("a launchd launch for a helper, a command-line mode and a suppressed launch never show it, record or not")
    func neverForOtherOrigins() {
        let record = FirstRunRecord(outcome: .shown, at: Date(timeIntervalSince1970: 0))
        for origin in [LaunchOrigin.agent, .commandLine, .suppressed] {
            for stored in [FirstRunReading.none, .record(record), .unreadable("x")] {
                guard case .skip = FirstRun.decide(origin: origin, stored: stored) else {
                    Issue.record("\(origin) with \(stored) would show the first run")
                    continue
                }
            }
        }
    }

    @Test("once shown, skipped, closed or finished, a person's launch never shows it again")
    func neverAgain() {
        for outcome in FirstRunRecord.Outcome.allCases {
            let stored = FirstRunReading.record(FirstRunRecord(outcome: outcome, at: Date()))
            #expect(FirstRun.decide(origin: .person, stored: stored) != .show, "\(outcome)")
        }
    }

    @Test("an unreadable record counts as seen")
    func unreadableCountsAsSeen() {
        #expect(FirstRun.decide(origin: .person, stored: .unreadable("bad JSON")) != .show)
    }

    @Test("the store reads nothing in a fresh state folder, then what it recorded, from a new store too (a relaunch)")
    func storeSurvivesRelaunch() throws {
        let state = try scratchState()
        #expect(FirstRunStore(stateDirectory: state).read() == .none)
        let at = Date(timeIntervalSince1970: 1_797_508_800)
        try FirstRunStore(stateDirectory: state).record(.skipped, at: at)
        let relaunched = FirstRunStore(stateDirectory: state)
        #expect(relaunched.read() == .record(FirstRunRecord(outcome: .skipped, at: at)))
        #expect(FirstRun.decide(origin: .person, stored: relaunched.read()) != .show)
    }

    @Test("the record is owner-only and plain JSON with a version")
    func recordFile() throws {
        let state = try scratchState()
        let store = FirstRunStore(stateDirectory: state)
        try store.record(.closed, at: Date(timeIntervalSince1970: 0))
        var status = stat()
        #expect(lstat(store.fileURL.path, &status) == 0)
        #expect(status.st_mode & 0o7777 == 0o600)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any]
        #expect(object?["outcome"] as? String == "closed")
        #expect(object?["version"] as? Int == FirstRunRecord.currentVersion)
        #expect(object?["at"] as? String == "1970-01-01T00:00:00Z")
    }

    @Test("a corrupt record reads as unreadable, not as no record")
    func corruptRecord() throws {
        let state = try scratchState()
        try state.write(Data("{not json".utf8), named: FirstRunStore.fileName)
        guard case .unreadable = FirstRunStore(stateDirectory: state).read() else {
            Issue.record("a corrupt record must not read as none")
            return
        }
    }
}
