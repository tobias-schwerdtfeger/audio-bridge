import CryptoKit
import Foundation
import Network

extension NWParameters {
    /// TCP encrypted with a key made from the address's secret. A Mac without the secret fails the
    /// handshake and never gets to send a message.
    static func bridge(secret: String, cableOnly: Bool = false) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = Data(HMAC<SHA256>.authenticationCode(for: Data("audio-bridge".utf8), using: SymmetricKey(data: Data(secret.utf8))))
        sec_protocol_options_add_pre_shared_key(options, key.dispatchData, Data("audio-bridge".utf8).dispatchData)
        // Network.framework offers pre-shared keys for TLS 1.2 only.
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        if cableOnly { parameters.prohibitedInterfaceTypes = [.wifi] }
        return parameters
    }
}

private extension Data {
    var dispatchData: __DispatchData { withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData }
}

/// One encrypted connection that carries messages. Everything runs on `queue`.
final class BridgeConnection {
    var onReady: () -> Void = {}
    var onMessage: (Message) -> Void = { _ in }
    /// Runs once, for every end except our own `close()`.
    var onClose: (End) -> Void = { _ in }

    struct End {
        let reason: String
        /// The other Mac could not be reached at all, which can pass by itself: macOS reports the same while it still
        /// asks for access to the local network. Every other end is an answer.
        var isUnreachable = false
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var heartbeat: DispatchSourceTimer?
    private var lastReceived = DispatchTime.now()
    private var isReady = false
    private var isClosed = false
    private var sentSamples = 0
    private var arrivedSamples = 0

    private static let heartbeatInterval = 2.0
    private static let silenceLimit = 6.0
    /// Half a second of audio. Beyond that the network is stuck, and new audio would only arrive late.
    private static let largestTransit = Int(bridgeSampleRate / 2)

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                isReady = true
                lastReceived = .now()
                receive()
                onReady()
            case .waiting(let error), .failed(let error):
                end(Self.explain(error))
            default: break
            }
        }
        lastReceived = .now()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.heartbeatInterval, repeating: Self.heartbeatInterval)
        timer.setEventHandler { [weak self] in self?.beat() }
        timer.resume()
        heartbeat = timer
        connection.start(queue: queue)
    }

    func send(_ message: Message) {
        guard isReady, !isClosed else { return }
        connection.send(content: message.encoded, completion: .idempotent)
    }

    /// Audio that was sent and that the other Mac has not confirmed. Only the other Mac can tell: the
    /// system accepts megabytes into its own network buffers, which is many seconds of audio.
    var samplesInTransit: Int { sentSamples - arrivedSamples }

    /// Returns false when the audio was left out because too much is still on its way.
    func sendAudio(_ samples: [Float]) -> Bool {
        guard samplesInTransit < Self.largestTransit else { return false }
        sentSamples += samples.count
        send(.audio(samples))
        return true
    }

    /// `total` counts from the start of the connection.
    func audioArrived(_ total: Int) { arrivedSamples = total }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        heartbeat?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func end(_ end: End) {
        guard !isClosed else { return }
        close()
        onClose(end)
    }

    private func beat() {
        let silence = Double(DispatchTime.now().uptimeNanoseconds - lastReceived.uptimeNanoseconds) / 1e9
        if silence > Self.silenceLimit { return end(End(reason: "The other Mac does not answer.", isUnreachable: true)) }
        send(.ping)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self, !isClosed else { return }
            if let data {
                lastReceived = .now()
                buffer.append(data)
                do {
                    while !isClosed, let message = try Message.next(from: &buffer) { onMessage(message) }
                } catch {
                    return end(End(reason: "The other Mac sent something unreadable. Use the same version on both."))
                }
            }
            if let error { return end(Self.explain(error)) }
            if isComplete { return end(End(reason: "The other Mac closed the connection.")) }
            receive()
        }
    }

    private static func explain(_ error: NWError) -> End {
        switch error {
        case .tls: End(reason: "This address was not accepted. Copy it again.")
        case .posix(.ECONNREFUSED): End(reason: "No session is open on the other Mac.")
        default: End(reason: "The other Mac cannot be reached.", isUnreachable: true)
        }
    }
}
