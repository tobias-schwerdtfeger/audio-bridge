import CoreAudio
import Darwin
import Foundation

/// A process that is receiving audio from one or more input devices.
struct InputReader: Equatable {
    let pid: pid_t
    let bundleID: String
    let deviceIDs: [AudioObjectID]
}

/// Reports which other processes are reading from an input device, whenever that changes.
///
/// It asks Core Audio per process, so our own process can be left out. An app that reads the device inside a combined
/// device, as echo cancellation does, is reported with the device itself. It only observes; it never opens an input.
final class InputWatcher {
    private let queue: DispatchQueue
    private let onChange: ([InputReader]) -> Void
    private var watched: Set<AudioObjectID> = []
    private var readers: [InputReader] = []

    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
    private lazy var restartListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.startAgain() }

    private static let processProperties = [
        propertyAddress(kAudioProcessPropertyIsRunningInput),
        propertyAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput),
    ]

    /// `onChange` runs on `queue` with every current reader, on whichever device it reads.
    init(queue: DispatchQueue, onChange: @escaping ([InputReader]) -> Void) {
        self.queue = queue
        self.onChange = onChange
    }

    /// Call on `queue`.
    func start() throws {
        var address = propertyAddress(kAudioHardwarePropertyProcessObjectList)
        try check(
            AudioObjectAddPropertyListenerBlock(.system, &address, queue, listener),
            "Watching the list of audio processes"
        )
        address = propertyAddress(kAudioHardwarePropertyServiceRestarted)
        try check(
            AudioObjectAddPropertyListenerBlock(.system, &address, queue, restartListener),
            "Watching for a restart of Core Audio"
        )
        refresh()
    }

    /// Call on `queue`.
    func stop() {
        var address = propertyAddress(kAudioHardwarePropertyProcessObjectList)
        AudioObjectRemovePropertyListenerBlock(.system, &address, queue, listener)
        address = propertyAddress(kAudioHardwarePropertyServiceRestarted)
        AudioObjectRemovePropertyListenerBlock(.system, &address, queue, restartListener)
        for process in watched {
            for var address in Self.processProperties {
                AudioObjectRemovePropertyListenerBlock(process, &address, queue, listener)
            }
        }
        watched = []
        readers = []
    }

    /// Core Audio has restarted, for example because a driver was installed. It has forgotten all listeners, and gives
    /// out the same process ids again. Nobody reads right after a restart, so whoever does then is a new reader.
    func startAgain() {
        stop()
        onChange([])
        try? start()
    }

    private func refresh() {
        let processes = AudioObjectID.system.readObjects(kAudioHardwarePropertyProcessObjectList)
        for process in Set(processes).subtracting(watched) {
            for var address in Self.processProperties {
                AudioObjectAddPropertyListenerBlock(process, &address, queue, listener)
            }
        }
        // Core Audio drops the listeners of a process together with the process.
        watched = Set(processes)

        let current = processes.compactMap(Self.reader(for:)).sorted { $0.pid < $1.pid }
        guard current != readers else { return }
        readers = current
        onChange(current)
    }

    private static func reader(for process: AudioObjectID) -> InputReader? {
        guard process.readUInt32(kAudioProcessPropertyIsRunningInput) == 1,
              let pid = process.readUInt32(kAudioProcessPropertyPID).map({ pid_t(bitPattern: $0) }),
              pid != getpid()
        else { return nil }
        return InputReader(
            pid: pid,
            bundleID: process.readString(kAudioProcessPropertyBundleID) ?? "",
            deviceIDs: process.readObjects(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
        )
    }
}
