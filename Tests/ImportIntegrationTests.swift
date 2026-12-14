import AVFoundation
import XCTest
@testable import BearMusic

final class ImportIntegrationTests: XCTestCase {
    private func tempFolder() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path
    }

    func testBundledSampleAndLyricsTimeline() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let track = try XCTUnwrap(SampleSong.install(root: root))
        let audio = LibraryFiles.audioURL(for: track, at: root)
        let player = try AVAudioPlayer(contentsOf: audio)
        XCTAssertEqual(player.duration, track.duration, accuracy: 0.12)
        XCTAssertEqual(player.numberOfChannels, 2)
        let source = try String(contentsOf: LibraryFiles.lyricsURL(for: track, at: root), encoding: .utf8)
        let lyrics = Lyrics(source)
        XCTAssertEqual(lyrics.lines.count, 12)
        XCTAssertEqual(lyrics.index(at: 16), 4)
        XCTAssertEqual(lyrics.index(at: track.duration), 11)
        XCTAssertTrue(FileManager.default.fileExists(atPath: LibraryFiles.artworkURL(for: track, at: root).path))
        let waveform = try await WaveformStore(directory: root).samples(for: track.id, at: audio)
        XCTAssertEqual(waveform.count, 1024)
        XCTAssertGreaterThan(waveform.max() ?? 0, 0.95)
        XCTAssertLessThan(waveform.last ?? 1, 0.1)
    }

    func testMixedImportMatchesLyricsAndPreservesOriginals() async throws {
        let directory = try tempFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("library")
        let source = try XCTUnwrap(Bundle.main.url(forResource: "Starlight", withExtension: "m4a"))
        let audio = directory.appendingPathComponent("test.m4a")
        let lrc = directory.appendingPathComponent("test.LRC")
        try FileManager.default.copyItem(at: source, to: audio)
        try "[00:01.00]第一行".write(to: lrc, atomically: true, encoding: .utf16)

        let importer = AudioImporter(root: root)
        let result = await importer.read([lrc, audio], existing: [], lyricsFor: nil)
        XCTAssertEqual(result.issues, [])
        let track = try XCTUnwrap(result.imported.first)
        XCTAssertTrue(result.lyrics.contains(track.id))
        XCTAssertEqual(track.duration, 48, accuracy: 0.12)
        let storedLyrics = LibraryFiles.lyricsURL(for: track, at: root)
        XCTAssertEqual(try String(contentsOf: storedLyrics, encoding: .utf8), "[00:01.00]第一行")
        let duplicate = await importer.read([audio], existing: [track], lyricsFor: nil)
        XCTAssertTrue(duplicate.imported.isEmpty)
        XCTAssertEqual(duplicate.issues.count, 1)
        try "无时间标签".write(to: lrc, atomically: true, encoding: .utf8)
        let invalid = await importer.read([lrc], existing: [track], lyricsFor: track)
        XCTAssertEqual(invalid.issues.count, 1)
        XCTAssertEqual(try String(contentsOf: storedLyrics, encoding: .utf8), "[00:01.00]第一行")
        try FileManager.default.removeItem(at: LibraryFiles.folder(for: track.id, at: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lrc.path))
    }
}
