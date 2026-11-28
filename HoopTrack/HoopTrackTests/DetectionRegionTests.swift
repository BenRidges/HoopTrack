// HoopTrackTests/DetectionRegionTests.swift

import XCTest
@testable import HoopTrack
#if canImport(CoreGraphics)
import CoreGraphics
#endif

final class DetectionRegionTests: XCTestCase {

    private let width = 1280.0, height = 720.0
    /// A far hoop: 40 px wide, near the top centre.
    private let hoop = CGRect(x: 0.484, y: 0.70, width: 0.03125, height: 0.04)

    private func pixelSize(_ r: CGRect) -> (w: Double, h: Double) {
        (Double(r.width) * width, Double(r.height) * height)
    }

    /// Edge comparison with a tolerance (CGRect.contains compares a
    /// recomputed union exactly, so rounding can make it fail).
    private func contains(_ outer: CGRect, _ inner: CGRect) -> Bool {
        let e: CGFloat = 1e-9
        return inner.minX >= outer.minX - e && inner.maxX <= outer.maxX + e
            && inner.minY >= outer.minY - e && inner.maxY <= outer.maxY + e
    }

    func test_noBall_usesFullFrame() {
        XCTAssertNil(DetectionRegion.around(hoop: hoop, ball: nil, frameWidth: width, frameHeight: height))
    }

