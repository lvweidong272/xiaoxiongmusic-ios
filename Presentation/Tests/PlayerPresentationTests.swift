import XCTest
#if SWIFT_PACKAGE
@testable import PlayerPresentation
#else
@testable import BearMusic
#endif

final class PlayerPresentationTests: XCTestCase {
    func testLyricsUseFixedMetricsAndReduceMotionDisablesZoom() throws {
        XCTAssertEqual(LyricFocus.fontSize, 22)
        XCTAssertEqual(LyricFocus.lineSpacing, 7)
        XCTAssertEqual(LyricFocus.duration, 0.36)
        XCTAssertEqual(LyricFocus(index: 1, current: 1, browsing: false, reduceMotion: false).scale, 1.04)
        XCTAssertEqual(LyricFocus(index: 0, current: 1, browsing: false, reduceMotion: false).scale, 1)
        XCTAssertEqual(LyricFocus(index: 1, current: 1, browsing: false, reduceMotion: true).scale, 1)
        #if SWIFT_PACKAGE
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("BearMusic/Views/LyricsView.swift"), encoding: .utf8)
        XCTAssertFalse(view.contains(".spring"))
        XCTAssertTrue(view.contains(".easeInOut(duration: LyricFocus.duration)"))
        XCTAssertTrue(view.contains("withAnimation(lyricAnimation)"))
        XCTAssertTrue(view.contains("size: LyricFocus.fontSize, weight: current ? .bold : .semibold"))
        XCTAssertTrue(view.contains(".lineSpacing(LyricFocus.lineSpacing)"))
        XCTAssertFalse(view.contains("size: current ?"))
        XCTAssertFalse(view.contains(".lineSpacing(current ?"))
        #endif
    }

    func testPressIsBoundedAndReducedMotionNeverScales() {
        XCTAssertEqual(PlayerMotion.scale(pressed: true, reduced: false, target: 0.7), 0.93)
        XCTAssertEqual(PlayerMotion.scale(pressed: true, reduced: false, target: 0.99), 0.96)
        XCTAssertEqual(PlayerMotion.scale(pressed: false, reduced: false), 1)
        XCTAssertEqual(PlayerMotion.scale(pressed: true, reduced: true), 1)
        XCTAssertLessThan(PlayerMotion.damping, 1)
    }

    private let trackID = UUID(uuidString: "EA70ACF0-66A2-462C-AE40-DD4225010379")!

    func testArtworkPrefersFrequentVividHueAndDistinctAccent() {
        let red: [UInt8] = [255, 0, 0, 255]
        let green: [UInt8] = [0, 255, 0, 255]
        let rgba = red + green + red + [0, 0, 255, 0, 254, 254, 254, 255]
        let palette = ArtworkPalette.sample(rgba: rgba, for: trackID)
        XCTAssertEqual(palette.primary, 0)
        XCTAssertEqual(palette.secondary, 1.0 / 3, accuracy: 0.001)
        let solo = ArtworkPalette.sample(rgba: red, for: trackID)
        XCTAssertNotEqual(solo.primary, solo.secondary)
    }

    func testReadingContrastAndDarkPaletteBounds() {
        for hue in stride(from: 0.0, to: 1.0, by: 0.05) {
            let palette = ArtworkPalette(primary: hue, secondary: 1 - hue)
            XCTAssertTrue((0.2...0.34).contains(palette.brightness))
            XCTAssertLessThan(palette.saturation, 0.5)
        }
        for index in 0...8 where index != 3 {
            let focus = LyricFocus(index: index, current: 3, browsing: false, reduceMotion: false)
            XCTAssertTrue((0.36...0.4).contains(focus.opacity))
        }
    }

    func testGrayscaleOrMissingArtProducesStablePerTrackTheme() {
        let expected = ArtworkPalette.fallback(for: trackID)
        XCTAssertEqual(ArtworkPalette.sample(rgba: [], for: trackID), expected)
        XCTAssertEqual(ArtworkPalette.sample(rgba: [55, 55, 55, 255], for: trackID), expected)
        XCTAssertEqual(ArtworkPalette.sample(rgba: [1, 2], for: trackID), expected)
        let other = UUID(uuidString: "EA70ACF0-66A2-462C-AE40-DD4225010378")!
        XCTAssertNotEqual(ArtworkPalette.fallback(for: other), expected)
    }

    func testLyricFocusTapersAndManualReadingStaysLegible() {
        func focus(_ index: Int) -> LyricFocus {
            LyricFocus(index: index, current: 4, browsing: false, reduceMotion: false)
        }
        XCTAssertEqual(focus(4).opacity, 1)
        XCTAssertGreaterThan(focus(4).scale, focus(5).scale)
        XCTAssertGreaterThan(focus(5).opacity, focus(6).opacity)
        XCTAssertEqual(focus(2).scale, focus(6).scale)
        let far = LyricFocus(index: 70, current: 4, browsing: true, reduceMotion: true)
        XCTAssertEqual(far.scale, 1)
        XCTAssertGreaterThan(far.opacity, focus(70).opacity)
    }

    func testMiniPlayerRejectsDiagonalAndShortDrags() {
        func swipe(_ x: CGFloat, _ y: CGFloat, _ end: CGFloat) -> SongDirection? {
            CoverTravel.horizontalSwipe(CGSize(width: x, height: y), projected: CGSize(width: end, height: y))
        }
        XCTAssertNil(swipe(-9, 0, -180))
        XCTAssertNil(swipe(80, 82, 210))
        XCTAssertNil(swipe(-29, 1, 220))
        XCTAssertEqual(swipe(65, 4, 69), .previous)
        XCTAssertEqual(swipe(-29, 1, -160), .next)
    }

    func testCoverDragDampsWithoutChangingDecisionOrTreatingCancelledDragAsTap() {
        var travel = CoverTravel()
        travel.record(CGSize(width: -110, height: -4))
        XCTAssertEqual(travel.displacement(side: 360), 0)
        XCTAssertEqual(travel.outcome(projected: .zero, side: 360), .lyrics)
        travel.record(CGSize(width: 2, height: -800))
        XCTAssertGreaterThan(travel.displacement(side: 360), -360 * 0.24)
        XCTAssertLessThan(travel.displacement(side: 360), 0)
        XCTAssertEqual(travel.outcome(projected: .zero, side: 360), .change(.next))
        travel.record(.zero)
        XCTAssertEqual(travel.outcome(projected: .zero, side: 360), .ignore)
    }
}
