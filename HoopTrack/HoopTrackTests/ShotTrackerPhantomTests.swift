// HoopTrackTests/ShotTrackerPhantomTests.swift
// Things that rise like shots but aren't shots at this hoop, and scenery the
// detector takes for a ball. From a 36-minute gym clip (2026-11): the player
// tossing the ball to himself, throwing it back up the court, shooting at
// the next hoop, a rebound rolling away; and painted balls on a mural, a ball
// rack and a sign that score as balls every frame. Synthetic 30 fps frames,
// Vision-normalised (y up), hoop x 0.45–0.55, y 0.70–0.80.

import XCTest
@testable import HoopTrack
#if canImport(CoreGraphics)
import CoreGraphics
#endif

final class ShotTrackerPhantomTests: XCTestCase {

    private let hoop = CGRect(x: 0.45, y: 0.70, width: 0.10, height: 0.10)
    private let aspect = 16.0 / 9.0
    private let fps = 30.0

    private func ball(_ x: Double, _ y: Double, size: Double = 0.03) -> CGRect {
        CGRect(x: x - size / 2, y: y - size * aspect / 2, width: size, height: size * aspect)
    }

    /// Rises from y 0.40, peaks at 1.0 (t = 0.6 s), back through rim
    /// height at t ≈ 0.96 s.
    private func arcY(_ t: Double) -> Double { 0.40 + 2.0 * t - 1.6667 * t * t }

    private func run(_ tracker: inout ShotTracker, from start: Double = 0, duration: Double,
                     balls: (Double) -> [CGRect]) -> [ShotTracker.Event] {
        var events: [ShotTracker.Event] = []
        var frame = 0
        while Double(frame) / fps <= duration {
            let t = start + Double(frame) / fps
            if let event = tracker.update(balls: balls(t), hoop: hoop, time: t) { events.append(event) }
            frame += 1
        }
        return events
    }

    private func starts(_ events: [ShotTracker.Event]) -> Int {
        events.filter { if case .started = $0 { return true } else { return false } }.count
    }

    private func outcomes(_ events: [ShotTracker.Event]) -> [ShotTracker.Outcome] {
        events.compactMap { if case .resolved(let o) = $0 { return o } else { return nil } }
    }

    /// The tracker without the heading rule, to show each case used to be
    /// called.
    private var headingOff: ShotTracker {
        var tracker = ShotTracker()
        tracker.tuning.headingMinOffset = .infinity
        return tracker
    }

    // MARK: - Heading

    func test_tossToOneself_besideTheHoop_isNoShot() {
        // Straight up and back down 3.5 rim widths to the side.
        let toss: (Double) -> [CGRect] = { t in t <= 1.3 ? [self.ball(0.85, self.arcY(t))] : [] }
        var tracker = ShotTracker()
        let events = run(&tracker, duration: 2.0, balls: toss)
        XCTAssertEqual(starts(events), 1, "it rises like a shot")
        XCTAssertTrue(outcomes(events).isEmpty, "but never heads for the hoop")

        var old = headingOff
        XCTAssertEqual(outcomes(run(&old, duration: 2.0, balls: toss)).map(\.result), [.miss])
    }

    func test_throwAwayFromTheHoop_isNoShot() {
        // Released 2.5 rim widths right of the hoop and thrown further right
        // (back up the court, or at the next hoop over).
        let thrown: (Double) -> [CGRect] = { t in t <= 1.3 ? [self.ball(0.75 + 0.2 * t, self.arcY(t))] : [] }
        var tracker = ShotTracker()
        XCTAssertTrue(outcomes(run(&tracker, duration: 2.0, balls: thrown)).isEmpty)

        var old = headingOff
        XCTAssertEqual(outcomes(run(&old, duration: 2.0, balls: thrown)).map(\.result), [.miss])
    }

