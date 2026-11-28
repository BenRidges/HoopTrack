// ReplayTrace.swift
// ShotReplay.run (what shot-eval does), step for step, but keeping what
// cv-replay needs to line its calls up with the live delegate's and to
// draw the shot strips: the frame each call was published on, the
// tracker's full outcome (release time, rim arrival), the smoothed hoop
// and the tracked shot ball on every frame.
//
// It must agree exactly with ShotReplay.run; cv-replay checks that on
// every run and says so if it doesn't (that would be a bug here, not in
// the app).

import CoreGraphics
import Foundation
@testable import HoopTrack

enum ReplayTrace {

    struct Frame {
        let t: Double
        /// Smoothed hoop the tracker saw (nil while looking).
        let hoop: CGRect?
        /// 0 looking, 1 tracking, 2 lost.
        let hoopKind: Int
        /// The tracker's shot ball after this frame (nil between shots).
        let shotBall: CGRect?
        let event: ShotTracker.Event?
    }

    struct Call {
        /// As ShotReplay.Call: rim arrival, else when the ball was last seen.
        let time: Double
        let result: ShotResult
        let confidence: Double
        /// Log time of the frame it was published on; nil for the final
        /// flush after the last frame.
        let publishedAt: Double?
        let publishedEntry: Int?
        let outcome: ShotTracker.Outcome

        var replayCall: ShotReplay.Call { ShotReplay.Call(time: time, result: result, confidence: confidence) }
    }

    static func run(_ entries: [DetectionLogEntry],
                    aspect: Double = 16.0 / 9.0,
                    tuning: ShotTracker.Tuning = ShotTracker.Tuning(),
                    netCheck useNet: Bool = true,
                    pauses: [ClosedRange<Double>] = []) -> (calls: [Call], frames: [Frame]) {
        var tracker = ShotTracker(aspect: aspect, tuning: tuning)
        var smoother = HoopRectSmoother()
        var meter = NetMotionMeter()
        var check = NetCheck<Void>()
        var pauseClock = ShotReplay.PauseClock(pauses)
        var hoopEvents = ShotReplay.HoopEvents()
        var calls: [Call] = []
        var frames: [Frame] = []

        func add(_ call: NetCheck<Void>.Call, at index: Int?, t: Double?) {
            calls.append(Call(time: call.outcome.rimArrivalTime ?? call.outcome.lastSeenTime,
                              result: call.result, confidence: call.confidence,
                              publishedAt: t, publishedEntry: index, outcome: call.outcome))
        }

        let sorted = entries.sorted(by: { $0.timestampSec < $1.timestampSec })
        for (index, entry) in sorted.enumerated() {
            let t = entry.timestampSec
            let pause = pauseClock.step(to: t)
            if let start = pause.began {
                // Published on the first paused frame, which isn't logged.
                tracker.reset()
                if let call = check.flush(meter: meter) { add(call, at: index, t: start) }
                meter.reset()
            }
            if pause.inside {
                // Not processed by the app; kept so frames line up with
                // entries. A turn or pick logged on it still happened.
                _ = hoopEvents.apply(entry, to: &smoother)
                frames.append(Frame(t: t, hoop: nil, hoopKind: -1, shotBall: nil, event: nil))
                continue
            }
            switch hoopEvents.apply(entry, to: &smoother) {
            case .reoriented:
                tracker.reset()
                if let call = check.flush(meter: meter) { add(call, at: index, t: t) }
                meter.reset()
            case .picked:
                tracker.reset()
            case nil:
                break
            }
            let frameBalls = ShotReplay.balls(in: entry)
            smoother.observe(ShotReplay.hoopCandidates(in: entry), balls: frameBalls, at: t)
            let hoop = smoother.state == .looking ? nil : smoother.smoothedRect

            if useNet, let activity = entry.netActivity {
                meter.record(activity, at: t)
            } else {
                meter.reset()
            }

            let event = tracker.update(balls: frameBalls, hoop: hoop, time: t)
            switch event {
            case .started:
                if let call = check.flush(meter: meter) { add(call, at: index, t: t) }
            case .resolved(let outcome):
                check.submit(outcome, context: (), now: t, meter: meter).forEach { add($0, at: index, t: t) }
            case nil:
                if let call = check.due(now: t, meter: meter) { add(call, at: index, t: t) }
            }
            let kind: Int
            switch smoother.state {
            case .looking:  kind = 0
            case .tracking: kind = 1
            case .lost:     kind = 2
            }
            frames.append(Frame(t: t, hoop: hoop, hoopKind: kind, shotBall: tracker.shotBallBox, event: event))
        }
        // Held at the end of the log: the app settled it on its first paused
        // frame if a pause ran to the end, else stop() handed it back.
        let lastT = sorted.last?.timestampSec ?? -.infinity
        let tailPause = pauses.map(\.lowerBound).filter { $0 > lastT }.min()
        if let call = check.flush(meter: meter) { add(call, at: tailPause == nil ? nil : sorted.count - 1, t: tailPause) }
        return (calls, frames)
    }
}
