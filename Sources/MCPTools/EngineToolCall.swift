import Foundation
import MCP
import OffstageEngine

/// Runs one engine call on behalf of a tool and turns the outcome into a `tools/call` result.
///
/// Tools sit above the engine seam: they see only `BrowserEngine` and its value types, never
/// WebKit. An `EngineError` becomes a tool-reported error (a result with `isError`), not a
/// JSON-RPC error, so the agent reads the message and can recover.
public enum EngineToolCall {
    /// Runs `operation` and returns its text, or the error as a tool error.
    public static func run(_ operation: () async throws(EngineError) -> String) async -> CallTool.Result {
        do {
            return .text(try await operation())
        } catch {
            return errorResult(for: error)
        }
    }

    /// The tool error for an engine failure, with a hint on what the agent can do next.
    public static func errorResult(for error: EngineError) -> CallTool.Result {
        .text(message(for: error), isError: true)
    }

    /// The error text with its recovery hint, for tools that return a `ToolReply`.
    public static func message(for error: EngineError) -> String {
        "\(error.description). \(recoveryHint(for: error))"
    }

    /// The failure reply for an engine error, with `leading` before Offstage's line and `note` after it. A failed load
    /// (`navigationFailed`, `httpStatus`, `downloadBlocked`) names the address it ended at, which a redirect or the page may
    /// have chosen, so its text goes in the page block as `load error:`, as click's does, and Offstage's line gives only its
    /// kind and the hint (ofs-285.7). Any other error is `message(for:)` on Offstage's line.
    public static func failureReply(for error: EngineError, leading: String? = nil, note: String? = nil) -> ToolReply {
        let kind: String
        switch error {
        case .navigationFailed: kind = "navigation failed"
        case .httpStatus(let status, _, _):
            kind = "navigation failed: the server answered HTTP \(status) (\(HTTPURLResponse.localizedString(forStatusCode: status)))"
        case .downloadBlocked: kind = "navigation refused: the address is a file download, and downloads are not supported yet"
        default: return .failure([leading, message(for: error), note].compactMap { $0 }.joined(separator: " "))
        }
        let line = "\(kind); the error is in the page block. \(recoveryHint(for: error))"
        var reply = ToolReply.failure([leading, line, note].compactMap { $0 }.joined(separator: " "))
        reply.page = PageContent(body: "load error: \(error.description)")
        return reply
    }

    static func recoveryHint(for error: EngineError) -> String {
        switch error {
        case .unknownSession, .unknownTab: "List the tabs to see which ones exist."
        case .timedOut: "The page may still be loading; read it to see where it got to."
        case .capabilityUnavailable(_, gap: .sessionRevealed): revealedHint
        case .capabilityUnavailable: "This macOS lacks it; try another way to reach the same goal."
        case .navigationFailed: "Check the URL, or read the page to see what loaded."
        case .httpStatus(let status, _, _): hint(forHTTPStatus: status)
        case .downloadBlocked: "The tab stayed where it was. Read the page for a link to the content instead."
        case .scriptFailed: "Fix the script and run it again."
        case .actionFailed: "Read the page again to get a current target."
        case .invalidRequest: "Change the request and try again."
        case .staleRef: "Read the page again and use a ref from the new read."
        case .blockedByDialog(let dialog): PageNoticeText.answerHint(tab: dialog.tab, actingOn: nil)
        case .targetRefused(_, let reason): hint(forRefusal: reason)
        case .notActionable(let failure) where failure.judgedFromRead: ActionabilityReply.readJudgedHint
        case .notActionable(let failure): ActionabilityReply.hint(for: failure.check)
        case .fillLocked(let lock) where lock.reason == .filledField:
            "Clear the filled field first (fill it with an empty value), or move on to another page, then try again."
        case .fillLocked(let lock) where lock.reason == .rejectedCode:
            "Read the page (snapshot, text or markdown) to see what it says; clear the field (fill it with an empty value) or load "
                + "another page before trying this again."
        case .fillLocked: "Finish the sign-in first: submit the form and wait for the next page (or clear the filled field), then try again."
        case .scriptException: "Fix the script and run it again."
        case .ambiguousTarget: TargetArgument.ambiguityHint
        case .targetNotFound(let miss): TargetArgument.hint(for: miss.reason)
        case .optionMismatch(let miss): OptionReply.hint(for: miss.reason)
        case .pageKeptNavigating: "Wait for the page it is going to (wait, with urlMatches or text), then try again."
        case .scriptKeptNavigating: "Wait for the page it is going to (wait, with urlMatches or text), and read it before running the script again."
        case .humanActive: "Nothing was done. " + SessionReveals.nextStep
        case .readOnly: ReadOnlyText.offHint
        case .requestFailed: "Check the address and try again; reading the tab's page may show whether the site is reachable."
        }
    }

    /// What the agent can do when input was refused because a session window is revealed to the person (ofs-i77): the
    /// refusal lasts only while the window is open.
    static let revealedHint = "This lasts only while the person has a session window open: input by NSEvent works again once they "
        + "close it, so try again then. Meanwhile, automatic input routing sends input by the SPI route wherever that route can do "
        + "the action."

    /// What the agent can do when input at a ref was refused (ofs-vhe.8).
    static func hint(forRefusal reason: TargetRefusal) -> String {
        switch reason {
        case .covered, .intercepted: "Something is on top of the element: read the page, close or answer what covers it (a dialog, banner or menu), then try again."
        case .noBox, .outOfView, .clipped, .hidden: "The element is not visible now; read the page to see its state, or open what contains it first."
        case .unstable: "The element is moving (an animation, a carousel or a page still laying out); read the page once it has settled, then try again."
        case .unreachable, .identityMismatch, .frameUnmapped: "Read the page again and use a ref from the new read."
        case .disabled: "The element is disabled now; read the page to see what enables it (a required field, a choice), then try again."
        case .notEditable: "The field is read-only now; read the page to see what makes it editable, or use another field."
        }
    }

    /// What the agent can do about an HTTP error page, by status class.
    private static func hint(forHTTPStatus status: Int) -> String {
        switch status {
        case 401, 403: "The page needs a login or a permission this session lacks; read the page to see what it asks for."
        case 404, 410: "The address does not exist; check the URL or find the page through a link."
        case 408, 429, 500...599: "The server is failing or busy; try again in a moment."
        default: "Check the URL, or read the page to see what loaded."
        }
    }
}

extension ScriptValue {
    /// The value as an MCP JSON value, for structured tool results.
    public var mcpValue: Value {
        switch self {
        case .null: .null
        case .bool(let value): .bool(value)
        case .number(let value): value.rounded() == value && abs(value) < 1e15 ? .int(Int(value)) : .double(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(\.mcpValue))
        case .object(let fields): .object(fields.mapValues(\.mcpValue))
        }
    }
}
