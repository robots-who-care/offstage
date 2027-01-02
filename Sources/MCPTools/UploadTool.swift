import Foundation
import MCP
import OffstageEngine

/// The `upload` tool (ofs-xqd.6): answers the file chooser a page opened with files, and says what the page did next.
///
/// A page's file chooser (a click on a file input, or `showPicker()`) is never shown: Offstage holds it, and the next
/// reply names it (`PageNoticeText`). This tool answers the tab's held chooser with `paths`; the page's input gets the
/// files with the `input` and `change` events a person's choice fires. With a `target` (the same forms as click: ref,
/// role, text) it first clicks that element, then answers the chooser the click opened, in one call. A target that opens
/// no chooser is an error that names what was clicked; a chooser held before is canceled first (a page has one open at a
/// time), and a held chooser stays held when the files are refused.
///
/// Which files may go is `UploadPaths`: the session's project folder, temporary folders, Downloads and the session's own
/// downloads, no hidden names, nothing from the Library, and the count and folder rules of the chooser's own request
/// (several files only when the input has `multiple`, one folder for a folder input).
///
/// The reply: Offstage's outcome line (how many files, and their names), what the page did next like the dialog tool's
/// (an address or title change, a new load), the settle line, the page's URL and title in the untrusted block, then the
/// session's page notices.
public struct UploadTool: ToolRunning {
    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let extraRoots: @Sendable (SessionID) -> [String]

    /// - Parameter extraRoots: The folders besides the standard ones a session's uploads may come from, asked with the
    ///   caller's own engine session (the one its tab is in): the app gives that session's downloads folder, so a file it
    ///   downloaded can go back out, and never another session's.
    public init(engine: any BrowserEngine, tabs: any TabResolving, extraRoots: @escaping @Sendable (SessionID) -> [String] = { _ in [] }) {
        self.engine = engine
        self.tabs = tabs
        self.extraRoots = extraRoots
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let arguments = ToolArguments(call.arguments)
        let paths = try Self.paths(from: call.arguments)
        let target = try TargetArgument.parse(call.arguments, required: false)
        let tab = try await tabs.resolveTab(for: call.caller, requested: arguments.string("tab"))
        let rules = UploadPaths.standard(for: call.caller, extraRoots: extraRoots(tab.session))
        let reply: ToolReply
        do {
            reply = try await upload(paths, to: target, rules: rules, projectDirectory: call.caller.projectDirectory, on: tab)
        } catch {
            reply = ClickTool.failureReply(for: error)
        }
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Uploading

    private func upload(_ paths: [String], to target: ElementTarget?, rules: UploadPaths, projectDirectory: String?,
                        on tab: TabTarget) async throws(EngineError) -> ToolReply {
        var clickLine: String?
        if let target {
            // WebKit lets a page have one file chooser open at a time and ignores another request while one is: a chooser
            // still held would swallow the click's, and the files meant for the clicked input would go to the old one.
            if try await !engine.openFileChoosers(in: tab.tab).isEmpty {
                _ = try await engine.answerFileChooser(FileChooserAnswer(files: []), in: tab.tab)
            }
            let clicked = try await ClickTool.clickAndSettle(target, in: tab.tab, using: engine, timeout: ClickTool.timeout)
            clickLine = ClickTool.opening(clicked.outcome, target: target)
            if let dialog = ClickTool.pausingDialog(clicked) {
                return .failure("\(clickLine ?? "Clicked.") The click opened a \(dialog.kind.rawValue) (dialog \(dialog.id)), which pauses the page: answer it with the dialog tool, then click again. No file was sent.")
            }
        }
        guard let chooser = try await engine.openFileChoosers(in: tab.tab).first else {
            if let clickLine {
                return .failure("\(clickLine) It opened no file chooser, so no file was sent. Target the file input itself, or the button or label that opens it.")
            }
            return Self.nothingHeld
        }
        let files = try rules.resolve(paths, for: chooser.request, projectDirectory: projectDirectory)
        let before = try await engine.tabs(in: tab.session).first { $0.tab == tab.tab }
        let engine = self.engine
        let watched = try await engine.watchingNextLoad(in: tab.tab) { () async throws(EngineError) in
            _ = try await engine.answerFileChooser(FileChooserAnswer(files: files), in: tab.tab)
            return await SettleAfterAction.wait(in: tab.tab, using: engine)
        }
        let after = (try? await engine.tabs(in: tab.session))?.first { $0.tab == tab.tab }
        return Self.reply(files: files, chooser: chooser, clickLine: clickLine, settle: watched.value, load: watched.load,
                          before: before, after: after)
    }

    /// What nothing held on the tab tells the agent to do.
    static let nothingHeld = ToolReply.failure(
        "No file chooser is open on this tab, so there is nothing to answer. Click the file input (or the button or label that opens it) "
            + "to open one, or call upload again with a target for that element.")

    // MARK: Reply

    static func reply(files: [URL], chooser: HeldFileChooser, clickLine: String?, settle: Result<SettleOutcome, EngineError>,
                      load: MainFrameLoad, before: TabSummary?, after: TabSummary?) -> ToolReply {
        let names = files.prefix(5).map(\.lastPathComponent).joined(separator: ", ")
        let more = files.count > 5 ? " and \(files.count - 5) more" : ""
        var parts: [String] = []
        if let clickLine { parts.append(clickLine) }
        parts.append(chooser.request.allowsDirectories
            ? "Gave the page's file chooser the folder \(names)."
            : "Gave the page's file chooser \(files.count == 1 ? "1 file" : "\(files.count) files"): \(names)\(more).")
        guard let after else {
            return ToolReply(outcome: (parts + ["The tab then closed."]).joined(separator: " "), pageChanged: true)
        }
        let retitled = before?.title.map { !$0.isEmpty && $0 != after.title } ?? false
        let moved = after.url != before?.url || retitled
        var pageChanged: Bool? = moved ? true : nil
        var loadError: String?
        switch load {
        case .none:
            parts.append(moved ? "The page changed its address or title." : "The page started no new load; read it to see what the files did.")
        case .pending:
            parts.append("The page then began to load a new page, which had not arrived when the wait ended.")
            pageChanged = true
        case .loaded:
            parts.append("The page then loaded a new page.")
            pageChanged = true
        case .failed(let error):
            // A load error names its address, which the page chose: in the page block only (ofs-285.7), as click's.
            parts.append("The page then tried to load a new page, which failed; the error is in the page block.")
            loadError = "load error: \(error.description)"
        }
        let page = PageContent(url: after.url?.absoluteString, title: after.title?.isEmpty == false ? after.title : nil, body: loadError)
        return ToolReply(outcome: parts.joined(separator: " "), pageChanged: pageChanged, page: page).withSettle(settle)
    }

    // MARK: Arguments

    /// `paths`: a non-empty array of strings.
    static func paths(from values: [String: Value]) throws(EngineError) -> [String] {
        guard let value = values["paths"], value != .null else {
            throw .invalidRequest("give paths: the files to upload, as an array of absolute paths")
        }
        guard let array = value.arrayValue else { throw .invalidRequest("paths must be an array of strings") }
        var paths: [String] = []
        for item in array {
            guard let text = item.stringValue else { throw .invalidRequest("paths must be an array of strings") }
            paths.append(text)
        }
        guard !paths.isEmpty else { throw .invalidRequest("give at least one path") }
        return paths
    }
}
