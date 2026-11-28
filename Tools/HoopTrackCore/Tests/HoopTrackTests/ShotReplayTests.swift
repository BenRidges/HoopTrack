// ShotReplayTests.swift (package-only)
// Replays synthetic detection logs and checks the scoring maths.

import XCTest
@testable import HoopTrack
#if canImport(CoreGraphics)
import CoreGraphics
#endif

final class ShotReplayTests: XCTestCase {

    private let rim = [0.45, 0.70, 0.10, 0.10]

    /// A logged make: lob from y 0.40 through the hoop at x 0.5, starting at `start`.
    private func shotLog(start: Double, x: (Double) -> Double = { _ in 0.5 }) -> [DetectionLogEntry] {
        stride(from: 0.0, through: 1.6, by: 1.0 / 60).map { t in
            let y = 0.40 + 2.0 * t - 1.6667 * t * t
            let ball: [Double]? = t <= 1.2 ? [x(t) - 0.015, y - 0.0267, 0.03, 0.0533] : nil
            var entry = DetectionLogEntry(timestampSec: start + t,
                                          ballConfidence: ball == nil ? nil : 0.8,
                                          ballBox: ball, rimConfidence: 0.9, rimBox: rim, state: "idle")
            entry.balls = ball.map { [$0 + [0.8]] } ?? []
            return entry
        }
    }

    func test_replay_callsLoggedShots() {
        let log = shotLog(start: 0) + shotLog(start: 3, x: { 0.5 + 0.13 * $0 })
        let calls = ShotReplay.run(log)
        XCTAssertEqual(calls.map(\.result), [.make, .miss])
        XCTAssertEqual(calls.first?.time ?? 0, 0.96, accuracy: 0.05)
    }

    func test_replay_readsOlderLogsWithOnlyTheTopBall() {
        let log = shotLog(start: 0).map { entry -> DetectionLogEntry in
            var old = entry
            old.balls = nil
            return old
        }
        XCTAssertEqual(ShotReplay.run(log).map(\.result), [.make])
    }

    /// A make through the near hoop (`rim`) with a far basket in view. The far
    /// one is smaller but outscores the near one on the first frame and on
    /// every tenth frame after (often enough to hold a lock: the smoother
    /// gives up after 0.5 s).
    private func twoHoopLog(logEveryBasket: Bool) -> [DetectionLogEntry] {
        let far = [0.80, 0.60, 0.04, 0.04]
        let idle = stride(from: 0.0, to: 0.5, by: 1.0 / 60).map {
            DetectionLogEntry(timestampSec: $0, ballConfidence: nil, ballBox: nil,
                              rimConfidence: nil, rimBox: nil, state: "idle")
        }
        return (idle + shotLog(start: 0.5)).enumerated().map { i, entry in
            let baskets = i % 10 == 0 ? [far + [0.9], rim + [0.7]] : [rim + [0.9], far + [0.6]]
            var e = DetectionLogEntry(timestampSec: entry.timestampSec, ballConfidence: entry.ballConfidence,
                                      ballBox: entry.ballBox, rimConfidence: baskets[0][4],
                                      rimBox: Array(baskets[0].prefix(4)), state: entry.state)
            e.balls = entry.balls
            e.baskets = logEveryBasket ? baskets : nil
            return e
        }
    }

    func test_replay_choosesAmongEveryLoggedBasket_likeTheLiveSmoother() {
        let log = twoHoopLog(logEveryBasket: true)

        // CourtCalibrationService.updateBaskets: every basket, every frame.
        var live = HoopRectSmoother()
        for entry in log {
            let all = (entry.baskets ?? []).map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
            if let rect = live.choose(from: all) {
                live.update(basketRect: rect, timestamp: entry.timestampSec)
            } else {
                live.updateNoDetection(timestamp: entry.timestampSec)
            }
        }
        let near = CGRect(x: rim[0], y: rim[1], width: rim[2], height: rim[3])
        XCTAssertGreaterThan(HoopRectSmoother.overlap(live.smoothedRect ?? .zero, near), 0.9,
                             "the live smoother takes the bigger, nearer hoop")

        // The replay sees the same candidates, so it follows the same hoop
        // and makes the call the shot through it deserves.
        XCTAssertEqual(ShotReplay.hoops(in: log[0]).count, 2)
        let nearOnly = log.map { entry -> DetectionLogEntry in
            var e = entry
            e.baskets = [rim + [0.9]]
            return e
        }
        XCTAssertEqual(ShotReplay.run(log), ShotReplay.run(nearOnly))
        XCTAssertEqual(ShotReplay.run(log).map(\.result), [.make])
    }

    func test_replay_olderLogs_fallBackToTheTopBasket() {
        // Before every basket was logged only `rb` was there: the replay
        // sees the far hoop on top on the first frame and takes it, then the
        // bigger near hoop on the next and moves to it while the choice is
        // still provisional (HoopRectSmoother.searchSec).
        let log = twoHoopLog(logEveryBasket: false)
        XCTAssertEqual(ShotReplay.hoops(in: log[0]), [CGRect(x: 0.80, y: 0.60, width: 0.04, height: 0.04)])
        XCTAssertEqual(ShotReplay.run(log).map(\.result), [.make])
    }

