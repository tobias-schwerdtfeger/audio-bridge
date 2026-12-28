import XCTest
@testable import AudioBridgeCore

final class ProtocolTests: XCTestCase {
    func testMessagesSurviveArbitrarySplits() throws {
        let sent: [Message] = [.start, .hello(hostName: "studio.local", computerName: "Anna’s Mac Studio"), .audio([0.5, -1, 0]), .received(samples: 1 << 40, waiting: 3840), .ping, .failed("No microphone"), .stop]
        var buffer = Data(), received: [Message] = []
        for byte in sent.reduce(Data(), { $0 + $1.encoded }) {
            buffer.append(byte)
            while let message = try Message.next(from: &buffer) { received.append(message) }
        }
        XCTAssertEqual(received, sent)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testUnderstandsTheNameFromVersionOne() throws {
        var buffer = Data([3, 0, 0, 0, 12]) + Data("studio.local".utf8)
        XCTAssertEqual(try Message.next(from: &buffer), .hello(hostName: "studio.local", computerName: "studio"))
    }

    func testRejectsUnknownAndOversizedMessages() {
        var unknown = Data([99, 0, 0, 0, 0])
        XCTAssertThrowsError(try Message.next(from: &unknown))
        var oversized = Data([4, 255, 255, 255, 255])
        XCTAssertThrowsError(try Message.next(from: &oversized))
    }

    func testAddressAvoidsNetworksOfVirtualMachines() {
        let bridge = (interface: "bridge100", host: "192.168.64.1"), direct = (interface: "bridge0", host: "169.254.10.2")
        XCTAssertEqual(BridgeAddress.reachableHost(of: [bridge, (interface: "en10", host: "10.0.0.3"), (interface: "en1", host: "10.0.0.2"), direct]), "10.0.0.2")
        XCTAssertEqual(BridgeAddress.reachableHost(of: [direct, bridge]), "192.168.64.1")
        XCTAssertNil(BridgeAddress.reachableHost(of: [direct]))
    }

    func testAddressRoundTripAndRejection() {
        let address = BridgeAddress(host: "192.168.1.20", port: 5005, secret: BridgeAddress.newSecret())
        XCTAssertEqual(BridgeAddress("  \(address.text)\n"), address)
        for text in ["", "192.168.1.20:5005", "192.168.1.20/\(address.secret)", "192.168.1.20:99999/\(address.secret)", ":5005/\(address.secret)", "192.168.1.20:5005/short"] {
            XCTAssertNil(BridgeAddress(text), text)
        }
    }
}
