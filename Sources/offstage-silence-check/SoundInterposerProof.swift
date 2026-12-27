import AudioToolbox
import Darwin
import Foundation

/// Proof that the sound interposer (harness/lib/c/SoundInterposer.c) is loaded and in effect in this very process, taken
/// before anything that could reach the alert sound (ofs-285.13). The control run (no suppression) makes AppKit ask for
/// the alert on purpose, and only the interposer keeps that silent; the suppressed run relies on it for anything the
/// suppression misses. Without the proof the checker presses nothing and exits 4.
///
/// Two independent facts, both required:
/// 1. The interposer's log (`OFFSTAGE_SOUND_LOG`) has a `LOADED pid=<this pid>` line: its constructor ran in this
///    process.
/// 2. Each sound function, as bound in this executable, resolves into the interposer's image and not AudioToolbox: dyld
///    applied its interpositions here, as it does for AppKit's calls (NSBeep reaches the sound server through them).
///
/// The functions are only looked at, never called.
struct SoundInterposerProof: Codable {
    /// Why the proof could not be taken.
    struct Refusal: Error, CustomStringConvertible {
        var description: String
    }

    /// The image the interposer is built as (scripts/test-silence.zsh, scripts/swiftpm.zsh).
    static let imageName = "SoundInterposer.dylib"
    static let logVariable = "OFFSTAGE_SOUND_LOG"

    var pid: Int32
    var logPath: String
    /// The image each sound function resolves to here, by function name.
    var boundTo: [String: String]

    /// The sound functions as this executable binds them. Taking their address goes through the same binding dyld
    /// rewrites for an interposition.
    private static var boundFunctions: [(name: String, address: UnsafeRawPointer)] {
        let alert: @convention(c) (SystemSoundID) -> Void = AudioServicesPlayAlertSound
        let alertWithCompletion: @convention(c) (SystemSoundID, (@convention(block) () -> Void)?) -> Void =
            AudioServicesPlayAlertSoundWithCompletion
        let system: @convention(c) (SystemSoundID) -> Void = AudioServicesPlaySystemSound
        let systemWithCompletion: @convention(c) (SystemSoundID, (@convention(block) () -> Void)?) -> Void =
            AudioServicesPlaySystemSoundWithCompletion
        return [
            ("AudioServicesPlayAlertSound", unsafeBitCast(alert, to: UnsafeRawPointer.self)),
            ("AudioServicesPlayAlertSoundWithCompletion", unsafeBitCast(alertWithCompletion, to: UnsafeRawPointer.self)),
            ("AudioServicesPlaySystemSound", unsafeBitCast(system, to: UnsafeRawPointer.self)),
            ("AudioServicesPlaySystemSoundWithCompletion", unsafeBitCast(systemWithCompletion, to: UnsafeRawPointer.self)),
        ]
    }

    /// Takes the proof, or says what is missing: both halves are always judged, and every reason is given.
    static func take(environment: [String: String] = ProcessInfo.processInfo.environment) throws(Refusal) -> SoundInterposerProof {
        let pid = getpid()
        var reasons: [String] = []
        let logPath = environment[logVariable] ?? ""
        if logPath.isEmpty {
            reasons.append("\(logVariable) is not set, so the interposer cannot report that it loaded")
        } else if let log = try? String(contentsOfFile: logPath, encoding: .utf8) {
            if !log.split(separator: "\n").contains(where: { $0.hasPrefix("LOADED pid=\(pid) ") }) {
                reasons.append("the interposer's log \(logPath) has no LOADED line for pid \(pid)")
            }
        } else {
            reasons.append("the interposer's log \(logPath) cannot be read")
        }
        var boundTo: [String: String] = [:]
        for function in boundFunctions {
            var info = Dl_info()
            guard dladdr(function.address, &info) != 0, let file = info.dli_fname else {
                reasons.append("\(function.name) resolves to no image")
                continue
            }
            let image = String(cString: file)
            boundTo[function.name] = image
            if URL(fileURLWithPath: image).lastPathComponent != imageName {
                reasons.append("\(function.name) resolves to \(image), not \(imageName)")
            }
        }
        guard reasons.isEmpty else { throw Refusal(description: reasons.joined(separator: "; ")) }
        return SoundInterposerProof(pid: pid, logPath: logPath, boundTo: boundTo)
    }

    /// The sound calls the interposer has logged for this process so far (it plays none of them).
    func soundCalls() -> Int {
        guard let log = try? String(contentsOfFile: logPath, encoding: .utf8) else { return -1 }
        let marker = " pid=\(pid) "
        return log.split(separator: "\n").filter { $0.hasPrefix("SOUND ") && $0.contains(marker) }.count
    }
}