    func test_cropIsSquareInPixels_andHoldsHoopAndBall() throws {
        let ball = CGRect(x: 0.52, y: 0.80, width: 0.012, height: 0.021)
        let region = try XCTUnwrap(DetectionRegion.around(hoop: hoop, ball: ball,
                                                          frameWidth: width, frameHeight: height))
        let size = pixelSize(region)
        XCTAssertEqual(size.w, size.h, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(size.w, 448 - 0.5)
        XCTAssertTrue(contains(region, hoop))
        XCTAssertTrue(contains(region, ball))
        XCTAssertTrue(contains(CGRect(x: 0, y: 0, width: 1, height: 1), region))
    }

    func test_cropIsShiftedInsideTheFrame_nearAnEdge() throws {
        let edgeHoop = CGRect(x: 0.94, y: 0.88, width: 0.03125, height: 0.04)
        let ball = CGRect(x: 0.95, y: 0.93, width: 0.012, height: 0.021)
        let region = try XCTUnwrap(DetectionRegion.around(hoop: edgeHoop, ball: ball,
                                                          frameWidth: width, frameHeight: height))
        XCTAssertLessThanOrEqual(Double(region.maxX), 1 + 1e-9)
        XCTAssertLessThanOrEqual(Double(region.maxY), 1 + 1e-9)
        XCTAssertTrue(contains(region, edgeHoop))
    }

    func test_ballFarFromHoop_fallsBackToFullFrame() {
        // Ball still down by the shooter, bottom-left of the frame.
        let ball = CGRect(x: 0.05, y: 0.05, width: 0.05, height: 0.09)
        XCTAssertNil(DetectionRegion.around(hoop: hoop, ball: ball, frameWidth: width, frameHeight: height))
    }

    func test_roundTrip_regionRelativeBoxMapsBackToFrame() {
        let region = CGRect(x: 0.3, y: 0.2, width: 0.35, height: 0.6)
        let inRegion = CGRect(x: 0.5, y: 0.25, width: 0.1, height: 0.2)
        let full = DetectionRegion.toFullFrame(inRegion, from: region)
        XCTAssertEqual(Double(full.minX), 0.3 + 0.5 * 0.35, accuracy: 1e-9)
        XCTAssertEqual(Double(full.minY), 0.2 + 0.25 * 0.6, accuracy: 1e-9)
        XCTAssertEqual(Double(full.width), 0.035, accuracy: 1e-9)
        XCTAssertEqual(Double(full.height), 0.12, accuracy: 1e-9)
    }

    func test_fullFrameRegion_isIdentity() {
        let box = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        XCTAssertEqual(DetectionRegion.toFullFrame(box, from: CGRect(x: 0, y: 0, width: 1, height: 1)), box)
    }

    // MARK: - Hoop search tiles

    func test_searchTile_evenFramesUseTheFullFrame() {
        for frame in [0, 2, 4, 10] {
            XCTAssertNil(DetectionRegion.searchTile(frame: frame, frameWidth: width, frameHeight: height))
        }
    }

    func test_searchTile_oddFramesCycleThreeSquaresAcrossTheFrame() throws {
        let tiles = try [1, 3, 5].map { try XCTUnwrap(DetectionRegion.searchTile(frame: $0, frameWidth: width, frameHeight: height)) }
        for tile in tiles {
            let size = pixelSize(tile)
            XCTAssertEqual(size.w, 640, accuracy: 1e-6)
            XCTAssertEqual(size.h, 640, accuracy: 1e-6, "square in pixels, so Vision doesn't letterbox it")
            XCTAssertTrue(contains(CGRect(x: 0, y: 0, width: 1, height: 1), tile))
        }
        XCTAssertEqual(Double(tiles[0].minX), 0, accuracy: 1e-9)
        XCTAssertEqual(Double(tiles[1].midX), 0.5, accuracy: 1e-9)
        XCTAssertEqual(Double(tiles[2].maxX), 1, accuracy: 1e-9)
        XCTAssertEqual(DetectionRegion.searchTile(frame: 7, frameWidth: width, frameHeight: height), tiles[0])
    }

    func test_searchTile_anyRimUnderAQuarterOfTheFrameFitsWholeInOneTile() throws {
        let tiles = try [1, 3, 5].map { try XCTUnwrap(DetectionRegion.searchTile(frame: $0, frameWidth: width, frameHeight: height)) }
        for x in stride(from: 0.0, through: 0.75, by: 0.01) {
            let rim = CGRect(x: x, y: 0.6, width: 0.25, height: 0.1)
            XCTAssertTrue(tiles.contains { contains($0, rim) }, "rim at x = \(x)")
        }
    }

    func test_searchTile_noFrameSize_isNil() {
        XCTAssertNil(DetectionRegion.searchTile(frame: 1, frameWidth: 0, frameHeight: 720))
    }

    // MARK: - Between shots

    /// A ball `px` pixels across at (x, y), square in pixels.
    private func ball(_ x: Double, _ y: Double, px: Double = 20) -> CGRect {
        CGRect(x: x - px / width / 2, y: y - px / height / 2, width: px / width, height: px / height)
    }

    func test_hoopTile_isTheTileCentredNearestTheHoop() throws {
        let middle = try XCTUnwrap(DetectionRegion.searchTile(frame: 3, frameWidth: width, frameHeight: height))
        XCTAssertEqual(DetectionRegion.hoopTile(hoop: hoop, frameWidth: width, frameHeight: height), middle)
        let left = CGRect(x: 0.26, y: 0.6, width: 0.04, height: 0.04)
        XCTAssertEqual(DetectionRegion.hoopTile(hoop: left, frameWidth: width, frameHeight: height),
                       DetectionRegion.searchTile(frame: 1, frameWidth: width, frameHeight: height))
    }

    func test_idleTile_evenFramesUseTheFullFrame() {
        for frame in [0, 2, 4] {
            XCTAssertNil(DetectionRegion.idleTile(frame: frame, hoop: hoop, balls: [], frameWidth: width, frameHeight: height))
        }
    }

    func test_idleTile_oddFrames_hoopTile_whileEveryBallInPlayIsInsideIt() throws {
        let tile = try XCTUnwrap(DetectionRegion.hoopTile(hoop: hoop, frameWidth: width, frameHeight: height))
        XCTAssertEqual(DetectionRegion.idleTile(frame: 1, hoop: hoop, balls: [], frameWidth: width, frameHeight: height), tile)
        XCTAssertEqual(DetectionRegion.idleTile(frame: 3, hoop: hoop, balls: [ball(0.55, 0.5), ball(0.4, 0.3)],
                                                frameWidth: width, frameHeight: height), tile)
    }

    func test_idleTile_fullFrameWhileABallInPlayIsOutsideTheTile() {
        // The shooter off to the side: in the tile the ball would vanish on
        // every other frame.
        XCTAssertNil(DetectionRegion.idleTile(frame: 1, hoop: hoop, balls: [ball(0.55, 0.5), ball(0.85, 0.5)],
                                              frameWidth: width, frameHeight: height))
        // Below the tile (it's 640 of the frame's 720 px).
        XCTAssertNil(DetectionRegion.idleTile(frame: 1, hoop: hoop, balls: [ball(0.5, 0.03)],
                                              frameWidth: width, frameHeight: height))
    }

    func test_idleTile_aBallNearTheTilesEdge_countsAsOutside() {
        // 20 px ball, 25 px inside the tile's right edge (x 0.75): next frame
        // it may be across, and a box cut by the edge is off-centre.
        XCTAssertNil(DetectionRegion.idleTile(frame: 1, hoop: hoop, balls: [ball(0.75 - 25 / width, 0.5)],
                                              frameWidth: width, frameHeight: height))
        XCTAssertNotNil(DetectionRegion.idleTile(frame: 1, hoop: hoop, balls: [ball(0.75 - 60 / width, 0.5)],
                                                 frameWidth: width, frameHeight: height))
    }

    func test_ballsInPlay_remembersABallNearTheLensForASecond() {
        // 64 px at 1280: 32 px of the letterboxed full frame's 640.
        var inPlay = BallsInPlay()
        let near = ball(0.85, 0.3, px: 64)
        inPlay.update([near], at: 10, aspect: width / height)
        XCTAssertTrue(inPlay.balls.contains(near))
        // Hidden behind the shooter's head: still kept in view.
        inPlay.update([], at: 10.9, aspect: width / height)
        XCTAssertEqual(inPlay.balls, [near])
        inPlay.update([], at: 11.1, aspect: width / height)
        XCTAssertEqual(inPlay.balls, [])
    }

    func test_ballsInPlay_aFarBallCountsOnlyWhileTracked() {
        var inPlay = BallsInPlay()
        let far = ball(0.85, 0.3, px: 20)
        inPlay.update([far], at: 10, aspect: width / height)
        XCTAssertEqual(inPlay.balls, [far])
        inPlay.update([], at: 10.03, aspect: width / height)
        XCTAssertEqual(inPlay.balls, [])
        inPlay.update([ball(0.85, 0.3, px: 64)], at: 10.06, aspect: width / height)
        inPlay.reset()
        XCTAssertEqual(inPlay.balls, [])
    }
}
