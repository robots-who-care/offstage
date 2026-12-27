import Foundation

/// Runs the built `Offstage` executable, which these tests depend on, and decodes its report.
enum OffstageProcess {
    /// What one run printed and how it exited.
    struct Run {
        let status: Int32
        let report: [String: Any]

        var symbols: [[String: Any]] { report["symbols"] as? [[String: Any]] ?? [] }
        var features: [[String: Any]] { report["features"] as? [[String: Any]] ?? [] }

        func symbol(_ identifier: String) -> [String: Any]? {
            symbols.first { $0["identifier"] as? String == identifier }
        }

        func feature(_ identifier: String) -> [String: Any]? {
            features.first { $0["identifier"] as? String == identifier }
        }
    }

    enum Failure: Error, CustomStringConvertible {
        case binaryNotFound([String])
        case unreadableReport(String)

        var description: String {
            switch self {
            case .binaryNotFound(let searched): "Offstage executable not found; looked in \(searched.joined(separator: ", "))"
            case .unreadableReport(let output): "the report is not a JSON object: \(output.prefix(400))"
            }
        }
    }

    /// The products directory holds both the test bundle and the executable it depends on.
    static func binaryURL() throws -> URL {
        let productsDirectory = Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent()
        let candidates = [productsDirectory.appending(path: "Offstage")]
        guard let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw Failure.binaryNotFound(candidates.map(\.path))
        }
        return found
    }

    /// Runs `Offstage --capabilities [--no-probe]` with extra environment variables.
    static func capabilities(probe: Bool, environment extra: [String: String] = [:]) throws -> Run {
        let process = Process()
        process.executableURL = try binaryURL()
        process.arguments = probe ? ["--capabilities"] : ["--capabilities", "--no-probe"]
        var environment = ProcessInfo.processInfo.environment
        environment["OFFSTAGE_SPI_DISABLE"] = nil
        environment["OFFSTAGE_SPI_PROBE_FAIL"] = nil
        environment.merge(extra) { _, new in new }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let report = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.unreadableReport(String(decoding: data, as: UTF8.self))
        }
        return Run(status: process.terminationStatus, report: report)
    }
}

private final class BundleAnchor {}
