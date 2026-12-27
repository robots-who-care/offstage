import Foundation
import Testing

/// ofs-bgn: deleting a persistent store as the first WebKit call used to crash WebKit with SIGSEGV.
/// A fresh process is the only place that condition can be tested, so these run the built
/// `offstage-webview-check --delete-store-first`, which goes through `PersistentStoreRemoval`.
@Suite("Persistent store removal", .registryIsolated, .timeLimit(.hangBackstop))
struct PersistentStoreRemovalTests {
    private func checkBinary() throws -> URL {
        // The products directory holds the test bundle and the executables it depends on.
        let products = Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent()
        let candidate = products.appending(path: "offstage-webview-check")
        try #require(FileManager.default.isExecutableFile(atPath: candidate.path), "missing \(candidate.path)")
        return candidate
    }

    private func run(arguments: [String]) throws -> (status: Int32, reason: Process.TerminationReason, output: String) {
        let process = Process()
        process.executableURL = try checkBinary()
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, process.terminationReason, String(decoding: data, as: UTF8.self))
    }

    @Test("a fresh process deletes a store as its first WebKit call and exits normally")
    func deleteFirst() throws {
        let result = try run(arguments: ["--delete-store-first"])
        #expect(result.reason == .exit, "the process was killed by a signal (\(result.status)): \(result.output)")
        #expect(result.status == 0, "output: \(result.output)")
        #expect(result.output.contains("deleteStoreFirst"))
    }
}

private final class BundleAnchor {}
