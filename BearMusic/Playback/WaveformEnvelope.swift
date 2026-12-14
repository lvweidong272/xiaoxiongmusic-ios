#if canImport(Accelerate)
import Accelerate
#endif

/// Summarizes each channel at the same frame offsets so opposite phases don't cancel.
struct WaveformEnvelope {
    static let resolution = 1_024

    private struct Bin {
        var peak: Float = 0
        var energy: Double = 0
        var sampleCount = 0

        var amplitude: Double {
            guard sampleCount > 0 else { return 0 }
            let rms = (energy / Double(sampleCount)).squareRoot()
            return 0.75 * rms + 0.25 * Double(peak)
        }
    }

    private let frameCount: Int
    private var bins: [Bin]

    init(frameCount: Int, maxBins: Int = WaveformEnvelope.resolution) {
        self.frameCount = frameCount
        let count = min(frameCount, maxBins, Self.resolution)
        // Reject impossible file lengths before computing frame * binCount.
        let valid = count > 0 && frameCount <= Int.max / count
        bins = Array(repeating: Bin(), count: valid ? count : 0)
    }

    mutating func append(_ samples: UnsafeBufferPointer<Float>, startingAt offset: Int) {
        guard !bins.isEmpty, offset >= 0, offset < frameCount,
              let base = samples.baseAddress else { return }
        let end = offset + min(samples.count, frameCount - offset)
        var frame = offset
        while frame < end {
            let index = frame * bins.count / frameCount
            // First frame belonging to the following bin, rounded up.
            let boundary = ((index + 1) * frameCount - 1) / bins.count + 1
            let count = min(boundary, end) - frame
            let (peak, energy) = Self.measure(base.advanced(by: frame - offset), count: count)
            bins[index].peak = max(bins[index].peak, peak)
            bins[index].energy += energy
            bins[index].sampleCount += count
            frame += count
        }
    }

    func normalized() -> [Float] {
        let values = bins.map(\.amplitude)
        guard let maximum = values.max(), maximum > 0 else {
            return Array(repeating: 0, count: values.count)
        }
        return values.map { Float($0 / maximum) }
    }

    private static func measure(_ samples: UnsafePointer<Float>, count: Int) -> (Float, Double) {
        #if canImport(Accelerate)
        var maxMagnitude: Float = 0
        var sumOfSquares: Float = 0
        vDSP_maxmgv(samples, 1, &maxMagnitude, vDSP_Length(count))
        vDSP_svesq(samples, 1, &sumOfSquares, vDSP_Length(count))
        if maxMagnitude.isFinite && sumOfSquares.isFinite {
            return (maxMagnitude, Double(sumOfSquares))
        }
        #endif
        // Keep nonfinite PCM samples from contaminating the rest of the track.
        var peak: Float = 0
        var energy: Double = 0
        for value in UnsafeBufferPointer(start: samples, count: count) where value.isFinite {
            peak = max(peak, abs(value))
            energy += Double(value) * Double(value)
        }
        return (peak, energy)
    }
}
