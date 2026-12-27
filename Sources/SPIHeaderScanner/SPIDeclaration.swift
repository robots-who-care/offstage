/// One private symbol declared in `OffstageSPI.h`.
///
/// The build generates SPIGuard's symbol table from these, and the tests compare them with
/// what `Offstage --capabilities` reports, so the header stays the only list of private API.
public struct SPIDeclaration: Hashable, Sendable, Codable {
    /// What kind of runtime entity the declaration names, which decides how it is looked up.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        /// A private class, looked up by name.
        case privateClass = "class"
        /// An instance method, checked with `instancesRespond(to:)` on the owner class.
        case instanceMethod = "instance-method"
        /// A class method, checked with `responds(to:)` on the owner class.
        case classMethod = "class-method"
        /// A property: its getter and, unless read-only, its setter.
        case property
        /// A delegate method WebKit calls on an object Offstage supplies.
        case delegateCallback = "delegate-callback"
        /// A C function, resolved by symbol name at run time.
        case function
        /// A method that is only checked for presence, never called.
        case presenceOnly = "presence-only"
        /// An exported constant (an error userInfo key), resolved by symbol name at run time and read, never linked.
        case constant
    }

    public let kind: Kind
    /// The class or runtime protocol that owns the symbol. Empty for C functions and constants;
    /// the class itself for `privateClass`.
    public let owner: String
    /// The selector, property getter, class name, function name or constant name.
    public let name: String
    /// The property setter, or nil for read-only properties and every other kind.
    public let setter: String?
    /// True for class methods and class properties.
    public let isClassMember: Bool
    /// The 1-based header line where the declaration starts.
    public let headerLine: Int

    public init(kind: Kind, owner: String, name: String, setter: String? = nil,
                isClassMember: Bool = false, headerLine: Int) {
        self.kind = kind
        self.owner = owner
        self.name = name
        self.setter = setter
        self.isClassMember = isClassMember
        self.headerLine = headerLine
    }

    /// A stable, unique, Objective-C-style name, for example `-[SomeClass _method:]`,
    /// `+[SomeClass _classMethod]`, `@class _SomePrivateClass`, `-[<SomeProtocol> _callback:]`,
    /// `some_function()` or `extern _SomeConstant`.
    public var identifier: String {
        switch kind {
        case .privateClass: return "@class \(name)"
        case .function: return "\(name)()"
        case .constant: return "extern \(name)"
        case .delegateCallback: return "-[<\(owner)> \(name)]"
        case .instanceMethod, .classMethod, .property, .presenceOnly:
            return "\(isClassMember ? "+" : "-")[\(owner) \(name)]"
        }
    }

    /// Every runtime name this symbol answers to: selectors, the class name, the function name or
    /// the constant's symbol name.
    /// `OFFSTAGE_SPI_DISABLE` entries are matched against these.
    public var runtimeNames: [String] {
        [name] + (setter.map { [$0] } ?? [])
    }
}
