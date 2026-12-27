/// Why the header could not be scanned. Each case names the 1-based line.
public enum SPIHeaderScanError: Error, Equatable, CustomStringConvertible {
    /// A statement inside an @interface or @protocol block that the grammar does not cover.
    case unrecognizedStatement(line: Int, text: String)
    /// A method or property outside any block, or an `@end` with no open block.
    case outsideBlock(line: Int, text: String)
    /// A @protocol block with no OFFSTAGE_SPI_MIRRORS_PROTOCOL line before it.
    case protocolWithoutMirror(line: Int, name: String)
    /// A block still open at the end of the file.
    case unterminatedBlock(line: Int, name: String)
    /// Two declarations with the same identifier.
    case duplicate(line: Int, identifier: String)

    public var description: String {
        switch self {
        case .unrecognizedStatement(let line, let text): return "line \(line): unrecognized statement: \(text)"
        case .outsideBlock(let line, let text): return "line \(line): declaration outside a block: \(text)"
        case .protocolWithoutMirror(let line, let name):
            return "line \(line): @protocol \(name) needs OFFSTAGE_SPI_MIRRORS_PROTOCOL(<WebKit name>) before it"
        case .unterminatedBlock(let line, let name): return "line \(line): block \(name) has no @end"
        case .duplicate(let line, let identifier): return "line \(line): \(identifier) is declared twice"
        }
    }
}

/// Reads the private declarations out of `OffstageSPI.h`.
///
/// The grammar is deliberately narrow and strict. Top level: `@interface`, `@protocol` and the
/// four `OFFSTAGE_SPI_*` macros produce symbols; typedefs, enums and preprocessor lines are
/// ignored. Inside a block every statement must be a property or a method ending in `;`, so a
/// declaration the scanner cannot read fails the build instead of silently going unlisted.
public enum SPIHeaderScanner {
    /// Returns every declaration in header order.
    public static func scan(_ header: String) throws(SPIHeaderScanError) -> [SPIDeclaration] {
        var state = ScanState()
        for (index, rawLine) in stripComments(header).split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            try state.consume(line: String(rawLine.trimmingSpaces), number: index + 1)
        }
        try state.finish()
        return state.declarations
    }
}

// MARK: - Scanner state

private struct Block {
    enum Kind { case classOrCategory, protocolMirror }
    let kind: Kind
    /// The class name, or the WebKit runtime protocol name for a mirrored protocol.
    let owner: String
    let line: Int
}

private struct PendingStatement {
    var text: String
    let line: Int
}

private struct ScanState {
    private(set) var declarations: [SPIDeclaration] = []
    private var identifiers: Set<String> = []
    private var block: Block?
    private var pendingMirror: String?
    private var statement: PendingStatement?

    mutating func consume(line: String, number: Int) throws(SPIHeaderScanError) {
        if line.isEmpty { return }
        if block != nil {
            try consumeInBlock(line, number: number)
        } else {
            try consumeTopLevel(line, number: number)
        }
    }

    mutating func finish() throws(SPIHeaderScanError) {
        if let block { throw .unterminatedBlock(line: block.line, name: block.owner) }
    }

    // MARK: Top level

    private mutating func consumeTopLevel(_ line: String, number: Int) throws(SPIHeaderScanError) {
        if let arguments = macroArguments(line, macro: "OFFSTAGE_SPI_MIRRORS_PROTOCOL"), let name = arguments.first {
            pendingMirror = name
        } else if let arguments = macroArguments(line, macro: "OFFSTAGE_SPI_FUNCTION"), let name = arguments.first {
            try add(SPIDeclaration(kind: .function, owner: "", name: name, headerLine: number))
        } else if let arguments = macroArguments(line, macro: "OFFSTAGE_SPI_PRESENCE_ONLY"), arguments.count == 2 {
            try add(SPIDeclaration(kind: .presenceOnly, owner: arguments[0], name: arguments[1], headerLine: number))
        } else if let arguments = macroArguments(line, macro: "OFFSTAGE_SPI_CONSTANT") {
            // name, type, and the string WebKit gives the constant (for check-boundaries.zsh), as a literal.
            guard arguments.count == 3, let name = arguments[0].leadingIdentifier, name == arguments[0],
                  arguments[2].count > 2, arguments[2].hasPrefix("\""), arguments[2].hasSuffix("\"") else {
                throw .unrecognizedStatement(line: number, text: line)
            }
            try add(SPIDeclaration(kind: .constant, owner: "", name: name, headerLine: number))
        } else if line.hasPrefix("@interface") {
            try openInterface(line, number: number)
        } else if line.hasPrefix("@protocol") {
            try openProtocol(line, number: number)
        } else if line.hasPrefix("@property") || line.hasPrefix("-") || line.hasPrefix("+") || line.hasPrefix("@end") {
            throw .outsideBlock(line: number, text: line)
        }
    }

