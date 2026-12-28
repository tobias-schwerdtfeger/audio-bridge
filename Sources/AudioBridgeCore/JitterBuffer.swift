/// Evens out the arrival of audio from the network, and the difference between two audio clocks.
///
/// The Macs' clocks differ by a few samples per second. Played one to one, the buffer would slowly run
/// empty or full and click. Instead it is read very slightly faster or slower (at most 0.5 %, far
/// below what is audible in speech) so that it stays near `target`. After a network hiccup the late audio
/// is played up to 5 % faster, so that no word is lost and the delay is gone after a few seconds.
struct JitterBuffer {
    let target: Int
    private let limit: Int
    private var samples: [Float]
    private var writeIndex = 0
    private var stored = 0
    /// How far the next output sample lies between the first two stored samples, from 0 to 1.
    private var fraction = 0.0
    private var averageFill: Double
    private var isPlaying = false

    private static let driftCorrection = 0.005
    private static let catchUpCorrection = 0.05

    /// `target` is both the delay before playback starts and the reserve against late packets.
    init(target: Int) {
        self.target = target
        limit = target * 8
        samples = [Float](repeating: 0, count: limit)
        averageFill = Double(target)
    }

    var fill: Int { stored }

    /// `error` is the distance from the target, as a share of the target.
    private static func correction(for error: Double) -> Double {
        if error <= 0.5 { return max(error * 2, -1) * driftCorrection }
        return driftCorrection + min(error - 0.5, 1) * (catchUpCorrection - driftCorrection)
    }

    mutating func write(_ new: [Float]) {
        for sample in new.suffix(limit) {
            samples[writeIndex] = sample
            writeIndex = (writeIndex + 1) % limit
        }
        stored += min(new.count, limit)
        let most = limit * 4 / 5
        if !isPlaying {
            // The output is not ready yet: keep the newest half second for it.
            stored = min(stored, most)
        } else if stored > most {
            // After a network stall everything arrives at once. Skip ahead instead of staying late.
            stored = target
            averageFill = Double(target)
        }
    }

    /// Fills `output`, with silence where there is no audio. Allocates nothing: it runs on the audio thread.
    mutating func read(into output: UnsafeMutableBufferPointer<Float>) {
        if !isPlaying, stored >= target {
            isPlaying = true
            averageFill = Double(stored)
        }
        guard isPlaying else { return output.update(repeating: 0) }

        averageFill += (Double(stored) - averageFill) * 0.02
        let error = (averageFill - Double(target)) / Double(target)
        let step = 1 + Self.correction(for: error)

        for index in output.indices {
            guard stored >= 2 else {
                // Ran dry: build up the reserve again before playing on.
                isPlaying = false
                output[index...].update(repeating: 0)
                return
            }
            let first = (writeIndex - stored + limit) % limit
            let a = samples[first], b = samples[(first + 1) % limit]
            output[index] = a + (b - a) * Float(fraction)
            fraction += step
            let whole = Int(fraction)
            fraction -= Double(whole)
            stored = max(0, stored - whole)
        }
    }
}
