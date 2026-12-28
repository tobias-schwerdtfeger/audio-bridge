import XCTest
@testable import AudioBridgeCore

final class JitterBufferTests: XCTestCase {
    /// Plays `seconds` of a tone recorded by a clock that is off by `drift`, in 480-frame packets,
    /// into 512-frame callbacks. Returns the playback after its start and the fill levels.
    private func play(seconds: Int, drift: Double) -> (output: [Float], fills: [Int]) {
        var buffer = JitterBuffer(target: 3840)
        var output: [Float] = [], fills: [Int] = []
        var callback = [Float](repeating: 0, count: 512)
        var written = 0, played = 0
        while played < seconds * 48_000 {
            while Double(written) < Double(played) * (1 + drift) + 4_800 {
                buffer.write((0..<480).map { Float(sin(Double(written + $0) * 2 * .pi * 440 / 48_000)) + 2 })
                written += 480
            }
            callback.withUnsafeMutableBufferPointer { buffer.read(into: $0) }
            output += callback
            fills.append(buffer.fill)
            played += 512
        }
        return (Array(output.drop { $0 == 0 }), fills)
    }

    func testKeepsPlayingWhenTheMicrophoneClockIsSlow() { assertPlaysCleanly(drift: -0.0003) }
    func testKeepsPlayingWhenTheClocksAgree() { assertPlaysCleanly(drift: 0) }
    func testKeepsPlayingWhenTheMicrophoneClockIsFast() { assertPlaysCleanly(drift: 0.0003) }

    /// 100 seconds are six times what the correction needs to settle (target / 0.5 % = 16 s).
    private func assertPlaysCleanly(drift: Double) {
        let (output, fills) = play(seconds: 100, drift: drift)
        // The tone sits at 2 ± 1, so only inserted silence can be 0.
        XCTAssertFalse(output.contains(0), "gap")
        var jump: Float = 0
        for index in 1..<output.count { jump = max(jump, abs(output[index] - output[index - 1])) }
        XCTAssertLessThan(jump, 0.07, "click")
        XCTAssertLessThan(fills.suffix(1000).max()!, 3840 * 2, "the delay grows")
    }

    func testWaitsForItsReserveThenPlaysFromTheFirstSample() {
        var buffer = JitterBuffer(target: 1000)
        var output = [Float](repeating: 9, count: 100)
        buffer.write([Float](repeating: 1, count: 999))
        output.withUnsafeMutableBufferPointer { buffer.read(into: $0) }
        XCTAssertEqual(output, [Float](repeating: 0, count: 100))
        buffer.write([1])
        output.withUnsafeMutableBufferPointer { buffer.read(into: $0) }
        XCTAssertEqual(output, [Float](repeating: 1, count: 100))
    }

    /// A 250 ms hiccup that delivers everything late, then 6 seconds of normal delivery.
    func testCatchesUpSoonAfterAHiccup() {
        var buffer = JitterBuffer(target: 3840)
        var callback = [Float](repeating: 0, count: 480)
        buffer.write([Float](repeating: 1, count: 3840 + 12_000))
        XCTAssertEqual(buffer.fill, 15_840, "nothing may be thrown away")
        for _ in 0..<600 {
            callback.withUnsafeMutableBufferPointer { buffer.read(into: $0) }
            XCTAssertFalse(callback.contains(0), "gap")
            buffer.write([Float](repeating: 1, count: 480))
        }
        XCTAssertLessThan(buffer.fill, 6000)
    }

    /// The output takes three seconds to open: the last half second before it is kept.
    func testKeepsTheNewestAudioWhileTheOutputOpens() {
        var buffer = JitterBuffer(target: 3840)
        for index in 0..<300 { buffer.write([Float](repeating: Float(index + 1), count: 480)) }
        XCTAssertEqual(buffer.fill, 24_576)
        var callback = [Float](repeating: 0, count: 480)
        callback.withUnsafeMutableBufferPointer { buffer.read(into: $0) }
        XCTAssertEqual(callback[0], 249)
    }

    func testSkipsAheadAfterANetworkStall() {
        var buffer = JitterBuffer(target: 1000)
        var callback = [Float](repeating: 0, count: 10)
        buffer.write([Float](repeating: 1, count: 1000))
        callback.withUnsafeMutableBufferPointer { buffer.read(into: $0) }
        for _ in 0..<50 { buffer.write([Float](repeating: 1, count: 480)) }
        XCTAssertLessThanOrEqual(buffer.fill, 6400)
    }
}
