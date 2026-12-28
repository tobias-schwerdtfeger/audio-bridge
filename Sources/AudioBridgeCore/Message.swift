import Foundation

/// The audio format on the wire: mono 32-bit float samples in the byte order of every Mac.
public let bridgeSampleRate = 48_000.0

/// One message between the Macs: a type byte, the payload length as four big-endian bytes, the payload.
enum Message: Equatable {
    /// The Mac that uses the microphone asks for audio, or has no more use for it.
    case start
    case stop
    /// The Mac with the microphone introduces itself by its local network name, and the name people know it by.
    /// The other one answers with its own names, which accepts the connection.
    case hello(hostName: String, computerName: String)
    case audio([Float])
    /// Confirms audio: all samples of this connection so far, and how many of them wait to be played.
    case received(samples: Int, waiting: Int)
    /// The microphone could not be opened, or the connection is not wanted, with the reason to show.
    case failed(String)
    /// Both sides send this regularly, so each notices when the other is gone.
    case ping

    private static let headerSize = 5
    private static let largestPayload = 1 << 20

    var encoded: Data {
        let (type, payload): (UInt8, Data) = switch self {
        case .start: (1, Data())
        case .stop: (2, Data())
        case .hello(let hostName, let computerName): (3, Data("\(hostName)\n\(computerName)".utf8))
        case .audio(let samples): (4, samples.withUnsafeBytes { Data($0) })
        case .failed(let reason): (5, Data(reason.utf8))
        case .ping: (6, Data())
        case .received(let samples, let waiting):
            (7, [UInt64(samples), UInt64(waiting)].withUnsafeBytes { Data($0) })
        }
        var data = Data([type])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { data.append(contentsOf: $0) }
        return data + payload
    }

    struct Malformed: Error {}

    /// Takes the first complete message off the front of `buffer`, or returns nil when more bytes are needed.
    static func next(from buffer: inout Data) throws -> Message? {
        guard buffer.count >= headerSize else { return nil }
        let header = [UInt8](buffer.prefix(headerSize))
        let length = header[1...].reduce(0) { $0 << 8 | Int($1) }
        guard length <= largestPayload else { throw Malformed() }
        guard buffer.count >= headerSize + length else { return nil }
        let payload = Data(buffer.dropFirst(headerSize).prefix(length))
        buffer = Data(buffer.dropFirst(headerSize + length))

        switch header[0] {
        case 1: return .start
        case 2: return .stop
        case 3:
            let names = String(decoding: payload, as: UTF8.self).split(separator: "\n", maxSplits: 1).map(String.init)
            guard let hostName = names.first else { throw Malformed() }
            // Version 1.0 sent only the first name.
            return .hello(hostName: hostName, computerName: names.count > 1 ? names[1] : hostName.replacingOccurrences(of: ".local", with: ""))
        case 4:
            guard length % MemoryLayout<Float>.size == 0 else { throw Malformed() }
            var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            _ = samples.withUnsafeMutableBytes { payload.copyBytes(to: $0) }
            return .audio(samples)
        case 5: return .failed(String(decoding: payload, as: UTF8.self))
        case 6: return .ping
        case 7:
            guard length == 16 else { throw Malformed() }
            var counts: [UInt64] = [0, 0]
            _ = counts.withUnsafeMutableBytes { payload.copyBytes(to: $0) }
            guard let samples = Int(exactly: counts[0]), let waiting = Int(exactly: counts[1]) else { throw Malformed() }
            return .received(samples: samples, waiting: waiting)
        default: throw Malformed()
        }
    }
}
