import Darwin
import Foundation
import ObjectiveC
import SPIHeaderScanner

/// What the Objective-C runtime (or dyld) says about one declared symbol.
public enum SPIPresence: Sendable, Equatable {
    /// The selector, class or function exists in this process.
    case present
    /// It does not exist; the detail says which part is missing.
    case missing(String)
    /// It cannot be checked from outside WebKit; the detail says why. Treated as usable.
    case unverifiable(String)
}

/// Looks declared symbols up with `NSClassFromString`, `respondsToSelector:` semantics and
/// `dlsym` (functions and constants). This is the only place that turns header names into runtime lookups.
enum SPIRuntimeCheck {
    static func presence(of declaration: SPIDeclaration) -> SPIPresence {
        switch declaration.kind {
        case .privateClass:
            return NSClassFromString(declaration.name) == nil ? .missing("class \(declaration.name)") : .present
        case .instanceMethod, .classMethod, .property, .presenceOnly:
            return memberPresence(of: declaration)
        case .delegateCallback:
            return callbackPresence(of: declaration)
        case .function:
            return address(ofSymbol: declaration.name) == nil ? .missing("function \(declaration.name)") : .present
        case .constant:
            return address(ofSymbol: declaration.name) == nil ? .missing("constant \(declaration.name)") : .present
        }
    }

    /// The address of a C function or an exported constant in any loaded image (dlsym with RTLD_DEFAULT), or nil.
    static func address(ofSymbol name: String) -> UnsafeMutableRawPointer? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)
    }

    /// The owner class must exist and respond to the getter (and setter, for a property).
    private static func memberPresence(of declaration: SPIDeclaration) -> SPIPresence {
        guard let ownerClass = NSClassFromString(declaration.owner) else {
            return .missing("class \(declaration.owner)")
        }
        // Class members are looked up on the metaclass, as +respondsToSelector: does.
        let lookupClass: AnyClass = declaration.isClassMember ? object_getClass(ownerClass)! : ownerClass
        for selectorName in declaration.runtimeNames where !class_respondsToSelector(lookupClass, NSSelectorFromString(selectorName)) {
            return .missing("\(declaration.isClassMember ? "+" : "-")[\(declaration.owner) \(selectorName)]")
        }
        return .present
    }

    /// WebKit asks the delegate with respondsToSelector:, so the callback itself always "exists".
    /// When WebKit registers the protocol at runtime, its method list says whether WebKit knows it.
    private static func callbackPresence(of declaration: SPIDeclaration) -> SPIPresence {
        guard let runtimeProtocol = objc_getProtocol(declaration.owner) else {
            return .unverifiable("WebKit does not register <\(declaration.owner)> at runtime")
        }
        let selector = NSSelectorFromString(declaration.name)
        for isRequired in [false, true] {
            if protocol_getMethodDescription(runtimeProtocol, selector, isRequired, true).name != nil { return .present }
        }
        return .missing("<\(declaration.owner)> has no \(declaration.name)")
    }
}