    func test_replay_logEndingWhileACallWaitsForTheNet_stillCountsIt() {
        // A graze (unsure miss) and the session ends 0.3 s later, inside the
        // net check's wait. CVPipeline.stop() hands the call to the session
        // (settled with the footage there is); the replay flushes it the same
        // way at the end of the log.
        let log = shotLog(start: 0, x: { 0.5 + 0.08 * $0 }).filter { $0.timestampSec <= 1.25 }
        let calls = ShotReplay.run(log)
        XCTAssertEqual(calls.map(\.result), [.miss])
        XCTAssertLessThan(calls[0].confidence, 0.9, "an unsure call, so it was still held when the log ended")
    }

    // MARK: Weak hoops, turns and picks

    func test_hoopCandidates_carryTheirConfidence_olderLogsCountAsSure() {
        let unrated = DetectionLogEntry(timestampSec: 0, ballConfidence: nil, ballBox: nil,
                                        rimConfidence: nil, rimBox: rim, state: "idle")
        XCTAssertEqual(ShotReplay.hoopCandidates(in: unrated).map(\.confidence), [1])
        var entry = DetectionLogEntry(timestampSec: 0, ballConfidence: nil, ballBox: nil,
                                      rimConfidence: 0.7, rimBox: rim, state: "idle")
        XCTAssertEqual(ShotReplay.hoopCandidates(in: entry).map(\.confidence), [0.7])
        entry.baskets = [rim + [0.8], [0.1, 0.6, 0.05, 0.05, 0.3], [0.2, 0.2, 0.05, 0.05]]
        XCTAssertEqual(ShotReplay.hoopCandidates(in: entry).map(\.confidence), [0.8, 0.3, 1])
    }

    func test_applyHoopEvents_turnRestartsTheSearch_pickPrefersTheHoop() {
        let near = CGRect(x: rim[0], y: rim[1], width: rim[2], height: rim[3])
        let far = CGRect(x: 0.1, y: 0.6, width: 0.04, height: 0.04)
        var smoother = HoopRectSmoother()
        smoother.observe([.init(rect: near, confidence: 0.9)], at: 0)
        var entry = DetectionLogEntry(timestampSec: 1, ballConfidence: nil, ballBox: nil,
                                      rimConfidence: nil, rimBox: nil, state: "idle")
        XCTAssertNil(ShotReplay.applyHoopEvents(of: entry, to: &smoother))
        XCTAssertEqual(smoother.state, .tracking)

        entry.reoriented = true
        XCTAssertEqual(ShotReplay.applyHoopEvents(of: entry, to: &smoother), .reoriented)
        XCTAssertEqual(smoother.state, .looking)

        entry.reoriented = nil
        entry.hoopPick = [0.1, 0.6, 0.04, 0.04]
        XCTAssertEqual(ShotReplay.applyHoopEvents(of: entry, to: &smoother), .picked)
        XCTAssertEqual(smoother.preferredRect, far)
        XCTAssertEqual(smoother.smoothedRect, far)
    }

    /// A make through `rim` with a bigger hoop (a decoy) in view the whole
    /// time, so the smoother takes the decoy unless the player picks `rim`.
    private func decoyLog(pickAt: Double?) -> [DetectionLogEntry] {
        let decoy = [0.03, 0.50, 0.16, 0.13]
        let idle = stride(from: 0.0, to: 0.5, by: 1.0 / 60).map {
            DetectionLogEntry(timestampSec: $0, ballConfidence: nil, ballBox: nil,
                              rimConfidence: nil, rimBox: nil, state: "idle")
        }
        return (idle + shotLog(start: 0.5)).map { entry in
            var e = entry
            e.baskets = [decoy + [0.9], rim + [0.9]]
            if let pickAt, abs(e.timestampSec - pickAt) < 1e-6 { e.hoopPick = rim }
            return e
        }
    }

    func test_replay_followsThePlayersPick() {
        XCTAssertNotEqual(ShotReplay.run(decoyLog(pickAt: nil)).map(\.result), [.make],
                          "without a pick the bigger hoop is tracked")
        XCTAssertEqual(ShotReplay.run(decoyLog(pickAt: 0.2)).map(\.result), [.make])
    }

    func test_replay_turnBeforeAShot_findsTheHoopAgain() {
        let log = shotLog(start: 0.5).enumerated().map { i, entry in
            var e = entry
            if i == 0 { e.reoriented = true }
            return e
        }
        XCTAssertEqual(ShotReplay.run(log).map(\.result), [.make])
    }

    // MARK: Pauses (known from cv-replay --pause or shot-eval --pause)

    func test_replay_pause_dropsTheShotInTheAir_asTheAppDoes() {
        // Paused 0.5–1.0 s into a make: the app logs nothing while paused and
        // resets the tracker on its first paused frame.
        let log = shotLog(start: 0).filter { !(0.5...1.0).contains($0.timestampSec) }
        XCTAssertEqual(ShotReplay.run(log, pauses: [0.5...1.0]), [])
    }