    private mutating func openInterface(_ line: String, number: Int) throws(SPIHeaderScanError) {
        let afterKeyword = line.dropFirst("@interface".count).trimmingSpaces
        guard let name = afterKeyword.leadingIdentifier else { throw .unrecognizedStatement(line: number, text: line) }
        let rest = afterKeyword.dropFirst(name.count).trimmingSpaces
        if rest.hasPrefix(":") {
            try add(SPIDeclaration(kind: .privateClass, owner: name, name: name, headerLine: number))
        } else if !rest.hasPrefix("(") {
            throw .unrecognizedStatement(line: number, text: line)
        }
        block = Block(kind: .classOrCategory, owner: name, line: number)
    }

    private mutating func openProtocol(_ line: String, number: Int) throws(SPIHeaderScanError) {
        let afterKeyword = line.dropFirst("@protocol".count).trimmingSpaces
        guard let name = afterKeyword.leadingIdentifier else { throw .unrecognizedStatement(line: number, text: line) }
        if afterKeyword.hasSuffix(";") { return }  // forward declaration
        guard let mirror = pendingMirror else { throw .protocolWithoutMirror(line: number, name: name) }
        pendingMirror = nil
        block = Block(kind: .protocolMirror, owner: mirror, line: number)
    }

    // MARK: Inside a block

    private mutating func consumeInBlock(_ line: String, number: Int) throws(SPIHeaderScanError) {
        if statement == nil {
            if line == "@end" { block = nil; return }
            if line == "@optional" || line == "@required" || line.hasPrefix("#") { return }
        }
        var pending = statement ?? PendingStatement(text: "", line: number)
        pending.text += (pending.text.isEmpty ? "" : " ") + line
        guard let semicolon = pending.text.firstIndex(of: ";") else {
            statement = pending
            return
        }
        statement = nil
        guard pending.text[pending.text.index(after: semicolon)...].trimmingSpaces.isEmpty else {
            throw .unrecognizedStatement(line: pending.line, text: pending.text)
        }
        try parseMember(String(pending.text[..<semicolon]), line: pending.line)
    }

    private mutating func parseMember(_ text: String, line: Int) throws(SPIHeaderScanError) {
        guard let block else { throw .outsideBlock(line: line, text: text) }
        if text.hasPrefix("@property"), block.kind == .classOrCategory {
            guard let property = PropertyDeclaration(text) else { throw .unrecognizedStatement(line: line, text: text) }
            try add(SPIDeclaration(kind: .property, owner: block.owner, name: property.getter,
                                   setter: property.setter, isClassMember: property.isClassMember, headerLine: line))
        } else if text.hasPrefix("-") || text.hasPrefix("+") {
            if text.contains("NS_UNAVAILABLE") { return }  // declares an absence, not a symbol
            guard let selector = methodSelector(text) else { throw .unrecognizedStatement(line: line, text: text) }
            let isClassMember = text.hasPrefix("+")
            let kind: SPIDeclaration.Kind = switch block.kind {
            case .protocolMirror: .delegateCallback
            case .classOrCategory: isClassMember ? .classMethod : .instanceMethod
            }
            if kind == .delegateCallback, isClassMember { throw .unrecognizedStatement(line: line, text: text) }
            try add(SPIDeclaration(kind: kind, owner: block.owner, name: selector,
                                   isClassMember: isClassMember, headerLine: line))
        } else {
            throw .unrecognizedStatement(line: line, text: text)
        }
    }

    private mutating func add(_ declaration: SPIDeclaration) throws(SPIHeaderScanError) {
        guard identifiers.insert(declaration.identifier).inserted else {
            throw .duplicate(line: declaration.headerLine, identifier: declaration.identifier)
        }
        declarations.append(declaration)
    }
}

// MARK: - Statement grammar

/// `@property (attributes) Type name TRAILING_MACROS`
private struct PropertyDeclaration {
    let getter: String
    let setter: String?
    let isClassMember: Bool

    init?(_ text: String) {
        var rest = Substring(text.dropFirst("@property".count)).trimmingSpaces
        var attributes: [String] = []
        if rest.hasPrefix("(") {
            guard let close = rest.firstIndex(of: ")") else { return nil }
            attributes = rest[rest.index(after: rest.startIndex)..<close]
                .split(separator: ",").map { String($0.trimmingSpaces) }
            rest = rest[rest.index(after: close)...].trimmingSpaces
        }
        guard let name = removingTrailingMacros(removingParenthesizedGroups(rest)).trailingIdentifier else { return nil }
        let explicitGetter = attributes.first { $0.hasPrefix("getter=") }.map { String($0.dropFirst("getter=".count)) }
        let explicitSetter = attributes.first { $0.hasPrefix("setter=") }.map { String($0.dropFirst("setter=".count)) }
        getter = explicitGetter ?? name
        isClassMember = attributes.contains("class")
        setter = attributes.contains("readonly")
            ? nil
            : explicitSetter ?? "set\(name.prefix(1).uppercased())\(name.dropFirst()):"
    }
}

