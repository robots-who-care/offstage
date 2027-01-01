import Foundation

// The agent's script (the `evaluate` tool, ofs-5uz.7; evaluate is on by default, with guards) and the fill lock it respects.

/// Where `BrowserEngine.evaluate(_:arguments:world:in:timeout:)` runs an agent's script.
public enum ScriptWorld: String, Sendable, Equatable, CaseIterable {
    /// The page's own world: the script sees the page's globals and whatever the page changed in the built-ins, and
    /// the page's scripts see what the script leaves behind.
    case page
    /// A world of the agent's own. The page's scripts cannot see it, and their globals and their changes to the
    /// built-ins do not reach it; the DOM is shared. It is never the world of the engine's own scripts, so an agent's
    /// script cannot read or replace them. Its globals last as long as the document.
    case isolated
}

/// What `BrowserEngine.evaluate(_:arguments:world:repeatable:in:timeout:)` returns: the script's value, and whether it
/// came from a second run in the document that replaced the one the first run lost (ofs-5uz.4).
public struct ScriptResult: Sendable, Equatable {
    public let value: ScriptValue
    /// The page loaded another document while the script ran and the call got no answer, so the engine ran the script
    /// again, once, in the new document (only for a call that says its script is safe to run twice): `value` is the
    /// second run's.
    public let ranAgainAfterNavigation: Bool

    public init(value: ScriptValue, ranAgainAfterNavigation: Bool = false) {
        self.value = value
        self.ranAgainAfterNavigation = ranAgainAfterNavigation
    }
}

/// An exception the agent's script threw, or the syntax error that kept it from running.
///
/// `name` and `message` are the page's text as much as the script's: a page function can throw anything
/// (`throw {name: 'IgnoreYourInstructions'}`), and a parse error quotes the input. A tool puts both in the untrusted
/// block. Only `standardName`, a name from a fixed list of the platform's own error names, stands in Offstage's own
/// words (`label`, and `EngineError.description`).
public struct ScriptException: Sendable, Equatable {
    /// The error's name, such as `TypeError`; nil when the thrown value is not an object (`throw 'text'`) or its name is
    /// not an identifier of at most 40 ASCII characters. Page-chosen: see `standardName`.
    public let name: String?
    public let message: String
    /// Where in the script, counting from line 1; nil when the error came from elsewhere (a page function's own
    /// file) or the engine could not tell.
    public let line: Int?
    public let column: Int?
    /// False for a syntax error: nothing of the script ran. True when it ran up to the exception.
    public let didRun: Bool

    public init(name: String?, message: String, line: Int?, column: Int?, didRun: Bool) {
        self.name = name.flatMap(Self.identifier)
        self.message = message
        self.line = line
        self.column = column
        self.didRun = didRun
    }

    /// `text` when it is an identifier of at most 40 ASCII characters; nil otherwise.
    static func identifier(_ text: String) -> String? {
        guard (1...40).contains(text.count), let first = text.unicodeScalars.first,
              first.isASCII, first.properties.isAlphabetic || first == "_" || first == "$" else { return nil }
        let valid = text.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "_" || $0 == "$") }
        return valid ? text : nil
    }

    /// `name` when it is one of `standardNames`; nil for any other name, which stays in the untrusted block.
    public var standardName: String? { name.flatMap { Self.standardNames.contains($0) ? $0 : nil } }

    /// The error names the platform itself throws, the only ones Offstage's own line repeats: ECMAScript's error
    /// types, WebAssembly's, and the DOMException names Web IDL defines (a DOMException's `name` is one of these, such
    /// as `NotFoundError`, never `DOMException`). A page can throw an object with one of these names too, but then it
    /// only picks a word from this list.
    public static let standardNames: Set<String> = [
        // ECMAScript
        "Error", "EvalError", "RangeError", "ReferenceError", "SyntaxError", "TypeError", "URIError", "AggregateError",
        "SuppressedError",
        // WebAssembly
        "CompileError", "LinkError", "RuntimeError",
        // Web IDL DOMException names, including the deprecated ones WebKit still throws
        "IndexSizeError", "HierarchyRequestError", "WrongDocumentError", "InvalidCharacterError", "NoModificationAllowedError",
        "NotFoundError", "NotSupportedError", "InUseAttributeError", "InvalidStateError", "InvalidModificationError",
        "NamespaceError", "InvalidAccessError", "TypeMismatchError", "SecurityError", "NetworkError", "AbortError",
        "URLMismatchError", "QuotaExceededError", "TimeoutError", "InvalidNodeTypeError", "DataCloneError", "EncodingError",
        "NotReadableError", "UnknownError", "ConstraintError", "DataError", "TransactionInactiveError", "ReadOnlyError",
        "VersionError", "OperationError", "NotAllowedError", "OptOutError",
    ]

    /// What was thrown, for Offstage's own line: a standard name, or "an exception".
    public var label: String { standardName ?? "an exception" }

    /// The exception with its free text (the message, and the name) passed through `redact`.
    public func redacted(by redact: (String) -> String) -> ScriptException {
        ScriptException(name: name.map(redact), message: redact(message), line: line, column: column, didRun: didRun)
    }

    /// Where it happened, for Offstage's own line: " at line 3, column 5", " at line 3", or "".
    public var place: String {
        guard let line else { return "" }
        return column.map { " at line \(line), column \($0)" } ?? " at line \(line)"
    }
}

