/// Why a guarded private call did not happen or did not finish.
public enum SPIError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The feature is missing, disabled or failed its launch probe; `reasons` says which.
    case unavailable(SPIFeature, reasons: [String])
    /// The completion handler did not run within the timeout (a hidden or suspended page can
    /// leave one pending forever).
    case timedOut(operation: String, seconds: Double)
    /// WebKit ran the call and reported an error.
    case webKitFailure(operation: String, message: String)

    public var description: String {
        switch self {
        case .unavailable(let feature, let reasons):
            "\(feature.rawValue) is unavailable: \(reasons.joined(separator: "; "))"
        case .timedOut(let operation, let seconds):
            "\(operation) did not complete within \(seconds) s"
        case .webKitFailure(let operation, let message):
            "\(operation) failed: \(message)"
        }
    }
}
