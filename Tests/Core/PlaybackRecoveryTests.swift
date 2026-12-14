import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class PlaybackRecoveryTests: XCTestCase {
    private func track(_ name: String, local: Bool = false) -> Track {
        var item = Track(title: name, artist: "声", album: "", filename: "a.m4a", duration: 180)
        if !local { item.online = OnlineSong(source: "kw", songID: name) }
        return item
    }

    func testFailedDecoderDoesNotLoopInSingleOrShuffle() throws {
        for mode in PlayMode.allCases {
            var library = MusicLibrary()
            let songs = [track("A"), track("B", local: true), track("C")]
            library.add(songs)
            library.setMode(mode)
            var chain = PlaybackRecovery()
            for index in 0..<songs.count {
                let current = try XCTUnwrap(library.current)
                let next = chain.next(after: current, error: "failed", in: library, station: nil, available: nil)
                XCTAssertEqual(chain.failedTracks.count, index + 1)
                if index == songs.count - 1 { XCTAssertNil(next) }
                else { library.select(try XCTUnwrap(next)) }
            }
            XCTAssertEqual(chain.firstFailedTitle, "A")
            XCTAssertEqual(library.queue.mode, mode)
        }
    }

    func testAvoidBlockedURLsAcrossProvidersAndResetForNextSong() throws {
        var recovery = PlaybackRecovery()
        let url = try XCTUnwrap(URL(string: "https://example.org/media.mp3"))
        XCTAssertTrue(recovery.reject(url: url, source: "wy"))
        XCTAssertFalse(recovery.reject(url: url, source: "kg"))
        XCTAssertTrue(recovery.reject(url: URL(fileURLWithPath: "/audio"), source: "kw"))
        XCTAssertEqual(recovery.failedSources, ["wy"])
        var library = MusicLibrary()
        let songs = [track("a"), track("b")]
        library.add(songs)
        XCTAssertNotNil(recovery.next(after: songs[0], error: "", in: library, station: nil, available: nil))
        XCTAssertTrue(recovery.failedURLs.isEmpty)
        XCTAssertTrue(recovery.failedSources.isEmpty)
    }

    func testOfflineRecoverySkipsDislikedAndUnavailableTracks() {
        let songs = [track("a"), track("b"), track("c"), track("d", local: true)]
        var library = MusicLibrary()
        library.add(songs)
        library.toggleDislike(songs[1])
        var chain = PlaybackRecovery()
        XCTAssertEqual(chain.next(after: songs[0], error: "", in: library, station: .personal,
                                  available: [songs[1].id])?.id, songs[3].id)
        library.select(songs[3])
        XCTAssertNil(chain.next(after: songs[3], error: "", in: library, station: .personal,
                                available: [songs[1].id]))
    }

    func testLargeQueueStopsAfterBoundedAttempts() throws {
        var library = MusicLibrary()
        library.add((0..<100).map { track(String($0)) })
        var chain = PlaybackRecovery()
        while let current = library.current,
              let next = chain.next(after: current, error: "", in: library, station: nil, available: nil) {
            library.select(next)
        }
        XCTAssertEqual(chain.failedTracks.count, PlaybackRecovery.maxTracks)
    }
}
