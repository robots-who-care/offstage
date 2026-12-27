import Foundation
import Testing

/// The recorded corpus (`harness/corpus`) served on loopback by its own replay server. Each suite passes its own
/// port, so suites running side by side, and the app harness on 18770, never collide.
@MainActor
final class CorpusServer {
    let port: Int
    private let process = Process()

    var isUsable: Bool { process.isRunning }

    /// `harness/corpus`, found from this file's location.
    nonisolated static let corpusDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("harness/corpus")

    /// Whether this checkout has the recording (`harness/corpus/data`). It is third-party pages, so the public tree leaves
    /// it out; every test that replays it carries `.enabled(if: CorpusServer.recordingAvailable, CorpusServer.missing)` and
    /// is skipped, saying why, instead of failing. `harness/corpus/record.zsh` records it again.
    nonisolated static var recordingAvailable: Bool {
        FileManager.default.fileExists(atPath: corpusDirectory.appendingPathComponent("data/manifest.json").path)
    }

    /// Why a corpus test was skipped.
    nonisolated static let missing: Comment = "the corpus recording (harness/corpus/data) is not in this checkout; harness/corpus/record.zsh records it"

    init?(port: Int) {
        self.port = port
        let corpus = Self.corpusDirectory
        guard Self.recordingAvailable else { return nil }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", corpus.appendingPathComponent("serve.py").path,
                             "--data", corpus.appendingPathComponent("data").path, "--port", String(port)]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
    }

    func stop() { if process.isRunning { process.terminate(); process.waitUntilExit() } }

    /// The five page URLs, from the server once it answers (10 s at most).
    func pageURLs() async throws -> [String] {
        let address = URL(string: "http://127.0.0.1:\(port)/__corpus/pages")!
        for _ in 0..<100 {
            if let (data, _) = try? await URLSession.shared.data(from: address),
               let pages = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                return pages.compactMap { $0["url"] as? String }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return []
    }
}
