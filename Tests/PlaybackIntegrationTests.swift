import AVFoundation
import XCTest
@testable import BearMusic

final class PlaybackIntegrationTests: XCTestCase {
    private func writeFixture(at url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for frame in 0..<Int(buffer.frameLength) {
            channel[frame] = frame < 16_000 ? 0 : (frame.isMultiple(of: 2) ? 0.25 : -0.25)
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    @MainActor
    private func waitForOpen(_ engine: PlayerEngine) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while (engine.isLoading || engine.waveform.isEmpty) && engine.errorMessage == nil
                && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testPCMDecodingAndCorruptCacheRecovery() async throws {
        let id = UUID()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("fixture.caf")
        try writeFixture(at: url)
        let cache = folder.appendingPathComponent("cache", isDirectory: true)
        let store = WaveformStore(directory: cache)
        let samples = try await store.samples(for: id, at: url)
        XCTAssertEqual(samples.count, WaveformEnvelope.resolution)
        XCTAssertTrue(samples.prefix(samples.count / 2).allSatisfy { $0 == 0 })
        XCTAssertTrue(samples.suffix(samples.count / 2).allSatisfy { abs($0 - 1) < 0.001 })

        let entries = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        let cached = try await store.samples(for: id, at: url)
        XCTAssertEqual(cached, samples)
        try Data([1, 2, 3]).write(to: entry)
        let repaired = try await store.samples(for: id, at: url)
        XCTAssertEqual(repaired, samples)
        XCTAssertGreaterThan(try Data(contentsOf: entry).count, 3)
        await store.remove(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: entry.path))
    }

    @MainActor
    func testReplacePauseAndSeekWhileOpening() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(at: url)
        let missing = Track(title: "Missing", artist: "", album: "", filename: "absent", duration: 0)
        let track = Track(title: "Test", artist: "", album: "", filename: url.lastPathComponent, duration: 2)
        let engine = PlayerEngine()
        defer {
            engine.stop()
            engine.removeWaveformCache(for: track)
        }
        var transitions = [Bool]()
        engine.onPlaybackChange = { transitions.append($0) }
        engine.play(missing, url: url.appendingPathExtension("absent"))
        engine.preload(track, url: url)
        // These calls share one turn of the main actor. No test audio is emitted.
        engine.play(track, url: url)
        engine.pause()
        engine.seek(to: 1.25)
        try await waitForOpen(engine)
        XCTAssertEqual(engine.current, track)
        XCTAssertFalse(engine.isLoading)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertNil(engine.errorMessage)
        XCTAssertTrue(transitions.isEmpty)
        XCTAssertEqual(engine.waveform.count, WaveformEnvelope.resolution, engine.waveformError ?? "Waveform pending")
        XCTAssertEqual(engine.elapsed, 1.25, accuracy: 0.001)
        XCTAssertEqual(engine.duration, 2, accuracy: 0.001)
        engine.seek(to: 99)
        XCTAssertEqual(engine.elapsed, engine.duration)
        engine.seek(to: -1)
        XCTAssertEqual(engine.elapsed, 0)
        engine.stop()
        XCTAssertNil(engine.current)
        XCTAssertTrue(engine.waveform.isEmpty)
    }

    @MainActor
    func testRetryRecoversBothAudioAndWaveform() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        let track = Track(title: "Retry", artist: "", album: "", filename: url.lastPathComponent, duration: 2)
        let engine = PlayerEngine()
        defer {
            engine.stop()
            engine.removeWaveformCache(for: track)
            try? FileManager.default.removeItem(at: url)
        }
        engine.play(track, url: url, autoplay: false)
        try await waitForOpen(engine)
        XCTAssertNotNil(engine.errorMessage)
        XCTAssertFalse(engine.isLoading)
        XCTAssertTrue(engine.waveform.isEmpty)

        try writeFixture(at: url)
        engine.resume()
        engine.pause()
        try await waitForOpen(engine)
        XCTAssertNil(engine.errorMessage)
        XCTAssertFalse(engine.isLoading)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.waveform.count, WaveformEnvelope.resolution, engine.waveformError ?? "Waveform pending")
    }
}
