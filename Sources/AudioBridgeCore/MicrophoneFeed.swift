import AudioBridgeDriver
import CoreAudio
import Foundation
import os

/// Hands the remote microphone's audio to the virtual microphone every 10 ms, until it is released.
///
/// The audio is not played into the device, because apps that record the sound of other apps would pick it up:
/// Screen Sharing sent it straight back to the person speaking.
final class MicrophoneFeed {
    private let buffer = OSAllocatedUnfairLock(initialState: JitterBuffer(target: Int(bridgeSampleRate * 0.08)))
    private let timer: DispatchSourceTimer
    /// How far ahead of its moment a sample is handed over. Together with the driver's safety offset this lets a tick
    /// come 30 ms late, as it can on a busy Mac, before samples are missing.
    private static let lead = 960
    private static let log = Logger(subsystem: "local.audio-bridge", category: "feed")
    /// Keeps macOS from slowing down the timer of an app without a window.
    private let activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Passing on the microphone"
    )

    /// `onFailure` runs once, on a private queue.
    convenience init(device: AudioDevice, onFailure: @escaping (MicrophoneFeed, Error) -> Void) {
        self.init(deliver: device.takeAudio, onFailure: onFailure)
    }

    init(deliver: @escaping (Data) throws -> Void, onFailure: @escaping (MicrophoneFeed, Error) -> Void) {
        let queue = DispatchQueue(label: "audio-bridge.feed", qos: .userInteractive)
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let start = mach_absolute_time()
        var sent = 0, late = 0
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Int(Self.seconds(since: start) * bridgeSampleRate)
            let due = now + Self.lead - sent
            guard due > 0 else { return }
            let missed = now - sent - Int(kAudioBridgeSafetyOffset)
            if missed > 0 {
                late += missed
                Self.log.notice("Handed over \(missed) samples too late, \(late) so far.")
            }
            // After a pause, such as sleep, only the newest part is still wanted.
            let count = min(due, Int(bridgeSampleRate / 2))
            sent += due - count
            var samples = [Float](repeating: 0, count: count)
            samples.withUnsafeMutableBufferPointer { output in self.buffer.withLockUnchecked { $0.read(into: output) } }
            var header = AudioBridgeAudioHeader(startHostTime: start, firstSample: Int64(sent))
            var data = Data(bytes: &header, count: MemoryLayout.size(ofValue: header))
            samples.withUnsafeBytes { data.append(contentsOf: $0) }
            sent += count
            do {
                try deliver(data)
            } catch {
                timer.cancel()
                onFailure(self, error)
            }
        }
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .nanoseconds(0))
        timer.activate()
    }

    deinit {
        timer.cancel()
        ProcessInfo.processInfo.endActivity(activity)
    }

    func add(_ samples: [Float]) {
        buffer.withLock { $0.write(samples) }
    }

    /// How much audio has arrived and is not passed on yet.
    var waitingSamples: Int { buffer.withLock { $0.fill } }

    private static let secondsPerTick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) / 1e9
    }()

    private static func seconds(since start: UInt64) -> Double {
        Double(mach_absolute_time() - start) * secondsPerTick
    }
}

private extension AudioDevice {
    func takeAudio(_ data: Data) throws {
        var address = propertyAddress(AudioObjectPropertySelector(kAudioBridgePropertyAudio))
        let value = data as CFData
        try withExtendedLifetime(value) {
            var pointer = Unmanaged.passUnretained(value).toOpaque()
            try check(
                AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: pointer)), &pointer),
                "Passing audio to \(name)"
            )
        }
    }
}
