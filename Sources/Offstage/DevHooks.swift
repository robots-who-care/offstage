import Foundation
import Security

/// Hooks that exist for the test harnesses and nothing else.
///
/// They are enabled only when the running executable is signed with an Apple Development
/// certificate. Every other case switches them off, so the shipped app answers
/// `dev-force-activation` with an error: Developer ID and Mac App Store signatures, ad-hoc
/// signatures (the Stage 1 Homebrew formula ships ad hoc), and a signature that cannot be read.
enum DevHooks {
    /// True only for an Apple Development signature.
    static var isEnabled: Bool { isEnabled(leafCertificateName: ownLeafCertificateName()) }

    /// A development signature has an "Apple Development: ..." leaf certificate. Ad hoc has none,
    /// and a failed lookup also gives nil; both fail closed.
    static func isEnabled(leafCertificateName: String?) -> Bool {
        guard let leafCertificateName else { return false }
        return leafCertificateName.hasPrefix("Apple Development")
    }

    /// The subject summary of the signing certificate, or nil when the signature has none.
    private static func ownLeafCertificateName() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &information) == errSecSuccess,
              let dictionary = information as? [String: Any],
              let certificates = dictionary[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else { return nil }
        return SecCertificateCopySubjectSummary(leaf) as String?
    }
}
