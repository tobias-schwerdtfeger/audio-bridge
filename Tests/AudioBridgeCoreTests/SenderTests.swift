import Network
import XCTest
@testable import AudioBridgeCore

final class SenderTests: XCTestCase {
    private final class Source: MicrophoneSource {
        let works: Bool
        init(works: Bool) { self.works = works }
        func start(onAudio: @escaping ([Float]) -> Void, onFailure: @escaping (String) -> Void) {
            if works { onAudio([0.5]) } else { onFailure("not connected") }
        }
        func stop() {}
    }

    /// The other Mac asks for audio only once, so a choice made after a failure has to open the microphone by itself.
    func testChoosingAnotherMicrophoneAfterAFailureSendsAudio() throws {
        let queue = DispatchQueue(label: "other Mac"), secret = BridgeAddress.newSecret()
        let ready = expectation(description: "listening"), failed = expectation(description: "failed"), audio = expectation(description: "audio")
        var connection: BridgeConnection?
        let listener = try NWListener(using: .bridge(secret: secret))
        listener.stateUpdateHandler = { if $0 == .ready { ready.fulfill() } }
        listener.newConnectionHandler = { incoming in
            let new = BridgeConnection(incoming, queue: queue)
            new.onMessage = { [weak new] message in
                switch message {
                case .hello:
                    new?.send(.hello(hostName: "127.0.0.1", computerName: "Other Mac"))
                    new?.send(.start)
                case .failed: failed.fulfill()
                case .audio: audio.fulfill()
                default: break
                }
            }
            connection = new
            new.start()
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)

        var works = false
        let sender = MicrophoneSender(makeSource: { Source(works: works) }, onStatus: { _ in })
        sender.connect(to: BridgeAddress(host: "127.0.0.1", port: listener.port!.rawValue, secret: secret), alternateHost: "127.0.0.1")
        wait(for: [failed], timeout: 5)
        works = true
        sender.microphoneChanged()
        wait(for: [audio], timeout: 5)
        sender.disconnect()
        listener.cancel()
        _ = connection
    }
}
