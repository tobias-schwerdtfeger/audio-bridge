import AVFoundation
import CoreAudio

/// Something that delivers audio at `bridgeSampleRate`, mono, from `start` until `stop`.
public protocol MicrophoneSource: AnyObject {
    func start(onAudio: @escaping ([Float]) -> Void, onFailure: @escaping (String) -> Void)
    func stop()
}

public struct Microphone: Identifiable, Equatable {
    public let id: String
    public let name: String

    /// Every input, including the virtual devices that apps such as Teams or Steam install.
    public static var available: [Microphone] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.map { Microphone(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// The Mac's own microphone, never a headset that happens to be connected.
    public static var builtIn: Microphone? {
        available.first { $0.id == "BuiltInMicrophoneDevice" }
    }

    /// The one to use until the person chooses. A virtual device is no candidate: it would most likely be silent.
    public static var preferred: Microphone? {
        builtIn ?? available.first { AVCaptureDevice(uniqueID: $0.id)?.transportType != Int32(kAudioDeviceTransportTypeVirtual) }
    }
}

/// Opens one chosen microphone. It never falls back to another one.
public final class MicrophoneCapture: NSObject, MicrophoneSource, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let microphoneID: String
    private let queue = DispatchQueue(label: "audio-bridge.capture", qos: .userInteractive)
    private var session: AVCaptureSession?
    private var observers: [NSObjectProtocol] = []
    private var onAudio: ([Float]) -> Void = { _ in }

    public init(microphoneID: String) {
        self.microphoneID = microphoneID
    }

    public func start(onAudio: @escaping ([Float]) -> Void, onFailure: @escaping (String) -> Void) {
        queue.async { [self] in
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                return onFailure("Allow Audio Bridge to use the microphone in System Settings > Privacy & Security.")
            }
            guard let device = AVCaptureDevice(uniqueID: microphoneID) else {
                return onFailure("The chosen microphone is not connected.")
            }
            let session = AVCaptureSession()
            let output = AVCaptureAudioDataOutput()
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: bridgeSampleRate, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ]
            output.setSampleBufferDelegate(self, queue: queue)
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input), session.canAddOutput(output) else {
                return onFailure("\(device.localizedName) could not be opened.")
            }
            session.addInput(input)
            session.addOutput(output)
            self.onAudio = onAudio
            // A headset that is switched off is not an error to the session: it only stops delivering audio.
            observers = [(Notification.Name.AVCaptureSessionRuntimeError, session as AnyObject), (AVCaptureDevice.wasDisconnectedNotification, device)]
                .map { name, object in
                    NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { _ in
                        onFailure("\(device.localizedName) stopped working.")
                    }
                }
            self.session = session
            session.startRunning()
        }
    }

    public func stop() {
        queue.async { [self] in
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            session?.stopRunning()
            session = nil
            onAudio = { _ in }
        }
    }

    public func captureOutput(_: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from _: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(block)
        var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
        let status = samples.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        if status == noErr { onAudio(samples) }
    }
}