    func test_ballLostGoingAway_isNoShot() {
        // A rebound bouncing up off the floor beside the hoop and rolling
        // away: lost before it ever comes down past the rim line.
        let away: (Double) -> [CGRect] = { t in t <= 0.5 ? [self.ball(0.30 - 0.3 * t, self.arcY(t))] : [] }
        var tracker = ShotTracker()
        XCTAssertTrue(outcomes(run(&tracker, duration: 2.5, balls: away)).isEmpty)

        var old = headingOff
        XCTAssertEqual(outcomes(run(&old, duration: 2.5, balls: away)).count, 1, "used to be a lost-ball guess")
    }

    func test_tossedAwayFromBesideTheColumn_isNoShot() {
        // Released 1.2 rim widths out (too near for the gap rule), thrown
        // further out to 3.5 rim widths.
        let away: (Double) -> [CGRect] = { t in t <= 1.3 ? [self.ball(0.62 + 0.24 * t, self.arcY(t))] : [] }
        var tracker = ShotTracker()
        XCTAssertTrue(outcomes(run(&tracker, duration: 2.0, balls: away)).isEmpty)

        var old = ShotTracker()
        old.tuning.headingAwayMinOffset = .infinity
        XCTAssertEqual(outcomes(run(&old, duration: 2.0, balls: away)).map(\.result), [.miss])
    }

    func test_missWideFromBehind_isStillAMiss() {
        // Released over the rim's column, a rim width and a half wide.
        var tracker = ShotTracker()
        let events = run(&tracker, duration: 2.0) { t in
            t <= 1.2 ? [self.ball(0.52 + 0.14 * t, self.arcY(t))] : []
        }
        XCTAssertEqual(outcomes(events).map(\.result), [.miss])
    }

    // MARK: - Depth

    func test_ballCarriedPastTheHoopTowardsThePhone_isNoShot() {
        // The walk to the phone at the end of a session: the ball at chest
        // height, a rim width across (twice a ball at the rim's depth),
        // lifted over the rim in the picture and lowered through it.
        let carried: (Double) -> [CGRect] = { t in
            t <= 1.4 ? [self.ball(0.5, self.arcY(t), size: 0.1)] : []
        }
        var tracker = ShotTracker()
        XCTAssertTrue(outcomes(run(&tracker, duration: 2.0, balls: carried)).isEmpty)

        var old = ShotTracker()
        old.tuning.farInFrontOfRim = .infinity
        XCTAssertEqual(outcomes(run(&old, duration: 2.0, balls: carried)).map(\.result), [.make])
    }

    func test_makeABitInFrontOfTheRim_isStillAMake() {
        // 1.3× a ball at the rim's depth: doubted, but called.
        var tracker = ShotTracker()
        let events = run(&tracker, duration: 2.0) { t in
            t <= 1.2 ? [self.ball(0.5, self.arcY(t), size: 0.064)] : []
        }
        XCTAssertEqual(outcomes(events).map(\.result), [.make])
    }

    func test_airballShortFromTheSide_isStillAMiss() {
        // From 4.5 rim widths out, dropping 1.2 rim widths short.
        var tracker = ShotTracker()
        let events = run(&tracker, duration: 2.0) { t in
            t <= 1.2 ? [self.ball(0.95 - 0.34 * t, self.arcY(t))] : []
        }
        XCTAssertEqual(outcomes(events).map(\.result), [.miss])
    }

    func test_shotFromTheSide_isStillAMake() {
        var tracker = ShotTracker()
        let events = run(&tracker, duration: 2.0) { t in
            t <= 1.2 ? [self.ball(0.85 - 0.36 * min(t, 0.97), self.arcY(t))] : []
        }
        XCTAssertEqual(outcomes(events).map(\.result), [.make])
    }

