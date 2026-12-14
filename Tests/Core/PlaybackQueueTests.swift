import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class PlaybackQueueTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    func testEmptyAndSingleItemQueues() {
        for mode in PlayMode.allCases {
            var queue = PlaybackQueue(mode: mode)
            XCTAssertNil(queue.currentID)
            XCTAssertNil(queue.previous())
            XCTAssertNil(queue.nextID())
            XCTAssertNil(queue.advance())
            queue.append([a, a])
            XCTAssertEqual(queue.ids, [a])
            XCTAssertEqual(queue.currentID, a)
            XCTAssertEqual(queue.previous(), a)
            XCTAssertEqual(queue.advance(automatic: true), a)
            XCTAssertNil(queue.remove(a))
            XCTAssertTrue(queue.ids.isEmpty)
        }
    }

    func testSelectionDeduplicationAndWraparound() {
        var queue = PlaybackQueue(ids: [a, b, b, c, a], startingAt: d)
        XCTAssertEqual(queue.ids, [a, b, c])
        XCTAssertEqual(queue.currentID, a)
        XCTAssertEqual(queue.previous(), c)
        XCTAssertEqual(queue.advance(), a)
        queue.select(b)
        queue.select(d)
        XCTAssertEqual(queue.currentID, b)
        XCTAssertEqual(queue.nextID(), c)
        XCTAssertEqual(queue.advance(automatic: true), c)
    }

    func testSingleRepeatDistinguishesSkipFromNaturalEnd() {
        var queue = PlaybackQueue(ids: [a, b, c], startingAt: b, mode: .single)
        XCTAssertEqual(queue.nextID(), b)
        XCTAssertEqual(queue.advance(automatic: true), b)
        XCTAssertEqual(queue.nextID(automatic: false), c)
        XCTAssertEqual(queue.advance(), c)
        XCTAssertEqual(queue.previous(), b)
        XCTAssertEqual(queue.remove(b), c)
    }

    func testShufflePreviewMatchesActualOrderAndCanBeReversed() {
        var queue = PlaybackQueue(ids: [a, b, c, d], startingAt: c)
        queue.setMode(.shuffle)
        XCTAssertEqual(queue.ids.first, c)
        let order = queue.ids
        XCTAssertEqual(Set(order), Set([a, b, c, d]))
        queue.setMode(.shuffle)
        XCTAssertEqual(queue.ids, order)
        for expected in Array(order.dropFirst()) + [c] {
            let preview = queue.nextID()
            XCTAssertEqual(preview, expected)
            XCTAssertEqual(queue.nextID(), preview)
            let previousID = queue.currentID
            XCTAssertEqual(queue.advance(automatic: true), preview)
            XCTAssertEqual(queue.previous(), previousID)
            XCTAssertEqual(queue.advance(), expected)
        }
        queue.setMode(.loop)
        XCTAssertEqual(queue.ids, [a, b, c, d])
        XCTAssertEqual(queue.currentID, c)
    }

    func testRemovalKeepsSelectionOrTakesSuccessorAndWraps() {
        var queue = PlaybackQueue(ids: [a, b, c, d], startingAt: b)
        XCTAssertEqual(queue.remove(a), b)
        XCTAssertEqual(queue.remove(a), b)
        XCTAssertEqual(queue.remove(b), c)
        queue.select(d)
        XCTAssertEqual(queue.remove(d), c)
        XCTAssertNil(queue.remove(c))
        queue.append([c, d])
        XCTAssertEqual(queue.currentID, c)
    }

    func testShuffleSurvivesEditsAndRelaunch() throws {
        var queue = PlaybackQueue(ids: [a, b, c], startingAt: b, mode: .shuffle)
        let preview = queue.nextID()
        queue.append([b, d, d])
        XCTAssertEqual(queue.nextID(), preview)
        XCTAssertEqual(queue.advance(), preview)
        queue.remove(b)
        let data = try JSONEncoder().encode(queue)
        var restored = try JSONDecoder().decode(PlaybackQueue.self, from: data)
        XCTAssertEqual(restored, queue)
        XCTAssertEqual(restored.nextID(), queue.nextID())
        restored.setMode(.loop)
        XCTAssertEqual(restored.ids, [a, c, d])
        XCTAssertEqual(restored.currentID, preview)
    }

    func testMalformedSavedPermutationCannotResurrectDeletedTracks() throws {
        let payload: [String: Any] = [
            "originalIDs": [a.uuidString, b.uuidString, b.uuidString],
            "ids": [c.uuidString, c.uuidString],
            "currentID": c.uuidString,
            "mode": "shuffle"
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let restored = try JSONDecoder().decode(PlaybackQueue.self, from: data)
        XCTAssertEqual(restored.currentID, a)
        XCTAssertEqual(restored.ids, [a, b])
        XCTAssertEqual(restored.nextID(), b)
    }
}
