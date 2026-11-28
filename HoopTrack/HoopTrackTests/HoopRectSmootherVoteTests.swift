// HoopRectSmootherVoteTests.swift
// The shot vote: until the player taps a hoop, the hoop the shots come
// down at is the one held (HoopRectSmoother.vote). Synthetic 30 fps flights,
// Vision-normalised (y up), with gravity about 21 rim widths/s² at the rim
// a ball is flying to, as the tracker's ball filter expects.

import XCTest
@testable import HoopTrack
#if canImport(CoreGraphics)
import CoreGraphics
#endif

final class HoopRectSmootherVoteTests: XCTestCase {

    private typealias Candidate = HoopRectSmoother.Candidate
    /// The biggest hoop, high in the picture (the phone under it).
    private let overhead = CGRect(x: 0.10, y: 0.70, width: 0.08, height: 0.08)
    /// The far hoop the player shoots at.
    private let far = CGRect(x: 0.47, y: 0.40, width: 0.03, height: 0.03)
    private let fps = 30.0

    private var hoops: [Candidate] { [Candidate(rect: overhead, confidence: 0.9), Candidate(rect: far, confidence: 0.9)] }

    private func box(_ x: Double, _ y: Double, size: Double) -> CGRect {
        CGRect(x: x - size / 2, y: y - size * 16 / 9 / 2, width: size, height: size * 16 / 9)
    }

    /// A ball flying from (x0, y0) up and down through the top of `hoop`
    /// at its centre, then out below it; the ball is `size` wide all along.
    private func shot(at hoop: CGRect, from x0: Double, _ y0: Double, apexAbove: Double, size: Double)
        -> (Double) -> CGRect? {
        let rimUnit = Double(hoop.width) * 16 / 9
        let g = 21 * rimUnit
        let apex = Double(hoop.maxY) + apexAbove * rimUnit
        let v0 = (2 * g * (apex - y0)).squareRoot()
        let rimLine = Double(hoop.maxY) - 0.15 * Double(hoop.height)
        // Descending through the rim line: y0 + v0 t - g t²/2 = rimLine.
        let cross = (v0 + (v0 * v0 - 2 * g * (rimLine - y0)).squareRoot()) / g
        return { t in
            let y = y0 + v0 * t - g * t * t / 2
            guard t >= 0, y > Double(hoop.minY) - 2 * rimUnit else { return nil }
            let x = x0 + (Double(hoop.midX) - x0) * min(t / cross, 1)
            return self.box(x, y, size: size)
        }
    }

    /// Feeds `seconds` of frames from `start`: the hoops on every frame, the
    /// ball of `flight` (time since `start`) when it's in view.
    @discardableResult
    private func play(_ smoother: inout HoopRectSmoother, from start: Double, seconds: Double,
                      flight: ((Double) -> CGRect?)? = nil, each: ((HoopRectSmoother, Double) -> Void)? = nil) -> Double {
        var t = start
        while t < start + seconds {
            let ball = flight?(t - start)
            smoother.observe(hoops, balls: ball.map { [$0] } ?? [], at: t)
            each?(smoother, t)
            t += 1 / fps
        }
        return t
    }

    private func farShot() -> (Double) -> CGRect? {
        // A ball at the far rim's depth is ~0.49 of its width.
        shot(at: far, from: 0.30, 0.30, apexAbove: 1.3, size: 0.015)
    }

    private func assertHolds(_ smoother: HoopRectSmoother, _ rect: CGRect, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let held = smoother.smoothedRect else { return XCTFail("no hoop held " + message, file: file, line: line) }
        XCTAssertGreaterThan(HoopRectSmoother.overlap(held, rect), 0.5, message, file: file, line: line)
    }

    func test_shotsComingDownAtAnotherHoop_takeTheHoopThere() {
        var smoother = HoopRectSmoother()
        var t = play(&smoother, from: 0, seconds: 2)
        assertHolds(smoother, overhead, "the biggest hoop first")
        t = play(&smoother, from: t, seconds: 4, flight: farShot())
        assertHolds(smoother, overhead, "one shot isn't enough")
        t = play(&smoother, from: t, seconds: 4, flight: farShot())
        assertHolds(smoother, far, "two shots there and none at the held hoop")
        XCTAssertFalse(smoother.isSearching, "a hoop the shots chose isn't provisional")
        // The overhead hoop is bigger, but it doesn't take the hoop back,
        // and it's offered to tap.
        play(&smoother, from: t, seconds: 3)
        assertHolds(smoother, far)
        XCTAssertTrue(smoother.others.contains { HoopRectSmoother.overlap($0, overhead) > 0.5 })
    }