    func test_offTheFrontRimBackTowardsTheShooter_isStillAMiss() {
        // From 3.5 rim widths out to the front of the rim, never below the
        // rim line inside the column, then back out to 3.2 rim widths
        // before it drops past the rim line: judged by its closest approach.
        var tracker = ShotTracker()
        let events = run(&tracker, duration: 2.5) { t in
            if t <= 0.9 { return [self.ball(0.85 - 0.322 * t, self.arcY(t))] }
            let s = t - 0.9
            guard s <= 0.8 else { return [] }
            return [self.ball(0.56 + 0.4 * s, 0.85 + 1.0 * s - 1.6667 * s * s)]
        }
        XCTAssertEqual(outcomes(events).map(\.result), [.miss])
    }

    // MARK: - Scenery

    func test_sceneryBesideTheRim_isNeverTheShotBall() {
        // A painted ball on the wall below the rim line, scored as a ball in
        // every frame. The shot ball goes unseen just after the start; the
        // loose filter (the hands may still be on the ball) used to take the
        // painted ball as the shot dropping beside the rim and call a miss.
        let painted = ball(0.30, 0.62, size: 0.02)
        // Rises from 0.5, peaks at 0.98 (t = 0.6 s), back through rim
        // height at t ≈ 1.36 s.
        func y(_ s: Double) -> Double { 0.5 + 1.6 * s - 1.3333 * s * s }
        let scene: (Double) -> [CGRect] = { t in
            let s = t - 3.0
            guard s >= 0 else { return [painted] }
            let shot = s <= 0.3 || (s >= 0.6 && s <= 1.6) ? [self.ball(0.5, y(s))] : []
            return shot + [painted]
        }
        var tracker = ShotTracker()
        XCTAssertEqual(outcomes(run(&tracker, duration: 5.0, balls: scene)).map(\.result), [.make])

        // Off: neither scenery nor the shorter still-spot rule (which alone
        // also keeps this box out of the flight).
        var old = ShotTracker()
        old.tuning.fixtureSightings = .max
        old.tuning.stillSightings = .max
        XCTAssertEqual(outcomes(run(&old, duration: 5.0, balls: scene)).map(\.result), [.miss])
    }

    func test_sceneryIsStillLearned_afterABallCarriedSlowly() {
        // test_sceneryBesideTheRim_isNeverTheShotBall's painted ball and
        // shot, after a ball carried slowly along the floor for 12 s (1.3
        // diameters a second). Each place it passes looks still for a
        // moment, and those dozens of spots used to fill the store, so the
        // painted ball's own spot was dropped as soon as it formed and the
        // loose filter took it for the shot dropping beside the rim.
        let painted = ball(0.30, 0.62, size: 0.02)
        func y(_ s: Double) -> Double { 0.5 + 1.6 * s - 1.3333 * s * s }
        let scene: (Double) -> [CGRect] = { t in
            if t < 12 { return [self.ball(0.10 + 0.04 * t, 0.15)] }
            let s = t - 15.0
            guard s >= 0 else { return [painted] }
            let shot = s <= 0.3 || (s >= 0.6 && s <= 1.6) ? [self.ball(0.5, y(s))] : []
            return shot + [painted]
        }
        var tracker = ShotTracker()
        XCTAssertEqual(outcomes(run(&tracker, duration: 17.0, balls: scene)).map(\.result), [.make])
    }

