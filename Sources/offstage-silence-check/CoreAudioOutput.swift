import CoreAudio
import Darwin

/// Core Audio's view of which processes are producing output, through its per-process objects.
/// A process shows as running output while it holds an output stream open, whatever the samples
/// are, so a silent fixture still shows up.
enum CoreAudioOutput {
    /// One process Core Audio knows an audio client for.
    struct ProcessState: Equatable {
        let pid: pid_t
        let isRunningOutput: Bool
    }

    /// Every process Core Audio lists, with whether it is running output.
    static func processes() -> [ProcessState] {
        objectIdentifiers().compactMap { object in
            guard let pid: pid_t = value(of: kAudioProcessPropertyPID, on: object),
                  let isRunning: UInt32 = value(of: kAudioProcessPropertyIsRunningOutput, on: object)
            else { return nil }
            return ProcessState(pid: pid, isRunningOutput: isRunning != 0)
        }
    }

    /// The pids among `pids` that are running output right now.
    static func pidsRunningOutput(among pids: Set<pid_t>) -> Set<pid_t> {
        Set(processes().filter { $0.isRunningOutput && pids.contains($0.pid) }.map(\.pid))
    }

    private static func objectIdentifiers() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objects) == noErr
        else { return [] }
        return objects
    }

    private static func value<Value: FixedWidthInteger>(of selector: AudioObjectPropertySelector, on object: AudioObjectID) -> Value? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var result: Value = 0
        var size = UInt32(MemoryLayout<Value>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result
    }
}
