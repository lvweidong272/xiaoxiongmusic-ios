import AVFoundation
import XCTest
@testable import BearMusic

final class ImportIntegrationTests: XCTestCase {
    private func tempFolder() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path
    }

    func testSourceFileQueueRetainsActiveAndQueuedFilesInOrder() async throws {
        var queue = SourceFileQueue()
        let files = try (0...8).map { try XCTUnwrap(URL(string: "file:///tmp/\($0).js")) }
        XCTAssertTrue(queue.enqueue(files[0]))
        XCTAssertTrue(queue.begin(files[0]))
        XCTAssertNil(queue.next)
        XCTAssertFalse(queue.begin(files[0]))
        XCTAssertTrue(queue.enqueue(try XCTUnwrap(URL(string: "file:///tmp/sub/../0.js"))))
        for file in files[1...7] {
            XCTAssertTrue(queue.enqueue(file))
            XCTAssertTrue(queue.enqueue(file))
        }
        XCTAssertFalse(queue.enqueue(files[8]))
        XCTAssertEqual(queue.active, files[0])
        queue.finish()
        for file in files[1...7] {
            XCTAssertEqual(queue.next, file)
            XCTAssertTrue(queue.begin(file))
            queue.finish()
        }
        XCTAssertNil(queue.next)
        XCTAssertTrue(queue.enqueue(files[0]))
        XCTAssertEqual(queue.next, files[0])
    }

    func testCoordinatedSourceReadRejectsNonUTF8AndOversizedFiles() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("音源.js")
        let script = "// 预览\n/* @name 测试 */"
        try Data(script.utf8).write(to: file)
        let read = try await SourceImport.read(file)
        XCTAssertEqual(read, script)
        try Data([0xff, 0xfe, 0x41]).write(to: file)
        do { _ = try await SourceImport.read(file); XCTFail("Accepted non-UTF-8") }
        catch SourceImport.Failure.encoding {}
        try Data(repeating: 65, count: 1_048_576).write(to: file)
        let exact = try await SourceImport.read(file)
        XCTAssertEqual(exact.utf8.count, 1_048_576)
        try Data(repeating: 65, count: 1_048_577).write(to: file)
        do { _ = try await SourceImport.read(file); XCTFail("Accepted oversized source") }
        catch SourceConfig.Issue.tooLarge {}
    }

    func testRemoteTrackWithNoDirectoryCanReceiveLocalLyricsAndCover() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var song = Track(title: "新歌", artist: "歌手", album: "", filename: "", duration: 60)
        song.online = OnlineSong(source: "wy", songID: "99")
        let importer = AudioImporter(root: root)
        let text = root.appendingPathComponent("local.lrc")
        try "[00:01.00]本机歌词".write(to: text, atomically: true, encoding: .utf8)
        let result = await importer.read([text], existing: [song], lyricsFor: song)
        XCTAssertTrue(result.lyrics.contains(song.id))
        let image = try XCTUnwrap(Bundle.main.url(forResource: "Starlight", withExtension: "jpg"))
        try await importer.importCover(image, for: song)
        let saved = LibraryFiles.artworkURL(for: song, at: root)
        let before = try Data(contentsOf: saved)
        XCTAssertGreaterThan(before.count, 1_000)
        do {
            try await importer.importCover(text, for: song)
            XCTFail("Invalid artwork replaced a valid cover")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: saved), before)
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