    func test_sceneryOnlySeenInAShot_outlivesABallCarriedSlowly() {
        // A painted ball seen only during a shot (in the shot crop: 48
        // sightings, never a fixture), then a ball carried slowly in rows
        // for 24 s (1.8 diameters a second: ~7 places a second that each
        // look still), then a shot that goes unseen just after its start as
        // the painted ball comes back into view. The carried ball's places
        // must not push the painted ball out of the store before its 30 s:
        // forgotten, it is a new box at the moment the loose filter looks
        // for the shot ball, and is taken for the shot dropping beside the
        // rim.
        let painted = ball(0.30, 0.62, size: 0.02)
        func y(_ s: Double) -> Double { 0.5 + 1.6 * s - 1.3333 * s * s }
        let rowFrames = Int(16.0 * fps)
        let scene: (Double) -> [CGRect] = { t in
            let k = Int((t * self.fps).rounded())
            func at(_ start: Double) -> Double { Double(k - Int(start * self.fps)) / self.fps }
            let s1 = at(1), s2 = at(29)
            if s1 >= 0 && s1 <= 1.6 { return [self.ball(0.5, y(s1)), painted] }
            let carry = k - Int(4 * self.fps)
            if carry >= 0 && carry < Int(24 * self.fps) {
                let u = Double(carry % rowFrames) / self.fps
                return [self.ball(0.05 + 0.054 * u, 0.15 + 0.10 * Double(carry / rowFrames))]
            }
            guard s2 >= 0 else { return [] }
            let shot = s2 <= 0.3 || (s2 >= 0.6 && s2 <= 1.6) ? [self.ball(0.5, y(s2))] : []
            return shot + (s2 >= 0.4 ? [painted] : [])
        }
        var tracker = ShotTracker()
        XCTAssertEqual(outcomes(run(&tracker, duration: 31.0, balls: scene)).map(\.result), [.make, .make])
    }

    func test_aNewFixture_isLearned_withManySpotsRemembered() {
        // 60 places each seen still for a moment (remembered 30 s), then a
        // painted ball: a fixture after its 2 s, as with nothing before.
        var tracker = ShotTracker()
        var t = 0.0
        for i in 0..<60 {
            let spot = ball(0.05 + Double(i % 10) * 0.09, 0.05 + Double(i / 10) * 0.05, size: 0.02)
            for _ in 0..<5 { _ = tracker.update(balls: [spot], hoop: hoop, time: t); t += 1 / fps }
        }
        let painted = ball(0.93, 0.40, size: 0.02)
        for _ in 0..<75 { _ = tracker.update(balls: [painted], hoop: hoop, time: t); t += 1 / fps }
        XCTAssertTrue(tracker.isFixture(painted))
        XCTAssertFalse(tracker.isFixture(ball(0.05, 0.05, size: 0.02)), "seen for 0.17 s only")
    }

    func test_isFixture_onlyAfterTwoSecondsInPlace() {
        var tracker = ShotTracker()
        let painted = ball(0.2, 0.3)
        for k in 0..<40 { _ = tracker.update(balls: [painted], hoop: hoop, time: Double(k) / fps) }
        XCTAssertFalse(tracker.isFixture(painted), "1.3 s")
        for k in 40..<70 { _ = tracker.update(balls: [painted], hoop: hoop, time: Double(k) / fps) }
        XCTAssertTrue(tracker.isFixture(painted), "2.3 s")
        XCTAssertTrue(tracker.isFixture(painted.offsetBy(dx: 0.002, dy: 0.003)), "pixel jitter")
        XCTAssertFalse(tracker.isFixture(painted.offsetBy(dx: 0.02, dy: 0)), "a ball's width away")
    }

    func test_ballComingBackToOneSpot_isNotAFixture() {
        // Facing the shooter, each make hangs about the rim's spot for a
        // quarter of a second: seen there again and again, never for long.
        var tracker = ShotTracker()
        let atRim = ball(0.5, 0.75)
        var t = 0.0
        for _ in 0..<6 {
            for k in 0..<8 { _ = tracker.update(balls: [atRim], hoop: hoop, time: t + Double(k) / fps) }
            t += 0.8
        }
        XCTAssertFalse(tracker.isFixture(atRim))
    }

    func test_ballHeldStill_thenShot_isStillAShot() {
        // Held at the chest for 3 s (a free-throw routine), then shot: the
        // spot it was held at is ignored, the flight isn't.
        var tracker = ShotTracker()
        let events = run(&tracker, duration: 5.0) { t in
            if t < 3.0 { return [self.ball(0.5, 0.40)] }
            let s = t - 3.0
            return s <= 1.2 ? [self.ball(0.5, self.arcY(s))] : []
        }
        XCTAssertEqual(outcomes(events).map(\.result), [.make])
    }
}
