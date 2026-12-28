import Foundation
import Network

/// Runs on the Mac that uses the remote microphone. It holds the session open for the Mac with the
/// microphone, asks for audio when an app starts reading from the virtual microphone, passes the audio on to
/// it, and stops when the last app is done.
public final class MicrophoneReceiver {
    public enum Status: Equatable {
        case off
        /// The session is open and no Mac is connected.
        case waiting
        case ready
        case streaming
        case failed(String)
    }

    private let queue = DispatchQueue(label: "audio-bridge.receiver", qos: .userInteractive)
    private let findDevice: () -> AudioDevice?
    private let onStatus: (Status) -> Void
    private let onOtherMac: (_ computerName: String) -> Void
    private var listener: NWListener?
    /// Everything that has connected, including Macs that have not yet proven they know the secret.
    private var connections: [ObjectIdentifier: BridgeConnection] = [:]
    /// The one Mac whose microphone is used.
    private var sender: BridgeConnection?
    private var senderName: String?
    private var watcher: InputWatcher?
    private var readers: [InputReader] = []
    private var feed: MicrophoneFeed?
    /// The other Mac has reported that its microphone does not work, and has sent no audio since.
    private var hasMicrophoneFailed = false
    private var receivedSamples = 0

    private static let retryDelay = 3.0

    /// The callbacks run on a private queue. `onOtherMac` gives the name of the Mac that has connected.
    public init(
        findDevice: @escaping () -> AudioDevice? = AudioDevice.bridgeMicrophone,
        onStatus: @escaping (Status) -> Void,
        onOtherMac: @escaping (_ computerName: String) -> Void = { _ in }
    ) {
        self.findDevice = findDevice
        self.onStatus = onStatus
        self.onOtherMac = onOtherMac
    }

    public func start(port: UInt16, secret: String) {
        queue.async { [self] in
            stopNow()
            do {
                let watcher = InputWatcher(queue: queue) { [weak self] readers in
                    self?.readers = readers
                    self?.update()
                }
                try watcher.start()
                self.watcher = watcher
            } catch {
                return onStatus(.failed("\(error)"))
            }
            listen(port: port, secret: secret)
        }
    }

    /// A listener that has failed never recovers, for example when another copy of the app held the port. So a new one
    /// is tried until the session is stopped.
    private func listen(port: UInt16, secret: String) {
        let portProblem = Status.failed("Port \(port) is not available on this Mac.")
        let parameters = NWParameters.bridge(secret: secret)
        parameters.allowLocalEndpointReuse = true
        let session = watcher
        let retry = { [weak self] in
            guard let self else { return }
            onStatus(portProblem)
            queue.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
                guard let self, let session, watcher === session else { return }
                listener?.cancel()
                listen(port: port, secret: secret)
            }
        }
        guard let listener = try? NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!) else { return retry() }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.onStatus(.waiting)
            case .waiting: self?.onStatus(portProblem)
            case .failed: retry()
            default: break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    public func stop() {
        queue.async { [self] in
            stopNow()
            onStatus(.off)
        }
    }

    private func stopNow() {
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.close() }
        connections = [:]
        sender = nil
        watcher?.stop()
        watcher = nil
        readers = []
        feed = nil
    }

    private func accept(_ incoming: NWConnection) {
        let connection = BridgeConnection(incoming, queue: queue)
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.onMessage = { [weak self, weak connection] message in
            guard let self, let connection else { return }
            if case .hello(let hostName, let computerName) = message {
                return welcome(connection, from: hostName, named: computerName)
            }
            guard sender === connection else { return }
            switch message {
            case .audio(let samples):
                feed?.add(samples)
                if hasMicrophoneFailed, feed != nil {
                    // The person has chosen a microphone that works.
                    hasMicrophoneFailed = false
                    onStatus(.streaming)
                }
                receivedSamples += samples.count
                connection.send(.received(samples: receivedSamples, waiting: feed?.waitingSamples ?? 0))
            case .failed(let reason):
                hasMicrophoneFailed = true
                onStatus(.failed("On the other Mac: \(reason)"))
            default: break
            }
        }
        connection.onClose = { [weak self, weak connection] _ in
            guard let self else { return }
            connections[id] = nil
            guard let connection, sender === connection else { return }
            sender = nil
            feed = nil
            onStatus(.waiting)
        }
        connection.start()
    }

    private func welcome(_ connection: BridgeConnection, from name: String, named computerName: String) {
        if let sender {
            guard senderName == name else { return connection.send(.failed("Another Mac is already connected.")) }
            // The same Mac on a better route, or back after its old connection broke without a word.
            sender.close()
            connections[ObjectIdentifier(sender)] = nil
            feed = nil
        }
        sender = connection
        senderName = name
        receivedSamples = 0
        connection.send(.hello(hostName: BridgeAddress.localHostName, computerName: BridgeAddress.computerName))
        onOtherMac(computerName)
        onStatus(.ready)
        update()
    }

    /// Brings the stream in line with whether any app is reading from the virtual microphone.
    private func update() {
        guard let sender else { return }
        let device = findDevice()
        let isWanted = device.map { device in readers.contains { $0.deviceIDs.contains(device.id) } } ?? false
        if isWanted, feed == nil, let device {
            hasMicrophoneFailed = false
            sender.send(.start)
            feed = MicrophoneFeed(device: device) { [weak self] feed, error in
                self?.queue.async {
                    guard let self, self.feed === feed else { return }
                    self.feed = nil
                    self.sender?.send(.stop)
                    self.onStatus(.failed("\(error)"))
                }
            }
            onStatus(.streaming)
        } else if !isWanted, feed != nil {
            sender.send(.stop)
            feed = nil
            onStatus(.ready)
        }
    }
}