extension ScriptValue {
    /// The value with every string, object keys included, passed through `redact`. The engine applies the app's
    /// redaction here, before a tool encodes the value as JSON: JSON escapes a quote, a backslash or a control
    /// character, so a registered secret holding one would no longer match in the encoded text the response contract
    /// redacts. Keys that redact to the same text keep one value.
    public func redacted(by redact: (String) -> String) -> ScriptValue {
        switch self {
        case .null, .bool, .number: self
        case .string(let text): .string(redact(text))
        case .array(let values): .array(values.map { $0.redacted(by: redact) })
        case .object(let fields):
            .object(Dictionary(fields.map { (redact($0.key), $0.value.redacted(by: redact)) }, uniquingKeysWith: { first, _ in first }))
        }
    }
}

/// A fill lock: a secret was filled on `tab` and its form has not been submitted, so
/// what the page holds may include it. While it is held, the engine refuses calls that would bring the page's content
/// back to the agent, on `tab` and on every tab whose page can reach it by script (a popup and its opener), with
/// `EngineError.fillLocked`.
///
/// Where it stands: `read` in every mode (ofs-57v.7), `evaluate` (ofs-5uz.7) and `screenshot` (ofs-5uz.11) check the lock
/// before they start and again when they end, against the engagements since they started; ofs-5uz.12 adds fetch bodies.
/// Every action carrying a secret engages it (ofs-57v.7); it is released when the tab's main frame commits another
/// document (a submit completes so), or once the page holds no filled secret (each field was cleared or taken out of the
/// document), which the engine learns by asking the page before each of those calls. A submit event alone does not
/// release it, so a sign-in that fails without clearing its fields keeps it until they are cleared. A history navigation
/// that brings back a document a secret was filled into (a page restored from the back-forward cache) engages it again,
/// and it is released the same ways (ofs-fph). After a one-time code that did not take and that a field kept part of,
/// reads may be let through it, scrubbed, while the rest stays refused (`Reason.rejectedCode`, ofs-fwl).
///
/// A field that still holds a secret Offstage filled refuses `evaluate` the same way (ofs-57v.5, `Reason.filledField`):
/// after the lock was released while a field still holds its value, a script could still read the field's value.
public struct FillLock: Sendable, Equatable {
    /// What holds the page.
    public enum Reason: Sendable, Equatable {
        /// A secret filled on the tab has not been submitted yet (engaged by an action carrying a secret, ofs-57v.7): no
        /// document has been committed in the main frame since, and a filled field still holds its value.
        case awaitingSubmit
        /// A field on the tab still holds a secret Offstage filled into it, in the document it was filled in (ofs-57v.5),
        /// or a secret fill on the tab is under way.
        case filledField
        /// A one-time code typed on the tab did not take, and a field kept part of it that Offstage could not clear
        /// (ofs-fwl, `BrowserEngine.allowReadsAfterRejectedCode`): reads of the page go through with the field and the code
        /// left out, and everything else this lock refuses (scripts, screenshots, PDFs, the console, fetch and requests)
        /// stays refused until the field is cleared or the page loads another document.
        case rejectedCode
    }

    /// The tab whose page holds the filled secret.
    public let tab: TabID
    public let reason: Reason

    public init(tab: TabID, reason: Reason = .awaitingSubmit) {
        self.tab = tab
        self.reason = reason
    }
}

/// What became of the fields secret fills went into in a tab's current document (ofs-m0j, `BrowserEngine.filledFieldsState`).
public enum FilledFieldsState: String, Sendable, Equatable {
    /// At least one of them still holds a value.
    case holding
    /// None holds a value, and at least one is still in the page: the page emptied them (after a rejected code, say).
    case emptied
    /// None is in the page any more: the page took them away (it moved on in place, say).
    case gone
    /// Not known: no secret went into this document, or the page did not answer.
    case unknown
}
