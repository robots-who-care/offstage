import Foundation

/// Safari's user agent token, worked out here from the installed Safari, independently of the
/// factory's own code, so the check compares two implementations.
enum SafariReference {
    static func expectedApplicationName() -> String {
        let paths = ["/Applications/Safari.app", "/System/Cryptexes/App/System/Applications/Safari.app"]
        for path in paths {
            let plist = NSDictionary(contentsOfFile: path + "/Contents/Info.plist")
            guard let version = plist?["CFBundleShortVersionString"] as? String else { continue }
            let parts = version.split(separator: ".")
            guard parts.count >= 2 else { continue }
            return "Version/\(parts[0]).\(parts[1]) Safari/605.1.15"
        }
        return "Version/27.0 Safari/605.1.15"
    }
}