    func test_replay_pause_settlesTheCallWaitingForTheNet_once() {
        // A graze, then a pause 0.2 s later and a quiet second after it.
        let shot = shotLog(start: 0, x: { 0.5 + 0.08 * $0 }).filter { $0.timestampSec <= 1.15 }
        let after = stride(from: 3.0, through: 4.0, by: 1.0 / 60).map {
            DetectionLogEntry(timestampSec: $0, ballConfidence: nil, ballBox: nil, rimConfidence: 0.9,
                              rimBox: rim, state: "idle")
        }
        let calls = ShotReplay.run(shot + after, pauses: [1.2...2.9])
        XCTAssertEqual(calls.map(\.result), [.miss])
        XCTAssertLessThan(calls[0].confidence, 0.9)
    }

    func test_pauseClock_reportsWhenAPauseBegan_andSkipsPausedEntries() {
        var clock = ShotReplay.PauseClock([1.0...2.0, 5.0...6.0])
        XCTAssertNil(clock.step(to: 0.5).began)
        let afterFirst = clock.step(to: 2.5)
        XCTAssertEqual(afterFirst.began, 1.0)
        XCTAssertFalse(afterFirst.inside)
        let inSecond = clock.step(to: 5.5)
        XCTAssertEqual(inSecond.began, 5.0)
        XCTAssertTrue(inSecond.inside)
        let stillInSecond = clock.step(to: 5.8)
        XCTAssertNil(stillInSecond.began)
        XCTAssertTrue(stillInSecond.inside)
        XCTAssertEqual(clock.step(to: 7).inside, false)
    }

    func test_replay_netSwingRescuesABallLostAtTheRim() {
        // Off-centre and lost just above the rim (behind it, say), then the net jumps.
        let log = stride(from: 0.0, through: 2.0, by: 1.0 / 60).map { t -> DetectionLogEntry in
            let y = 0.40 + 2.0 * t - 1.6667 * t * t
            let ball: [Double]? = t <= 0.85 ? [0.57 - 0.015, y - 0.0267, 0.03, 0.0533] : nil
            var entry = DetectionLogEntry(timestampSec: t,
                                          ballConfidence: ball == nil ? nil : 0.8,
                                          ballBox: ball, rimConfidence: 0.9, rimBox: rim, state: "idle")
            entry.balls = ball.map { [$0 + [0.8]] } ?? []
            entry.netActivity = t >= 0.95 && t <= 1.6 ? 0.06 : 0.01
            return entry
        }
        XCTAssertEqual(ShotReplay.run(log, netCheck: false).map(\.result), [.miss])
        let calls = ShotReplay.run(log)
        XCTAssertEqual(calls.map(\.result), [.make])
        XCTAssertLessThan(calls[0].confidence, HoopTrack.CV.lowConfidence)
        XCTAssertEqual(calls[0].time, 0.85, accuracy: 0.02)
    }

    func test_replay_parsesJSONL() throws {
        let text = try shotLog(start: 0).map { try $0.jsonLine() }.joined() + "garbage line\n"
        XCTAssertEqual(ShotReplay.entries(fromJSONL: text).count, shotLog(start: 0).count)
    }

    func test_score_countsEveryKindOfError() {
        let calls = [
            ShotReplay.Call(time: 1.0, result: .make, confidence: 0.9),   // right
            ShotReplay.Call(time: 5.1, result: .make, confidence: 0.7),   // was a miss
            ShotReplay.Call(time: 20, result: .miss, confidence: 0.4),    // nothing there
        ]
        let labels = [
            ShotEvaluation.Label(time: 1.2, result: .make),
            ShotEvaluation.Label(time: 5.0, result: .miss),
            ShotEvaluation.Label(time: 9.0, result: .make),               // never called
        ]
        let report = ShotEvaluation.score(calls: calls, labels: labels)
        XCTAssertEqual(report.matched, 2)
        XCTAssertEqual(report.correct, 1)
        XCTAssertEqual(report.missesCalledMake, 1)
        XCTAssertEqual(report.makesCalledMiss, 0)
        XCTAssertEqual(report.phantomShots, 1)
        XCTAssertEqual(report.missedShots, 1)
        XCTAssertEqual(report.detectionRate, 2.0 / 3.0, accuracy: 1e-9)
    }

    func test_score_pairsClosestFirst() {
        // Two calls near one label: the closer one gets it.
        let calls = [ShotReplay.Call(time: 2.0, result: .miss, confidence: 0.9),
                     ShotReplay.Call(time: 2.9, result: .make, confidence: 0.9)]
        let report = ShotEvaluation.score(calls: calls, labels: [.init(time: 3.0, result: .make)])
        XCTAssertEqual(report.correct, 1)
        XCTAssertEqual(report.phantomShots, 1)
    }

    func test_labelsCSV() {
        let csv = """
        seconds,result
        # warm-up
        12.5, make
        20,x

        31.25,MISS
        40,maybe
        """
        XCTAssertEqual(ShotEvaluation.labels(fromCSV: csv),
                       [.init(time: 12.5, result: .make), .init(time: 20, result: .miss),
                        .init(time: 31.25, result: .miss)])
    }
}
