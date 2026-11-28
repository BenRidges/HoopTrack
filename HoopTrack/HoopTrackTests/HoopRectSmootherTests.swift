// HoopRectSmootherTests.swift
import XCTest
@testable import HoopTrack
#if canImport(CoreGraphics)
import CoreGraphics
#endif

final class HoopRectSmootherTests: XCTestCase {

    // MARK: - Initial state

    func test_initialState_isLooking() {
        let smoother = HoopRectSmoother()
        XCTAssertEqual(smoother.state, .looking)
        XCTAssertNil(smoother.smoothedRect)
    }

    // MARK: - First detection

    func test_firstDetection_returnsThatRect_stateBecomesTracking() {
        var smoother = HoopRectSmoother()
        let rect = CGRect(x: 0.45, y: 0.70, width: 0.10, height: 0.08)
        smoother.update(basketRect: rect, timestamp: 0.0)

        XCTAssertEqual(smoother.state, .tracking)
        XCTAssertEqual(smoother.smoothedRect, rect)
    }

    // MARK: - Smoothing

    func test_secondDetection_emaBlendsTowardNewRect() {
        var smoother = HoopRectSmoother(alpha: 0.5)
        let a = CGRect(x: 0.0, y: 0.0, width: 0.10, height: 0.10)
        let b = CGRect(x: 1.0, y: 1.0, width: 0.20, height: 0.20)

        smoother.update(basketRect: a, timestamp: 0.0)
        smoother.update(basketRect: b, timestamp: 0.1)

        // EMA with alpha=0.5 averages a and b exactly.
        let expected = CGRect(x: 0.5, y: 0.5, width: 0.15, height: 0.15)
        XCTAssertEqual(smoother.smoothedRect!.origin.x, expected.origin.x, accuracy: 1e-6)
        XCTAssertEqual(smoother.smoothedRect!.origin.y, expected.origin.y, accuracy: 1e-6)
        XCTAssertEqual(smoother.smoothedRect!.width,    expected.width,    accuracy: 1e-6)
        XCTAssertEqual(smoother.smoothedRect!.height,   expected.height,   accuracy: 1e-6)
    }

    // MARK: - Lost tracking

    func test_noDetectionForLongerThanTimeout_transitionsToLost() {
        var smoother = HoopRectSmoother(lostTimeoutSec: 0.5)
        smoother.update(basketRect: CGRect(x: 0, y: 0, width: 1, height: 1), timestamp: 0.0)
        XCTAssertEqual(smoother.state, .tracking)

        smoother.updateNoDetection(timestamp: 0.6)
        XCTAssertEqual(smoother.state, .lost)
    }

    func test_lostState_retainsLastSmoothedRect() {
        var smoother = HoopRectSmoother(lostTimeoutSec: 0.5)
        let rect = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        smoother.update(basketRect: rect, timestamp: 0.0)
        smoother.updateNoDetection(timestamp: 0.6)

        XCTAssertEqual(smoother.state, .lost)
        XCTAssertEqual(smoother.smoothedRect, rect)  // last known good rect preserved
    }

    func test_noDetectionShorterThanTimeout_staysTracking() {
        var smoother = HoopRectSmoother(lostTimeoutSec: 0.5)
        smoother.update(basketRect: CGRect(x: 0, y: 0, width: 1, height: 1), timestamp: 0.0)

        smoother.updateNoDetection(timestamp: 0.3)
        XCTAssertEqual(smoother.state, .tracking)
    }

    // MARK: - Recovery

    func test_detectionAfterLost_returnsToTracking_withNewRect() {
        var smoother = HoopRectSmoother(lostTimeoutSec: 0.5)
        smoother.update(basketRect: CGRect(x: 0, y: 0, width: 1, height: 1), timestamp: 0.0)
        smoother.updateNoDetection(timestamp: 0.6)
        XCTAssertEqual(smoother.state, .lost)

        let newRect = CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2)
        smoother.update(basketRect: newRect, timestamp: 1.0)

