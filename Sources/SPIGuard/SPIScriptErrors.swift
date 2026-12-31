import Foundation
import OffstageSPI

/// What WebKit's script errors say beyond their public fields (`script.exception-message`, ofs-5uz.23).
@MainActor
public enum SPIScriptErrors {
    /// WebKit's message for the JavaScript exception that ended a script call (`WKError.javaScriptExceptionOccurred`,
    /// whose public description says only "A JavaScript exception occurred"), read from the private userInfo key the
    /// header declares. Nil when the feature is unavailable, the key cannot be read or the error holds no message under
    /// it: callers keep an answer built from the public error for that.
    /// `features` is the view of the web view the call ran in (`SPIFeatures.of`); the process-wide registry by default.
    public static func exceptionMessage(of error: any Error, features: SPIFeatures = .processWide) -> String? {
        guard features.isUsable(.scriptExceptionMessage), let key = exceptionMessageKey() else { return nil }
        return (error as NSError).userInfo[key] as? String
    }

    /// The key's value from WebKit's own constant, never a spelled-out string.
    private static func exceptionMessageKey() -> String? {
        guard let symbol = SPIRuntimeCheck.address(ofSymbol: "_WKJavaScriptExceptionMessageErrorKey") else { return nil }
        let constant: _WKJavaScriptExceptionMessageErrorKey_pointer = UnsafeRawPointer(symbol).assumingMemoryBound(to: NSString?.self)
        return constant.pointee as String?
    }
}