    func test_shotsAtTheHeldHoop_confirmIt() {
        var smoother = HoopRectSmoother()
        var t = play(&smoother, from: 0, seconds: 2)
        let atOverhead = shot(at: overhead, from: 0.30, 0.45, apexAbove: 0.5, size: 0.039)
        for _ in 0..<3 { t = play(&smoother, from: t, seconds: 3, flight: atOverhead) }
        XCTAssertTrue(smoother.confirmedByShots)
        XCTAssertNil(smoother.voteShot)
        for _ in 0..<3 { t = play(&smoother, from: t, seconds: 4, flight: farShot()) }
        assertHolds(smoother, overhead, "the vote is over")
    }

    func test_aTappedHoop_isNeverMovedByShots() {
        var smoother = HoopRectSmoother()
        var t = play(&smoother, from: 0, seconds: 2)
        smoother.prefer(overhead, at: t)
        for _ in 0..<4 { t = play(&smoother, from: t, seconds: 4, flight: farShot()) }
        assertHolds(smoother, overhead)
        XCTAssertTrue(smoother.shotCounts.isEmpty)
    }

    func test_aBallNearerTheCameraThanTheRim_doesNotCount() {
        // Twice the size of a ball at the far rim: it's between the camera
        // and that hoop (a ball held or passed in front of it).
        var smoother = HoopRectSmoother()
        var t = play(&smoother, from: 0, seconds: 2)
        let inFront = shot(at: far, from: 0.30, 0.30, apexAbove: 1.3, size: 0.03)
        for _ in 0..<3 { t = play(&smoother, from: t, seconds: 4, flight: inFront) }
        assertHolds(smoother, overhead)
    }

    func test_noVote_keepsTheBiggestHoop() {
        var smoother = HoopRectSmoother(shotVote: false)
        var t = play(&smoother, from: 0, seconds: 2)
        for _ in 0..<3 { t = play(&smoother, from: t, seconds: 4, flight: farShot()) }
        assertHolds(smoother, overhead)
    }

    func test_voteShot_cropsAroundTheFarHoopWhileTheBallIsOutThere() {
        var smoother = HoopRectSmoother()
        let t = play(&smoother, from: 0, seconds: 2)
        var seen: [CGRect] = []
        play(&smoother, from: t, seconds: 4, flight: farShot()) { s, _ in
            if let shot = s.voteShot { seen.append(shot.hoop) }
        }
        XCTAssertFalse(seen.isEmpty, "the vote follows the shot at the far hoop")
        XCTAssertTrue(seen.allSatisfy { HoopRectSmoother.overlap($0, self.far) > 0.5 })
    }

    func test_outcome_saysWhereAndHowBigTheBallCameDown() {
        let hoop = CGRect(x: 0.45, y: 0.70, width: 0.10, height: 0.10)
        var tracker = ShotTracker()
        var outcome: ShotTracker.Outcome?
        var frame = 0
        while Double(frame) / 60 <= 1.6 {
            let t = Double(frame) / 60
            let y = 0.40 + 2.0 * t - 1.6667 * t * t
            let balls = t <= 1.2 ? [box(0.5, y, size: 0.03)] : []
            if case .resolved(let o)? = tracker.update(balls: balls, hoop: hoop, time: t) { outcome = o }
            frame += 1
        }
        XCTAssertEqual(outcome?.result, .make)
        XCTAssertEqual(outcome?.rimOffset ?? 1, 0, accuracy: 0.05)
        // 0.03 wide in a 0.10 rim: 0.3 rim widths, ~0.6 of a ball at its depth.
        XCTAssertEqual(outcome?.rimBallScale ?? 0, 0.03 / (0.10 * ShotTracker.Tuning().ballToRimAtRim), accuracy: 0.05)
        XCTAssertTrue(outcome?.cameDownAtRim ?? false)
    }
}