        XCTAssertEqual(smoother.state, .tracking)
        // After a lost-then-seen transition, smoother snaps to the new rect
        // rather than blending with the stale one.
        XCTAssertEqual(smoother.smoothedRect, newRect)
    }

    // MARK: - Reset

    func test_reset_returnsToLooking() {
        var smoother = HoopRectSmoother()
        smoother.update(basketRect: CGRect(x: 0, y: 0, width: 1, height: 1), timestamp: 0.0)
        smoother.reset()

        XCTAssertEqual(smoother.state, .looking)
        XCTAssertNil(smoother.smoothedRect)
    }

    // MARK: - Choosing between hoops

    func test_choose_firstSighting_takesTheBiggestHoop() {
        let smoother = HoopRectSmoother()
        let far = CGRect(x: 0.1, y: 0.7, width: 0.03, height: 0.03)
        let near = CGRect(x: 0.5, y: 0.6, width: 0.08, height: 0.07)
        XCTAssertEqual(smoother.choose(from: [far, near]), near)
    }

    func test_choose_whileTracking_sticksToTheSameHoop() {
        var smoother = HoopRectSmoother()
        let mine = CGRect(x: 0.45, y: 0.7, width: 0.06, height: 0.05)
        smoother.update(basketRect: mine, timestamp: 0)
        // A bigger, more confident hoop elsewhere doesn't pull it away.
        let other = CGRect(x: 0.05, y: 0.6, width: 0.1, height: 0.09)
        let jittered = mine.offsetBy(dx: 0.004, dy: -0.003)
        XCTAssertEqual(smoother.choose(from: [other, jittered]), jittered)
        XCTAssertNil(smoother.choose(from: [other]), "only the other hoop in view: treat as no detection")
    }

    func test_choose_afterLosingTheHoop_acceptsANewOne() {
        var smoother = HoopRectSmoother(lostTimeoutSec: 0.5)
        smoother.update(basketRect: CGRect(x: 0.45, y: 0.7, width: 0.06, height: 0.05), timestamp: 0)
        smoother.updateNoDetection(timestamp: 1.0)
        let moved = CGRect(x: 0.2, y: 0.5, width: 0.07, height: 0.06)
        XCTAssertEqual(smoother.choose(from: [moved]), moved)
    }

    // MARK: - observe: weak boxes, settling, the player's pick

    /// The smoothed rect is an average, so equal to the last digit only when
    /// it was snapped to a box.
    private func assertRect(_ actual: CGRect?, _ expected: CGRect, _ message: String = "",
                            file: StaticString = #filePath, line: UInt = #line) {
        guard let actual else { return XCTFail("no rect. \(message)", file: file, line: line) }
        for (a, e) in [(actual.minX, expected.minX), (actual.minY, expected.minY),
                       (actual.width, expected.width), (actual.height, expected.height)] {
            XCTAssertEqual(Double(a), Double(e), accuracy: 1e-9, message, file: file, line: line)
        }
    }

    private typealias Candidate = HoopRectSmoother.Candidate
    private let near = CGRect(x: 0.45, y: 0.55, width: 0.06, height: 0.05)
    private let far = CGRect(x: 0.10, y: 0.72, width: 0.03, height: 0.025)

    /// Feeds `frames` frames 1/30 s apart from `start`; returns the time after.
    @discardableResult
    private func feed(_ smoother: inout HoopRectSmoother, _ candidates: [Candidate],
                      frames: Int, from start: Double = 0) -> Double {
        var t = start
        for _ in 0..<frames {
            smoother.observe(candidates, at: t)
            t += 1.0 / 30
        }
        return t
    }

    func test_observe_strongBox_countsOnTheFirstFrame() {
        var smoother = HoopRectSmoother()
        smoother.observe([Candidate(rect: near, confidence: 0.8)], at: 0)
        XCTAssertEqual(smoother.state, .tracking)
        assertRect(smoother.smoothedRect, near)
    }

    func test_observe_weakBox_countsOnceItHoldsItsPlace() {
        var smoother = HoopRectSmoother()
        let weak = [Candidate(rect: near, confidence: 0.35)]
        // Under hoopSettleSec (0.4 s): not yet.
        let t = feed(&smoother, weak, frames: 9)
        XCTAssertEqual(smoother.state, .looking)
        feed(&smoother, weak, frames: 6, from: t)
        XCTAssertEqual(smoother.state, .tracking)
        assertRect(smoother.smoothedRect, near)
    }

    func test_observe_weakBoxThatMoves_neverCounts() {
        var smoother = HoopRectSmoother()
        for i in 0..<45 {
            // A different place every frame (a flicker on a wall, a person),
            // coming back to one only after half a second.
            let rect = CGRect(x: 0.02 + 0.06 * Double(i % 15), y: 0.3, width: 0.05, height: 0.05)
            smoother.observe([Candidate(rect: rect, confidence: 0.4)], at: Double(i) / 30)
        }
        XCTAssertEqual(smoother.state, .looking)
    }

    func test_observe_belowTheCandidateFloor_isIgnored() {
        var smoother = HoopRectSmoother()
        feed(&smoother, [Candidate(rect: near, confidence: 0.2)], frames: 60)
        XCTAssertEqual(smoother.state, .looking)
    }

    func test_observe_weakBox_keepsTheTrackedHoop() {
        var smoother = HoopRectSmoother()
        smoother.observe([Candidate(rect: near, confidence: 0.8)], at: 0)
        // The near rim drops to 0.3 for two seconds: still the hoop.
        feed(&smoother, [Candidate(rect: near, confidence: 0.3)], frames: 60, from: 1.0 / 30)
        XCTAssertEqual(smoother.state, .tracking)
    }

    func test_observe_takesTheBiggestHoop_andListsTheOthers() {
        var smoother = HoopRectSmoother()
        smoother.observe([Candidate(rect: far, confidence: 0.9), Candidate(rect: near, confidence: 0.6)], at: 0)
        assertRect(smoother.smoothedRect, near)
        XCTAssertEqual(smoother.others, [far])
    }

    func test_observe_lostHoop_waitsForItsHomeBeforeTakingAnother() {
        var smoother = HoopRectSmoother(homeSec: 3)
        smoother.observe([Candidate(rect: near, confidence: 0.8)], at: 0)
        // The near hoop goes (somebody stands in front of it); the far one
        // stays in view.
        var t = feed(&smoother, [Candidate(rect: far, confidence: 0.9)], frames: 60, from: 1.0 / 30)
        XCTAssertEqual(smoother.state, .lost)
        assertRect(smoother.smoothedRect, near, "the far hoop isn't taken while the near one may be back")
        // Back where it was: picked up again.
        smoother.observe([Candidate(rect: near, confidence: 0.4), Candidate(rect: far, confidence: 0.9)], at: t)
        XCTAssertEqual(smoother.state, .tracking)
        assertRect(smoother.smoothedRect, near)
        // Gone for good (the phone moved): after homeSec the far hoop it is.
        t = feed(&smoother, [Candidate(rect: far, confidence: 0.9)], frames: 150, from: t + 1.0 / 30)
        XCTAssertEqual(smoother.state, .tracking)
        assertRect(smoother.smoothedRect, far)
    }

    func test_observe_phoneMoved_takesTheHoopInItsNewPlaceAtOnce() {
        var smoother = HoopRectSmoother(homeSec: 3)
        smoother.observe([Candidate(rect: near, confidence: 0.8), Candidate(rect: far, confidence: 0.9)], at: 0)
        // Picked up and propped somewhere else: a few blank frames, then
        // both hoops in new places.
        var t = feed(&smoother, [], frames: 30, from: 1.0 / 30)
        XCTAssertEqual(smoother.state, .lost)
        let moved = near.offsetBy(dx: -0.25, dy: -0.1)
        t = feed(&smoother, [Candidate(rect: moved, confidence: 0.8),
                             Candidate(rect: far.offsetBy(dx: 0.3, dy: -0.05), confidence: 0.9)], frames: 1, from: t)
        XCTAssertEqual(smoother.state, .tracking)
        assertRect(smoother.smoothedRect, moved)
    }

    func test_observe_aBiggerHoopFoundWhileSearching_takesOver() {
        // The far rim scores well everywhere; the near one only in its
        // zoomed tile, every sixth frame.
        var smoother = HoopRectSmoother(searchSec: 1)
        smoother.observe([Candidate(rect: far, confidence: 0.9)], at: 0)
        assertRect(smoother.smoothedRect, far)
        XCTAssertTrue(smoother.isSearching, "a fresh automatic choice is provisional")
        for frame in 1...13 {
            let inTile = frame % 6 == 1
            smoother.observe([Candidate(rect: inTile ? near : far, confidence: 0.8)], at: Double(frame) / 60)
            if frame < 13 { assertRect(smoother.smoothedRect, far, "frame \(frame): not on one or two sightings") }
        }
        assertRect(smoother.smoothedRect, near)
        XCTAssertEqual(smoother.others, [far])
    }

    func test_observe_oneStrayBigBox_doesNotTakeTheHoop() {
        var smoother = HoopRectSmoother(searchSec: 1)
        smoother.observe([Candidate(rect: far, confidence: 0.9)], at: 0)
        let stray = CGRect(x: 0.6, y: 0.2, width: 0.1, height: 0.1)
        smoother.observe([Candidate(rect: far, confidence: 0.9), Candidate(rect: stray, confidence: 0.6)], at: 0.3)
        feed(&smoother, [Candidate(rect: far, confidence: 0.9)], frames: 10, from: 0.32)
        assertRect(smoother.smoothedRect, far)
        XCTAssertEqual(smoother.state, .tracking)
    }

    func test_observe_afterTheSearch_theChoiceStands() {
        var smoother = HoopRectSmoother(searchSec: 1)
        let t = feed(&smoother, [Candidate(rect: far, confidence: 0.9)], frames: 40)
        XCTAssertFalse(smoother.isSearching)
        smoother.observe([Candidate(rect: far, confidence: 0.9), Candidate(rect: near, confidence: 0.9)], at: t)
        assertRect(smoother.smoothedRect, far)
        XCTAssertEqual(smoother.others, [near], "offered to the player instead")
    }

    func test_observe_aSimilarSizedHoop_doesNotTakeOver() {
        var smoother = HoopRectSmoother(searchSec: 1)
        let other = CGRect(x: 0.1, y: 0.55, width: 0.065, height: 0.05)
        smoother.observe([Candidate(rect: near, confidence: 0.9)], at: 0)
        smoother.observe([Candidate(rect: other, confidence: 0.9)], at: 1.0 / 60)
        assertRect(smoother.smoothedRect, near)
    }

    func test_others_areHeldAcrossFramesThatDontShowThem() {
        // Tiles show part of the picture: the far hoop is missing from some
        // frames, but the tap target mustn't blink.
        var smoother = HoopRectSmoother()
        smoother.observe([Candidate(rect: near, confidence: 0.9), Candidate(rect: far, confidence: 0.9)], at: 0)
        smoother.observe([Candidate(rect: near, confidence: 0.9)], at: 0.1)
        smoother.observe([Candidate(rect: near, confidence: 0.9)], at: 0.3)
        XCTAssertEqual(smoother.others, [far])
        smoother.observe([Candidate(rect: near, confidence: 0.9)], at: 0.7)
        XCTAssertTrue(smoother.others.isEmpty, "gone for good")
    }

    func test_observe_weakBoxThatDriftsSteadily_neverCounts() {
        var smoother = HoopRectSmoother()
        for i in 0..<60 {
            // Half a box width every frame or so: each frame overlaps the
            // last, but it never stays anywhere (a person walking).
            let rect = CGRect(x: 0.05 + 0.005 * Double(i), y: 0.3, width: 0.05, height: 0.05)
            smoother.observe([Candidate(rect: rect, confidence: 0.35)], at: Double(i) / 60)
        }
        XCTAssertEqual(smoother.state, .looking)
    }

    func test_observe_aPause_doesNotUseUpTheWaitForTheHoop() {
        var smoother = HoopRectSmoother(homeSec: 3)
        smoother.observe([Candidate(rect: near, confidence: 0.8), Candidate(rect: far, confidence: 0.9)], at: 0)
        // Someone stands in front of the near hoop, then the session is paused.
        var t = feed(&smoother, [Candidate(rect: far, confidence: 0.9)], frames: 30, from: 1.0 / 30)
        XCTAssertEqual(smoother.state, .lost)
        t += 30   // paused for half a minute: no frames
        smoother.observe([Candidate(rect: far, confidence: 0.9)], at: t)
        assertRect(smoother.smoothedRect, near, "the far hoop still waits its turn")
    }

    func test_prefer_tracksThePlayersHoop_andNeverSwapsItAutomatically() {
        var smoother = HoopRectSmoother(homeSec: 3)
        smoother.observe([Candidate(rect: far, confidence: 0.9), Candidate(rect: near, confidence: 0.9)], at: 0)
        assertRect(smoother.smoothedRect, near)
        smoother.prefer(far, at: 0.1)
        XCTAssertEqual(smoother.state, .tracking)
        assertRect(smoother.smoothedRect, far)
        XCTAssertEqual(smoother.preferredRect, far)
        // The chosen hoop leaves the picture for a long time; the near one
        // stays in view and is still not taken.
        let t = feed(&smoother, [Candidate(rect: near, confidence: 0.9)], frames: 200, from: 0.2)
        XCTAssertEqual(smoother.state, .lost)
        assertRect(smoother.smoothedRect, far)
        smoother.observe([Candidate(rect: far, confidence: 0.3), Candidate(rect: near, confidence: 0.9)], at: t)
        assertRect(smoother.smoothedRect, far)
        XCTAssertEqual(smoother.state, .tracking)
    }

    func test_reset_forgetsThePick() {
        var smoother = HoopRectSmoother()
        smoother.prefer(far, at: 0)
        smoother.reset()
        XCTAssertNil(smoother.preferredRect)
        XCTAssertTrue(smoother.others.isEmpty)
        smoother.observe([Candidate(rect: far, confidence: 0.9), Candidate(rect: near, confidence: 0.9)], at: 1)
        assertRect(smoother.smoothedRect, near)
    }
}
