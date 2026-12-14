import AVFoundation
import XCTest
@testable import BearMusic

final class PlaybackIntegrationTests: XCTestCase {
    func testCoverTapSwipeDirectionAndCancelledDrag() {
        func outcome(_ x: CGFloat, _ y: CGFloat, projected: CGSize? = nil) -> CoverTravel.Outcome {
            var travel = CoverTravel()
            let distance = CGSize(width: x, height: y)
            travel.record(distance)
            return travel.outcome(projected: projected ?? distance, side: 360)
        }
        XCTAssertEqual(outcome(1, 3), .lyrics)
        XCTAssertEqual(outcome(-90, 4), .lyrics)
        XCTAssertEqual(outcome(0, -100), .change(.next))
        XCTAssertEqual(outcome(0, 100), .change(.previous))
        XCTAssertEqual(outcome(0, 28, projected: CGSize(width: 2, height: 185)), .change(.previous))
        XCTAssertEqual(outcome(90, 95), .ignore)
        XCTAssertEqual(outcome(92, 0), .ignore)
        var cancelled = CoverTravel()
        cancelled.record(CGSize(width: 1, height: 94))
        cancelled.record(.zero)
        XCTAssertEqual(cancelled.outcome(projected: .zero, side: 360), .ignore)
    }

    @MainActor
    func testOnlyAnActiveFailedFileInvokesRecovery() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        let track = Track(title: "Absent", artist: "", album: "", filename: "absent", duration: 180)
        let engine = PlayerEngine()
        defer { engine.stop() }
        var failures = [UUID]()
        engine.onFileFailure = { item, source, time in
            failures.append(item.id)
            XCTAssertEqual(url, source)
            XCTAssertEqual(time, 21, accuracy: 0.01)
        }
        engine.play(track, url: url, autoplay: false)
        try await waitForOpen(engine)
        XCTAssertNotNil(engine.errorMessage)
        XCTAssertTrue(failures.isEmpty)
        engine.play(track, url: url, startAt: 21)
        let deadline = ContinuousClock.now + .seconds(5)
        while failures.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(failures, [track.id])
    }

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

    @MainActor
    func testPausedStreamCanAcceptLocalWaveformAndMetadataWithoutConnecting() async throws {
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/song.caf"))
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        try writeFixture(at: copy)
        let track = Track(title: "Stream", artist: "", album: "", filename: copy.lastPathComponent, duration: 0)
        let other = Track(title: "Other", artist: "", album: "", filename: "other.caf", duration: 8)
        let engine = PlayerEngine()
        defer {
            engine.stop()
            engine.removeWaveformCache(for: track)
            try? FileManager.default.removeItem(at: copy)
        }
        var transitions = [Bool]()
        engine.onPlaybackChange = { transitions.append($0) }
        engine.play(track, url: remote, startAt: 0.5, autoplay: false)
        engine.seek(to: 1.25)
        engine.supplyWaveform(for: other, url: copy)
        engine.supplyWaveform(for: track, url: remote)
        engine.refreshMetadata(other)
        XCTAssertEqual(engine.current, track)
        XCTAssertTrue(engine.waveform.isEmpty)
        var enriched = track
        enriched.artist = "歌手"
        enriched.duration = 2
        engine.refreshMetadata(enriched)
        engine.supplyWaveform(for: track, url: copy)
        try await waitForOpen(engine)
        XCTAssertEqual(engine.current, enriched)
        XCTAssertEqual(engine.duration, 2)
        XCTAssertEqual(engine.elapsed, 1.25)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.wantsPlayback)
        XCTAssertFalse(engine.isLoading)
        XCTAssertNil(engine.errorMessage)
        XCTAssertEqual(engine.waveform.count, WaveformEnvelope.resolution, engine.waveformError ?? "Waveform pending")
        XCTAssertTrue(transitions.isEmpty)

        // Replace the selection before the pending decode can publish a result.
        engine.supplyWaveform(for: track, url: copy)
        engine.play(other, url: remote, startAt: 3, autoplay: false)
        engine.refreshMetadata(enriched)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(engine.current, other)
        XCTAssertEqual(engine.elapsed, 3)
        XCTAssertEqual(engine.duration, 8)
        XCTAssertTrue(engine.waveform.isEmpty)
        XCTAssertNil(engine.waveformError)
    }

    @MainActor
    func testInsecureURLDoesNotStartPlaybackOrNetworkRetries() throws {
        let engine = PlayerEngine()
        defer { engine.stop() }
        let url = try XCTUnwrap(URL(string: "http://example.invalid/music.mp3"))
        let track = Track(title: "Test", artist: "", album: "", filename: "music.mp3", duration: 0)
        engine.onStreamFailure = { _, _, _ in XCTFail("Invalid URLs must not enter network recovery") }
        engine.play(track, url: url)
        XCTAssertNotNil(engine.errorMessage)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.wantsPlayback)
        XCTAssertFalse(engine.isLoading)
        engine.resume()
        XCTAssertNotNil(engine.errorMessage)
        XCTAssertFalse(engine.wantsPlayback)
    }
}
