import CoreAudio
import Foundation

/// Microphones macOS knows about, for the `micDevice` setting (a device's UID: stable across reboots and replugs).
public enum AudioDevices {
    public struct Input: Sendable, Hashable {
        public let id: AudioDeviceID
        public let uid: String
        public let name: String
    }

    public static func inputs() -> [Input] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannels(id) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return Input(id: id, uid: uid, name: name)
        }
    }

    public static func id(forUID uid: String) -> AudioDeviceID? { inputs().first { $0.uid == uid }?.id }

    /// The microphone a recording should use right now: the chosen one (`micDevice`) if it's plugged in, else the
    /// system default input, read fresh from CoreAudio. Nil when neither can be found.
    /// Read fresh because AVAudioEngine can keep the default's old device number after the device is renumbered:
    /// on Dec 4 Toaster opened the C270 webcam, its microphone came back as device 116 instead of 153, and every
    /// new engine still asked for 153 ("no object with given ID 153") until Larynx was restarted.
    public static func current(chosenUID: String) -> AudioDeviceID? {
        pick(chosen: chosenUID.isEmpty ? nil : id(forUID: chosenUID), systemDefault: defaultInput(),
             hasInput: { inputChannels($0) > 0 })
    }

    static func pick(chosen: AudioDeviceID?, systemDefault: AudioDeviceID?, hasInput: (AudioDeviceID) -> Bool) -> AudioDeviceID? {
        if let chosen { return chosen }
        if let systemDefault, systemDefault != kAudioObjectUnknown, hasInput(systemDefault) { return systemDefault }
        return nil
    }

    static func defaultInput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr else { return nil }
        return id
    }

    static func inputChannels(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
