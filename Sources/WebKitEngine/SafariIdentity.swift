import Foundation

/// The application name that makes Offstage's pages identify as the installed Safari, read at
/// run time so the user agent follows Safari's updates.
enum SafariIdentity {
    /// Used when Safari cannot be read.
    static let fallbackApplicationName = "Version/27.0 Safari/605.1.15"

    /// Where Safari lives: the cryptex copy is the one that updates in place.
    static let bundlePaths = [
        "/Applications/Safari.app",
        "/System/Cryptexes/App/System/Applications/Safari.app",
    ]

    /// WebKit's frozen build token in every Safari user agent.
    private static let webKitToken = "605.1.15"

    /// Resolved once: Safari does not change under a running app in a way that matters.
    static let applicationName = applicationName(bundlePaths: bundlePaths)

    /// The application name for the first readable Safari bundle, or the fallback.
    static func applicationName(bundlePaths: [String]) -> String {
        for path in bundlePaths {
            let version = Bundle(path: path)?.infoDictionary?["CFBundleShortVersionString"] as? String
            if let version, let name = applicationName(forVersion: version) { return name }
        }
        return fallbackApplicationName
    }

    /// "Version/<major.minor> Safari/<WebKit token>" for "27.0.1", the form Safari reports (it
    /// drops the patch level). Nil when the version has no numeric major.minor.
    static func applicationName(forVersion version: String) -> String? {
        let numbers = version.split(separator: ".").prefix(2).map { Int($0) }
        guard let major = numbers.first ?? nil else { return nil }
        let minor = numbers.count > 1 ? (numbers[1] ?? 0) : 0
        return "Version/\(major).\(minor) Safari/\(webKitToken)"
    }
}
