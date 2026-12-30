import Foundation
import PackagePlugin

/// Compiles the pinned public suffix list (`PublicSuffixData/public_suffix_list.dat`, checked against
/// `PublicSuffixData/pin.json`) into the target it is applied to as `PublicSuffixData`, on every build that changes
/// either file (ofs-57v.4). The list stays one data file in the source tree, excluded from the target's sources, and
/// ships inside the binary: no bundle resource to copy or sign, and nothing downloaded at build time.
/// `scripts/refresh-public-suffix-list.zsh` refreshes both files.
@main
struct PublicSuffixListPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let folder = target.directoryURL.appending(path: "PublicSuffixData")
        let list = folder.appending(path: "public_suffix_list.dat")
        let pin = folder.appending(path: "pin.json")
        let output = context.pluginWorkDirectoryURL.appending(path: "PublicSuffixData+Generated.swift")
        return [
            .buildCommand(
                displayName: "Compiling the public suffix list from \(list.lastPathComponent)",
                executable: try context.tool(named: "public-suffix-compile").url,
                arguments: [list.path, pin.path, output.path],
                inputFiles: [list, pin],
                outputFiles: [output]
            ),
        ]
    }
}
