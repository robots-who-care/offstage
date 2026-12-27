import OffstageSPI
import SPIHeaderScanner

/// The private symbols Offstage may use, exactly as `OffstageSPI.h` declares them.
///
/// `declared` is generated from the header at build time by SPISymbolTablePlugin
/// (`SPISymbolTable+Generated.swift` in the plugin's work directory), so adding a declaration to
/// the header is the only step needed for it to be checked and listed.
public enum SPISymbolTable {
    /// Every declared symbol, in header order.
    public static var all: [SPIDeclaration] { declared }

    /// The WebKit tag the header's declarations were copied from.
    public static let webKitTag = OFFSTAGE_SPI_WEBKIT_TAG

    /// The declaration with this identifier, if the header has one.
    public static func declaration(_ identifier: String) -> SPIDeclaration? {
        byIdentifier[identifier]
    }

    private static let byIdentifier: [String: SPIDeclaration] = Dictionary(
        uniqueKeysWithValues: declared.map { ($0.identifier, $0) }
    )
}
