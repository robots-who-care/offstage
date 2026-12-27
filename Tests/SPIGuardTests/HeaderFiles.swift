import Foundation
import SPIHeaderScanner

/// The SPI header in the source tree, found relative to this file.
enum HeaderFiles {
    static let headerURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/OffstageSPI/include/OffstageSPI.h")

    static func headerText() throws -> String {
        try String(contentsOf: headerURL, encoding: .utf8)
    }

    static func scannedDeclarations() throws -> [SPIDeclaration] {
        try SPIHeaderScanner.scan(headerText())
    }

    /// An independent count of the header's declarations, by line pattern rather than by the
    /// scanner: method starts, properties, private classes and the three symbol macros, minus
    /// the NS_UNAVAILABLE initializers that declare an absence.
    static func countByPattern() throws -> Int {
        let patterns = [
            #"^\s*[-+]\s*\("#,
            #"^\s*@property\b"#,
            #"^\s*@interface\s+\w+\s*:"#,
            #"^\s*OFFSTAGE_SPI_FUNCTION\("#,
            #"^\s*OFFSTAGE_SPI_CONSTANT\("#,
            #"^\s*OFFSTAGE_SPI_PRESENCE_ONLY\("#,
        ]
        let text = try headerText()
        let found = try patterns.reduce(0) { total, pattern in total + (try lineCount(matching: pattern, in: text)) }
        return found - (try lineCount(matching: #"^\s*[-+].*NS_UNAVAILABLE"#, in: text))
    }

    private static func lineCount(matching pattern: String, in text: String) throws -> Int {
        let expression = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        return expression.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }
}
