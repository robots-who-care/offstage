import Foundation

/// `explore`: loads one page in a hidden tab and writes every reader output to files, to look at
/// the formats before measuring them.
@MainActor
struct Explore {
    let source: String
    let rawDirectory: String

    func run(_ url: URL) async throws -> [String: Any] {
        try FileManager.default.createDirectory(atPath: rawDirectory, withIntermediateDirectories: true)
        return try await PageHost.with { page in
            var report: [String: Any] = ["load": try await page.load(url)]
            try? await Task.sleep(for: .seconds(3))
            let playwright = PlaywrightReader(page: page, source: source)
            report["install"] = try await playwright.install()
            let snapshot = try await playwright.snapshot()
            try save(snapshot.text, as: "playwright-ai.yaml")
            var sizes: [String: Any] = ["playwright": Measure.size(of: snapshot.text)]
            let extraction = ExtractionReader(page: page)
            for variant in ExtractionReader.Variant.allCases {
                let (result, _) = try await extraction.extract(variant)
                try save(result.text, as: "extraction-\(variant.rawValue).txt")
                sizes[variant.rawValue] = Measure.size(of: result.text)
            }
            report["sizes"] = sizes
            return report
        }
    }

    private func save(_ text: String, as name: String) throws {
        try text.write(toFile: (rawDirectory as NSString).appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
}