/// The selector of `- (ReturnType)part:(Type)argument part:(Type)argument MACROS`.
private func methodSelector(_ text: String) -> String? {
    let tokens = selectorTokens(removingParenthesizedGroups(Substring(text.dropFirst())))
    // A selector part is an identifier directly followed by a colon; argument names and
    // trailing macros are identifiers followed by anything else.
    let parts = tokens.indices.compactMap { index -> String? in
        guard tokens[index] != ":", index + 1 < tokens.count, tokens[index + 1] == ":" else { return nil }
        return tokens[index] + ":"
    }
    if !parts.isEmpty { return parts.joined() }
    return tokens.first.flatMap { $0 == ":" ? nil : $0 }
}

/// Splits text into identifiers and colons, dropping whitespace and other punctuation.
private func selectorTokens(_ text: String) -> [String] {
    var tokens: [String] = []
    var word = ""
    for character in text {
        if character.isIdentifierCharacter {
            word.append(character)
            continue
        }
        if !word.isEmpty { tokens.append(word); word = "" }
        if character == ":" { tokens.append(":") }
    }
    if !word.isEmpty { tokens.append(word) }
    return tokens
}

/// Replaces every balanced `( ... )` group, nested or not, with a space.
private func removingParenthesizedGroups(_ text: Substring) -> String {
    var result = ""
    var depth = 0
    for character in text {
        if character == "(" { depth += 1; if depth == 1 { result.append(" ") }; continue }
        if character == ")" { depth = max(0, depth - 1); continue }
        if depth == 0 { result.append(character) }
    }
    return result
}

/// Drops trailing all-caps macro names such as `NS_SWIFT_DISABLE_ASYNC` (their argument lists
/// are already gone).
private func removingTrailingMacros(_ text: String) -> Substring {
    var rest = Substring(text).trimmingSpaces
    while let last = rest.trailingIdentifier, last.count > 1, last == last.uppercased(), last.contains("_") {
        rest = rest.dropLast(last.count).trimmingSpaces
    }
    return rest
}

/// The comma-separated arguments of `MACRO(a, b, ...)` when `line` starts with that macro.
private func macroArguments(_ line: String, macro: String) -> [String]? {
    guard line.hasPrefix(macro + "("), let close = line.lastIndex(of: ")") else { return nil }
    let inside = line[line.index(line.startIndex, offsetBy: macro.count + 1)..<close]
    return splitTopLevelCommas(inside).map { String($0.trimmingSpaces) }
}

private func splitTopLevelCommas(_ text: Substring) -> [Substring] {
    var parts: [Substring] = []
    var depth = 0
    var start = text.startIndex
    for index in text.indices {
        switch text[index] {
        case "(": depth += 1
        case ")": depth -= 1
        case "," where depth == 0:
            parts.append(text[start..<index])
            start = text.index(after: index)
        default: break
        }
    }
    parts.append(text[start...])
    return parts
}

/// Blanks out `//` and `/* */` comments, keeping newlines so line numbers stay true. String
/// literals are left alone.
private func stripComments(_ text: String) -> String {
    var result = ""
    var iterator = Array(text)[...]
    var inString = false
    while let character = iterator.first {
        iterator = iterator.dropFirst()
        if inString {
            result.append(character)
            if character == "\\", let escaped = iterator.first { result.append(escaped); iterator = iterator.dropFirst() }
            else if character == "\"" { inString = false }
        } else if character == "\"" {
            inString = true
            result.append(character)
        } else if character == "/", iterator.first == "/" {
            while let next = iterator.first, next != "\n" { iterator = iterator.dropFirst() }
        } else if character == "/", iterator.first == "*" {
            iterator = iterator.dropFirst()
            while let next = iterator.first {
                iterator = iterator.dropFirst()
                if next == "\n" { result.append("\n") }
                if next == "*", iterator.first == "/" { iterator = iterator.dropFirst(); break }
            }
        } else {
            result.append(character)
        }
    }
    return result
}

// MARK: - Small string helpers

private extension Character {
    var isIdentifierCharacter: Bool { self == "_" || isLetter || isNumber }
}

private extension StringProtocol {
    var trimmingSpaces: Substring {
        let characters = Substring(self)
        guard let first = characters.firstIndex(where: { !$0.isWhitespace }) else { return characters[characters.endIndex...] }
        let last = characters.lastIndex(where: { !$0.isWhitespace })!
        return characters[first...last]
    }

    var leadingIdentifier: String? {
        let identifier = prefix { $0.isIdentifierCharacter }
        guard let first = identifier.first, !first.isNumber else { return nil }
        return String(identifier)
    }

    var trailingIdentifier: String? {
        let reversed = String(reversed().prefix { $0.isIdentifierCharacter }.reversed())
        guard let first = reversed.first, !first.isNumber else { return nil }
        return reversed
    }
}
