import AudioBridgeDriver
import CoreAudio

public struct AudioDevice: Equatable {
    public let id: AudioObjectID
    public let uid: String
    public let name: String

    init?(id: AudioObjectID) {
        guard let uid = id.readString(kAudioDevicePropertyDeviceUID) else { return nil }
        self.id = id
        self.uid = uid
        self.name = id.readString(kAudioObjectPropertyName) ?? uid
    }

    /// The virtual microphone of this app, once its driver is installed.
    public static func bridgeMicrophone() -> AudioDevice? {
        device(uid: kAudioBridgeDeviceUID)
    }

    public static func device(uid: String) -> AudioDevice? {
        all.first { $0.uid == uid }
    }

    public static var defaultInput: AudioDevice? {
        AudioObjectID.system.readUInt32(kAudioHardwarePropertyDefaultInputDevice).flatMap(AudioDevice.init)
    }

    public func makeDefaultInput() throws {
        var address = propertyAddress(kAudioHardwarePropertyDefaultInputDevice)
        var id = id
        try check(
            AudioObjectSetPropertyData(.system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &id),
            "Making \(name) the default input"
        )
    }

    private static var all: [AudioDevice] {
        AudioObjectID.system.readObjects(kAudioHardwarePropertyDevices).compactMap(AudioDevice.init)
    }
}
