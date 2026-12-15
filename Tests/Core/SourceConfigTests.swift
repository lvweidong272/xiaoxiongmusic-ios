import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class SourceConfigTests: XCTestCase {
    private let input = """
    /**
     * @name 七路示例
     * @version 1.2
     */
    {"lines":[{"id":"kw","name":"测试一","levels":["standard","exhigh","unknown"]},
        {"id":"kg"},{"id":"wy"},{"id":"tx"},{"id":"qs"},{"id":"bili","enabled":true},{"id":"mg"},
        {"id":"kw","name":"duplicate"},{"id":"unknown"}]}
    """
    func testImportsOnlySupportedLinesAndKeepsOptionalLinesOff() throws {
        let settings = try SourceConfig().importing("\u{feff}" + input, from: nil, keepSwitches: false)
        XCTAssertEqual(settings.title, "七路示例")
        XCTAssertEqual(settings.version, "1.2")
        XCTAssertEqual(settings.lines.count, 7)
        XCTAssertEqual(settings.active.map(\.id), ["kw", "kg", "wy", "tx", "qs"])
        XCTAssertEqual(settings.lines.first?.levels, ["standard", "exhigh"])
        XCTAssertEqual(settings.quality, .auto)
        XCTAssertTrue(settings.preload)
        XCTAssertEqual(settings.cacheMB, 512)
    }

    func testRefreshKeepsSettingsAndLocalSwitches() throws {
        var initial = SourceConfig()
        initial.lines[1].enabled = false
        initial.lines[5].enabled = true
        initial.quality = .lossless
        initial.preload = false
        let link = "https://example.com/source.json"
        let update = try initial.importing(input, from: link, keepSwitches: true)
        XCTAssertEqual(update.active.map(\.id), ["kw", "wy", "tx", "qs", "bili"])
        XCTAssertFalse(update.preload)
        XCTAssertEqual(update.quality, .lossless)
        XCTAssertEqual(update.subscription, link)
        XCTAssertNotNil(update.lastCheck)
        XCTAssertEqual(try JSONDecoder().decode(SourceConfig.self, from: JSONEncoder().encode(update)), update)
    }

    func testRejectsMalformedOrUnknownSources() {
        for text in ["", "[]", "let lx = 1", "{}", #"{"lines":[]}"#,
                     #"{"lines":[{"id":"other"}]}"#, String(repeating: "1", count: 1_048_577)] {
            XCTAssertThrowsError(try SourceConfig().importing(text, from: nil, keepSwitches: false))
        }
    }

    func testQualityOrderAndWeakNetwork() {
        let offered = ["hires", "lossless", "exhigh", "standard"]
        XCTAssertEqual(SoundQuality.auto.levels(constrained: false, supported: offered), [.exhigh, .standard])
        XCTAssertEqual(SoundQuality.auto.levels(constrained: true, supported: offered), [.standard])
        XCTAssertEqual(SoundQuality.hires.levels(constrained: true, supported: offered), [.hires, .lossless, .exhigh, .standard])
        XCTAssertEqual(SoundQuality.lossless.levels(constrained: false, supported: ["exhigh", "standard"]), [.exhigh, .standard])
        XCTAssertEqual(SoundQuality.exhigh.lx, "320k")
        XCTAssertEqual(SoundQuality.standard.lx, "128k")
    }

    func testDoesNotSubstituteAnotherSingerOrRecording() {
        let song = Track(title: "Night Fall", artist: "小熊", album: "", filename: "song", duration: 200)
        var candidate = song
        candidate.title = "night-fall"
        candidate.duration = 202
        XCTAssertTrue(SongMatch.sameRecording(song, candidate))
        candidate.duration = 205
        XCTAssertFalse(SongMatch.sameRecording(song, candidate))
        candidate.duration = 200
        candidate.artist = "未知歌手"
        XCTAssertFalse(SongMatch.sameRecording(song, candidate))
        candidate.artist = song.artist
        candidate.title += " (Live)"
        XCTAssertFalse(SongMatch.sameRecording(song, candidate))
    }

    func testGuestOrderAndWidthMayDifferButNoGuestCanBeDropped() {
        let original = Track(title: "音乐 A", artist: "甲 / 乙", album: "", filename: "", duration: 189)
        var version = original
        version.artist = "乙、甲"
        version.title = "音乐Ａ"
        XCTAssertTrue(SongMatch.sameRecording(original, version))
        version.artist = "甲"
        XCTAssertFalse(SongMatch.sameRecording(original, version))
    }

    func testCatalogCreditsAndQueriesKeepEditionGuestsAndDuration() {
        let original = Track(title: "春风（完整版）（feat. 乙）", artist: "甲", album: "", filename: "", duration: 180)
        XCTAssertEqual(SongMatch.queries(for: original), ["春风 甲 乙", "春风 甲"])
        for performers in ["甲 Feat.乙", "乙／甲", "乙、甲", "甲 & 乙", "甲，乙", "乙,甲", "甲 feat. 乙", "甲（ft. 乙）"] {
            let other = Track(title: "春风", artist: performers, album: "", filename: "", duration: 181)
            XCTAssertTrue(SongMatch.sameRecording(original, other), performers)
        }
        var version = original
        version.title = "春风 (Live)"
        version.artist = "乙/甲"
        XCTAssertFalse(SongMatch.sameRecording(original, version))
        var live = original
        live.title = "春风（现场版） (feat. 乙)"
        XCTAssertTrue(SongMatch.sameRecording(live, version))
        version.artist = "甲"
        XCTAssertFalse(SongMatch.sameRecording(live, version))
        version = original
        version.duration = 186
        XCTAssertFalse(SongMatch.sameRecording(original, version))
        version.duration = 0
        XCTAssertTrue(SongMatch.queries(for: version).isEmpty)
        XCTAssertFalse(SongMatch.sameRecording(original, version))
        version = original
        version.title = "春风（伴奏）(feat. 乙)"
        XCTAssertFalse(SongMatch.sameRecording(original, version))
    }

    func testGuideOnlyForEnabledCatalogWithoutPlaybackRoute() {
        for source in ["qs", "kg", "kw", "tx"] {
            var settings = SourceConfig()
            let song = OnlineSong(source: source, songID: "42")
            XCTAssertTrue(settings.catalogGuidance(for: song, scripts: [])?.contains("我的 → 音源与播放") == true)
            XCTAssertNil(settings.catalogGuidance(for: song, scripts: [source]))
            settings.audioEndpoint = "https://example.org/authorized"
            XCTAssertNil(settings.catalogGuidance(for: song, scripts: []))
            settings.audioEndpoint = nil
            settings.lines.removeAll { $0.id == source }
            XCTAssertNil(settings.catalogGuidance(for: song, scripts: []))
        }
        XCTAssertNil(SourceConfig().catalogGuidance(for: OnlineSong(source: "wy", songID: "42"), scripts: []))
    }
}
