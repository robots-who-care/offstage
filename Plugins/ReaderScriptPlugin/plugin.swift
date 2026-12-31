import Foundation
import PackagePlugin

/// Embeds the engine's first-party page scripts into the target it is applied to, on every build:
/// `Reader/offstage-reader.js` (the reader script, ofs-vhe.1) as `ReaderScriptSource.text`,
/// `Settle/offstage-dom-quiet.js` (the DOM-quiet settle signal, ofs-vhe.14) as `DOMQuietScriptSource.text`,
/// `Reader/offstage-script-input.js` (the script input route's dispatcher, ofs-vhe.9) as `ScriptInputSource.text`,
/// `Reader/offstage-text-entry.js` (text entry's private-world half, ofs-vhe.11) as `TextEntrySource.text`,
/// `Reader/offstage-dom-reader.js` (the DOM reader fallback, ofs-xqd.23) as `DOMReaderSource.text`,
/// `Reader/offstage-markdown.js` (the read tool's markdown converter, ofs-5uz.5) as `MarkdownSource.text`, and the passkey
/// shim's two halves (ofs-0y0.18), `Passkeys/offstage-passkey-page.js` as `PasskeyPageScriptSource.text` and
/// `Passkeys/offstage-passkey-world.js` as `PasskeyWorldScriptSource.text`.
/// Each script stays one plain JavaScript file in the source tree, excluded from the target's sources, and
/// ships inside the binary: no bundle resource to copy or sign, and no Node or bundler step.
@main
struct ReaderScriptPlugin: BuildToolPlugin {
    private static let scripts = [
        (path: "Reader/offstage-reader.js", typeName: "ReaderScriptSource", label: "the reader script"),
        (path: "Settle/offstage-dom-quiet.js", typeName: "DOMQuietScriptSource", label: "the DOM-quiet script"),
        (path: "Reader/offstage-script-input.js", typeName: "ScriptInputSource", label: "the script input dispatcher"),
        (path: "Reader/offstage-text-entry.js", typeName: "TextEntrySource", label: "the text entry script"),
        (path: "Reader/offstage-dom-reader.js", typeName: "DOMReaderSource", label: "the DOM reader"),
        (path: "Reader/offstage-markdown.js", typeName: "MarkdownSource", label: "the markdown converter"),
        (path: "Passkeys/offstage-passkey-page.js", typeName: "PasskeyPageScriptSource", label: "the passkey shim's page half"),
        (path: "Passkeys/offstage-passkey-world.js", typeName: "PasskeyWorldScriptSource", label: "the passkey shim's private half"),
    ]

    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let tool = try context.tool(named: "script-embed").url
        return Self.scripts.map { script in
            let input = target.directoryURL.appending(path: script.path)
            let output = context.pluginWorkDirectoryURL.appending(path: "\(script.typeName)+Generated.swift")
            return .buildCommand(
                displayName: "Embedding \(script.label) from \(input.lastPathComponent)",
                executable: tool,
                arguments: [input.path, output.path, script.typeName],
                inputFiles: [input],
                outputFiles: [output]
            )
        }
    }
}
