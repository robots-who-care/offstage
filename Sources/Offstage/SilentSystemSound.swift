import AudioToolbox
import Foundation
import Synchronization

/// The `dev-silent-sound` hook (ofs-285.15): one request from the app to the system sound server that nobody can hear.
/// harness/gate.zsh and harness/e2e.zsh fail a run in which an Offstage process asked the sound server for any sound
/// (harness/lib/python/sound_requests.py); `OFFSTAGE_TEST_SILENT_SOUND=1` fires this hook to show that invariant failing
/// without a sound.
///
/// Silent by construction: the sound is a system sound made with `AudioServicesCreateSystemSoundID` from a WAV whose
/// samples are all zero (checked after it is written), played with `AudioServicesPlaySystemSound`. The sound server logs
/// it like any request, with the app's pid and the sound's own id (4097 and up). If the WAV cannot be written or read
/// back as zeros, or the sound cannot be made, or its id is one of the system's own (the alert, the screen flash,
/// vibrate), the hook fails and plays nothing: it never falls back to an alert. It never calls `NSBeep` or
/// `AudioServicesPlayAlertSound`.
enum SilentSystemSound {
    enum Failure: Error, CustomStringConvertible {
        case write(String)
        case notSilent
        case create(OSStatus)
        case reserved(SystemSoundID)

        var description: String {
            switch self {
            case .write(let reason): "the silent WAV could not be written: \(reason); nothing played"
            case .notSilent: "the silent WAV did not read back as all-zero samples; nothing played"
            case .create(let status): "AudioServicesCreateSystemSoundID failed (\(status)); nothing played"
            case .reserved(let sound): "the sound got the system's own id \(sound); nothing played"
            }
        }
    }

    /// 0.2 s of 16-bit mono PCM at 8 kHz.
    static let sampleCount = 1600
    static let headerSize = 44

    /// The sound, made once per process.
    private static let made = Mutex<SystemSoundID?>(nil)

    /// A WAV of `sampleCount` samples, every one 0.
    static func wave(sampleCount: Int = sampleCount) -> Data {
        var wave = Data("RIFF".utf8)
        func append<Integer: FixedWidthInteger>(_ value: Integer) {
            withUnsafeBytes(of: value.littleEndian) { wave.append(contentsOf: $0) }
        }
        append(UInt32(36 + sampleCount * 2))
        wave.append(contentsOf: Data("WAVEfmt ".utf8))
        append(UInt32(16))  // format chunk size
        append(UInt16(1))  // PCM
        append(UInt16(1))  // mono
        append(UInt32(8000))  // sample rate
        append(UInt32(16000))  // byte rate
        append(UInt16(2))  // block align
        append(UInt16(16))  // bits per sample
        wave.append(contentsOf: Data("data".utf8))
        append(UInt32(sampleCount * 2))
        wave.append(Data(count: sampleCount * 2))
        return wave
    }

    /// True for a WAV of this layout whose samples are all zero.
    static func isSilent(_ data: Data, sampleCount: Int = sampleCount) -> Bool {
        data.count == headerSize + sampleCount * 2 && data.prefix(4) == Data("RIFF".utf8)
            && data.dropFirst(headerSize).allSatisfy { $0 == 0 }
    }

    /// False for the ids the system keeps for itself: playing those is the alert, a screen flash or a vibration.
    static func isOwnSound(_ sound: SystemSoundID) -> Bool {
        sound != 0 && ![kSystemSoundID_UserPreferredAlert, kSystemSoundID_FlashScreen, kSystemSoundID_Vibrate].contains(sound)
    }

    /// Plays the silent sound once and returns its id.
    static func play(directory: URL = FileManager.default.temporaryDirectory) throws(Failure) -> SystemSoundID {
        let sound = try made.withLock { (cached: inout SystemSoundID?) throws(Failure) -> SystemSoundID in
            if let cached { return cached }
            let created = try make(in: directory)
            cached = created
            return created
        }
        AudioServicesPlaySystemSound(sound)
        return sound
    }

    private static func make(in directory: URL) throws(Failure) -> SystemSoundID {
        let file = directory.appendingPathComponent("offstage-dev-silent-sound.wav")
        do {
            try wave().write(to: file, options: .atomic)
        } catch {
            throw .write(String(describing: error))
        }
        guard let written = try? Data(contentsOf: file), isSilent(written) else { throw .notSilent }
        var sound: SystemSoundID = 0
        let status = AudioServicesCreateSystemSoundID(file as CFURL, &sound)
        guard status == noErr else { throw .create(status) }
        guard isOwnSound(sound) else { throw .reserved(sound) }
        return sound
    }
}
