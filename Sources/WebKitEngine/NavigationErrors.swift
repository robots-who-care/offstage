import Foundation

/// Turns the errors a navigation can end with into one line the agent can act on.
enum NavigationErrors {
    /// The line for a failed load: what went wrong, the address, and the system's code.
    static func describe(_ error: any Error, url: URL?) -> String {
        if PageCrashLog.isTermination(error) { return PageCrashLog.inFlightMessage }
        let nsError = error as NSError
        let address = url?.absoluteString ?? (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString ?? "the page"
        let code = "\(nsError.domain) \(nsError.code)"
        guard nsError.domain == NSURLErrorDomain else { return "\(nsError.localizedDescription) (\(code)) for \(address)" }
        return "\(reason(forURLErrorCode: nsError.code, fallback: nsError.localizedDescription)) (\(code)) for \(address)"
    }

    /// The line for a page that loaded with an HTTP error status.
    static func describe(statusCode: Int, url: URL?) -> String {
        let reason = HTTPURLResponse.localizedString(forStatusCode: statusCode)
        return "HTTP \(statusCode) (\(reason)) at \(url?.absoluteString ?? "the page")"
    }

    private static func reason(forURLErrorCode code: Int, fallback: String) -> String {
        switch code {
        case NSURLErrorCancelled: "the navigation was canceled or replaced by a newer one"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: "the host name could not be resolved"
        case NSURLErrorCannotConnectToHost: "the server refused the connection or is unreachable"
        case NSURLErrorTimedOut: "the server did not answer in time"
        case NSURLErrorNotConnectedToInternet: "this Mac has no network connection"
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid:
            "the secure connection could not be established"
        default: fallback
        }
    }
}
