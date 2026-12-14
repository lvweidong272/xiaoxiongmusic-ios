import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class WaveformTests: XCTestCase {
    func testUnevenBinsAndChunkBoundariesIncludeLastFrame() {
        // Seven frames divide into [0...2], [3...4], [5...6].
        let samples: [Float] = [0, 0, 0, -0.5, -0.5, 1, 1]
        var envelope = WaveformEnvelope(frameCount: samples.count, maxBins: 3)
        for range in [0..<2, 2..<4, 4..<6, 6..<7] {
            samples[range].withUnsafeBufferPointer {
                envelope.append($0, startingAt: range.lowerBound)
            }
        }
        XCTAssertEqual(envelope.normalized(), [0, 0.5, 1])
    }

    func testOutOfPhaseStereoPreservesEnergy() {
        var envelope = WaveformEnvelope(frameCount: 4, maxBins: 2)
        let left: [Float] = [1, 1, 0.25, 0.25]
        let right = left.map { -$0 }
        for channel in [left, right] {
            channel.withUnsafeBufferPointer { envelope.append($0, startingAt: 0) }
        }
        XCTAssertEqual(envelope.normalized(), [1, 0.25])
    }

    func testShortSilenceAndInvalidFramesStayFinite() {
        var envelope = WaveformEnvelope(frameCount: 3)
        let silence: [Float] = [0, .nan, .infinity, 1]
        silence.withUnsafeBufferPointer { envelope.append($0, startingAt: 0) }
        XCTAssertEqual(envelope.normalized(), [0, 0, 0])
        XCTAssertTrue(WaveformEnvelope(frameCount: 0).normalized().isEmpty)
        XCTAssertTrue(WaveformEnvelope(frameCount: Int.max).normalized().isEmpty)
    }

    func testSamePeakWithDifferentEnergyIsDistinguishable() {
        var envelope = WaveformEnvelope(frameCount: 8, maxBins: 2)
        let samples: [Float] = [1, 0, 0, 0, 1, 1, 1, 1]
        samples.withUnsafeBufferPointer { envelope.append($0, startingAt: 0) }
        XCTAssertEqual(envelope.normalized(), [0.625, 1])
    }
}
