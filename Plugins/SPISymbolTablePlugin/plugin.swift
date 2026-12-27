import Foundation
import PackagePlugin

/// Generates SPIGuard's symbol table from `Sources/OffstageSPI/include/OffstageSPI.h` on every
/// build, so the list `Offstage --capabilities` prints can never drift from the header.
@main
struct SPISymbolTablePlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        guard let spiTarget = try context.package.targets(named: ["OffstageSPI"]).first else {
            throw PluginError.missingSPITarget
        }
        let header = spiTarget.directoryURL.appending(path: "include/OffstageSPI.h")
        let output = context.pluginWorkDirectoryURL.appending(path: "SPISymbolTable+Generated.swift")
        return [
            .buildCommand(
                displayName: "Generating the SPI symbol table from OffstageSPI.h",
                executable: try context.tool(named: "spi-symbol-table").url,
                arguments: [header.path, output.path],
                inputFiles: [header],
                outputFiles: [output]
            ),
        ]
    }
}

enum PluginError: Error, CustomStringConvertible {
    case missingSPITarget

    var description: String { "the package has no OffstageSPI target, so there is no header to read" }
}
