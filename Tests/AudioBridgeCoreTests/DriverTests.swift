import AudioBridgeDriver
import CoreAudio
import CryptoKit
import XCTest
@testable import AudioBridgeCore

/// Runs the driver inside the test, through the same interface that Core Audio uses.
final class DriverTests: XCTestCase {
    private typealias Driver = AudioServerPlugInDriverRef
    private let device: AudioObjectID = 2

    private func makeDriver() throws -> Driver {
        let type = CFUUIDCreateFromString(nil, "443ABAB8-E7B3-491A-B985-BEB9187030DB" as CFString)
        let driver = try XCTUnwrap(AudioBridgeDriverCreate(nil, type)).assumingMemoryBound(to: UnsafeMutablePointer<AudioServerPlugInDriverInterface>.self)
        return Driver(OpaquePointer(driver))
    }

    private func set(_ data: Data, on driver: Driver) -> OSStatus {
        var address = propertyAddress(AudioObjectPropertySelector(kAudioBridgePropertyAudio))
        let value = data as CFData
        return withExtendedLifetime(value) {
            var pointer = Unmanaged.passUnretained(value).toOpaque()
            return driver.pointee!.pointee.SetPropertyData(driver, device, 0, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: pointer)), &pointer)
        }
    }

    private func read(_ count: Int, at sample: Double, from driver: Driver) -> [Float] {
        var cycle = AudioServerPlugInIOCycleInfo()
        cycle.mInputTime.mSampleTime = sample
        var output = [Float](repeating: 9, count: count)
        _ = driver.pointee!.pointee.DoIOOperation(driver, device, 3, 0, AudioServerPlugInIOOperation.readInput.rawValue, UInt32(count), &cycle, &output, nil)
        return output
    }

    func testEveryAnnouncedPropertyHasItsAnnouncedSize() throws {
        let driver = try makeDriver(), interface = driver.pointee!.pointee
        let wanted: [(AudioObjectID, [AudioObjectPropertySelector])] = [
            (1, [kAudioObjectPropertyClass, kAudioPlugInPropertyDeviceList, kAudioPlugInPropertyResourceBundle, kAudioObjectPropertyManufacturer]),
            (2, [kAudioObjectPropertyClass, kAudioObjectPropertyName, kAudioDevicePropertyDeviceUID, kAudioDevicePropertyStreams,
                 kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyAvailableNominalSampleRates, kAudioDevicePropertyTransportType,
                 kAudioDevicePropertyPreferredChannelsForStereo, kAudioDevicePropertyPreferredChannelLayout,
                 kAudioObjectPropertyControlList, kAudioObjectPropertyCustomPropertyInfoList, kAudioDevicePropertyZeroTimeStampPeriod]),
            (3, [kAudioObjectPropertyClass, kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyAvailablePhysicalFormats, kAudioStreamPropertyDirection]),
        ]
        for (object, selectors) in wanted {
            for selector in selectors {
                var address = propertyAddress(selector), size: UInt32 = 0, written: UInt32 = 0
                XCTAssertTrue(interface.HasProperty(driver, object, 0, &address).boolValue, "\(object) \(selector)")
                XCTAssertEqual(interface.GetPropertyDataSize(driver, object, 0, &address, 0, nil, &size), noErr)
                var bytes = [UInt8](repeating: 0, count: 256)
                XCTAssertEqual(interface.GetPropertyData(driver, object, 0, &address, 0, nil, size, &written, &bytes), noErr)
                XCTAssertEqual(size, written)
            }
        }
        var output = propertyAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput), size: UInt32 = 9
        XCTAssertEqual(interface.GetPropertyDataSize(driver, device, 0, &output, 0, nil, &size), noErr)
        XCTAssertEqual(size, 0, "nothing can be played into the microphone")
    }

    /// The app offers an update only for a higher version. After a change to the driver, raise CFBundleVersion in
    /// Resources/Driver-Info.plist and enter both values here.
    func testChangedDriverHasANewVersion() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let code = try Data(contentsOf: root.appendingPathComponent("Sources/AudioBridgeDriver/Driver.c"))
            + Data(contentsOf: root.appendingPathComponent("Sources/AudioBridgeDriver/include/AudioBridgeDriver.h"))
        let info = NSDictionary(contentsOf: root.appendingPathComponent("Resources/Driver-Info.plist"))
        XCTAssertEqual(info?["CFBundleVersion"] as? String, "1")
        XCTAssertEqual(SHA256.hash(data: code).map { String(format: "%02x", $0) }.joined(), "92b75a5169d1d4c14ca5a374c6730bbc6c744d42640a62f9aed0ab1e928eddc1")
    }

    func testRejectsMalformedAudio() throws {
        let driver = try makeDriver()
        XCTAssertNotEqual(set(Data([1, 2, 3]), on: driver), noErr)
        XCTAssertNotEqual(set(Data(count: 17), on: driver), noErr)
        XCTAssertNotEqual(set(Data(count: 16 + 4 * 70_000), on: driver), noErr)
    }

    /// The whole way from received audio to a reading app, in real time and with the timing Core Audio promises.
    func testPassesAudioOnWithoutGapsAndForgetsOldAudio() throws {
        let driver = try makeDriver(), interface = driver.pointee!.pointee
        XCTAssertEqual(interface.StartIO(driver, device, 0), noErr)
        defer { _ = interface.StopIO(driver, device, 0) }
        let feed = MicrophoneFeed(deliver: { try check(self.set($0, on: driver), "Passing audio") }, onFailure: { _, error in XCTFail("\(error)") })
        feed.add([Float](repeating: 0.5, count: 5760))

        var zeroSample = 0.0, zeroHost: UInt64 = 0, seed: UInt64 = 0
        XCTAssertEqual(interface.GetZeroTimeStamp(driver, device, 0, &zeroSample, &zeroHost, &seed), noErr)
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let ticks = 1e9 * Double(base.denom) / Double(base.numer) / 48000

        var heard: [Float] = []
        for block in 0..<150 {
            feed.add([Float](repeating: 0.5, count: 480))
            // Core Audio reads a block once it is complete and the safety offset has passed.
            let first = zeroSample + Double(block * 480)
            mach_wait_until(zeroHost + UInt64((first + 480 + Double(kAudioBridgeSafetyOffset) - zeroSample) * ticks))
            heard += read(480, at: first, from: driver)
        }
        let start = try XCTUnwrap(heard.firstIndex { $0 != 0 })
        XCTAssertLessThan(start, 4800)
        let gaps = heard[start...].filter { abs($0 - 0.5) > 0.001 }.count
        XCTAssertEqual(gaps, 0, "samples missing after the start")
        // One lap of the ring later, the same slots must not repeat what was said.
        XCTAssertEqual(read(480, at: zeroSample + Double(75 * 480 + 65536), from: driver).filter { $0 != 0 }.count, 0)
    }
}
