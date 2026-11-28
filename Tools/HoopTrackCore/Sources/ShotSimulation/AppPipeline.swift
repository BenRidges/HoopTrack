// AppPipeline.swift
// What CVPipeline.process does with each frame, minus AVFoundation: the
// hoop smoother (CourtCalibrationService), the tracker, NetWatch and
// NetCheck, in the same order, writing the same DetectionLogEntry.
//
// The simulator needs it because detection depends on the tracker's state:
// while a shot is in flight the app detects in a crop around the hoop and
// the ball (DetectionRegion), and NetWatch aims at the hoop the tracker has
// locked. Running the app's own types in the loop keeps the generated log
// faithful to what a phone would have written.

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
@testable import HoopTrack

extension Box {
    var cgRect: CGRect { CGRect(x: minX, y: minY, width: width, height: height) }
    init(_ r: CGRect) { self.init(minX: Double(r.minX), minY: Double(r.minY), width: Double(r.width), height: Double(r.height)) }
}

/// Where to detect between shots, once the hoop is held (footage-replay and
/// shot-sim compare these; the app does `.guarded`, or `.full` with
/// HoopTrack.CV.idleHoopTile off).
enum IdleRegion: String, Sendable, CaseIterable {
    /// The whole frame, every frame.
    case full
    /// The search tile that holds the hoop, every frame (2x the pixels).
    case hoopTile = "hoop-tile"
    /// The full frame and the hoop's tile in turn.
    case alternate
    /// The full frame and each search tile in turn (as while searching).
    case cycle
    /// As `alternate`, but the full frame whenever a ball in play is not
    /// well inside the hoop's tile (DetectionRegion.idleTile, BallsInPlay).
    case guarded

    /// What the app does.
    static let app: IdleRegion = HoopTrack.CV.idleHoopTile ? .guarded : .full
}

struct AppPipeline {
    private(set) var tracker: ShotTracker
    private var smoother: HoopRectSmoother
    private var net = NetWatch()
    private var check = NetCheck<Void>()
    /// CVPipeline.searchIndex: frames detected while the hoop is being chosen.
    private var searchIndex = 0
    /// CVPipeline.voteIndex: frames while the hoop vote follows a shot.
    private var voteIndex = 0
    let frameWidth: Double
    let frameHeight: Double
    /// HoopTrack.CV.tiledHoopSearch / focusDuringShots, switchable to
    /// compare (footage-replay).
    let tiledSearch: Bool
    let focusDuringShots: Bool
    let idleRegion: IdleRegion
    /// Crop around the hoop vote's shots (CVPipeline does with focusDuringShots).
    let voteCrop: Bool
    /// CVPipeline.idleIndex and inPlay.
    private var idleIndex = 0
    private var inPlay = BallsInPlay()
    /// CVPipeline.isHot: the phone is hot, so the app detects on every other
    /// camera frame only. The caller drops those frames (as CVPipeline does,
    /// before choosing the region; Simulator for a thermal scenario,
    /// footage-replay --hot); this only changes the region chosen on the
    /// frames that remain: with `idleTileWhenHot` off, `.guarded` uses the
    /// full frame between shots.
    var isHot = false
    /// HoopTrack.CV.idleHoopTileWhenHot, switchable to compare
    /// (footage-replay --hot-tiles / --hot-full).
    let idleTileWhenHot: Bool
    /// A pick to log on the next frame (CVPipeline.logHoopPick).
    private var pendingPick: CGRect?
    private var lastTime: Double?
    /// Calls as the app would have published them (after the net check).
    private(set) var published: [ShotReplay.Call] = []

    init(aspect: Double = 16.0 / 9.0, frameWidth: Double = 1280, frameHeight: Double = 720,
         smoother: HoopRectSmoother = HoopRectSmoother(),
         tiledSearch: Bool = HoopTrack.CV.tiledHoopSearch,
         focusDuringShots: Bool = HoopTrack.CV.focusDuringShots,
         idleRegion: IdleRegion = .app, voteCrop: Bool = true,
         idleTileWhenHot: Bool = HoopTrack.CV.idleHoopTileWhenHot) {
        tracker = ShotTracker(aspect: aspect)
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.smoother = smoother
        self.tiledSearch = tiledSearch
        self.focusDuringShots = focusDuringShots
        self.idleRegion = idleRegion
        self.voteCrop = voteCrop
        self.idleTileWhenHot = idleTileWhenHot
    }

    /// The hoop as CourtCalibrationService reports it (last-known while lost).
    var calibratedHoop: CGRect? { smoother.state == .looking ? nil : smoother.smoothedRect }
    var hoopState: HoopRectSmoother.State { smoother.state }
    /// The other hoops the app would offer as tap targets.
    var otherHoops: [CGRect] { smoother.others }
    /// HoopRectSmoother's shot vote so far.
    var shotCounts: [(rect: CGRect, shots: Int)] { smoother.shotCounts }
    var hoopConfirmedByShots: Bool { smoother.confirmedByShots }

    /// CVPipeline.preferHoop: the player tapped this hoop.
    mutating func preferHoop(_ rect: CGRect) {
        smoother.prefer(rect, at: lastTime ?? 0)
        tracker.reset()
        inPlay.reset()
        pendingPick = rect
    }

    /// CVPipeline.focusRegion: a crop while a shot is in flight; on every
    /// other frame, a crop around a shot the hoop vote follows at another
    /// hoop (full frames between); otherwise, while the hoop is being chosen,
    /// a search tile on every other frame; between shots, per `idleRegion`.
    mutating func region() -> CGRect? {
        if focusDuringShots, let ball = tracker.shotBallBox, let hoop = calibratedHoop {
            return DetectionRegion.around(hoop: hoop, ball: ball, frameWidth: frameWidth, frameHeight: frameHeight)
        }
        // A shot the hoop vote follows at another hoop (also when hot).
        let voteShot = focusDuringShots && voteCrop ? smoother.voteShot : nil
        if let shot = voteShot {
            voteIndex &+= 1
            if voteIndex % 2 == 1,
               let crop = DetectionRegion.around(hoop: shot.hoop, ball: shot.ball, frameWidth: frameWidth, frameHeight: frameHeight) {
                return crop
            }
        }
        if tiledSearch, smoother.isSearching, voteShot == nil {
            searchIndex &+= 1
            return DetectionRegion.searchTile(frame: searchIndex, frameWidth: frameWidth, frameHeight: frameHeight)
        }
        guard let hoop = calibratedHoop else { return nil }
        if idleRegion == .guarded {
            // As CVPipeline: only with the hoop held, never mid-shot, not on
            // the frames between the vote's crops, and when hot only with
            // idleTileWhenHot.
            guard !isHot || idleTileWhenHot, voteShot == nil,
                  !smoother.isSearching, !tracker.isTrackingShot else { return nil }
            idleIndex &+= 1
            return DetectionRegion.idleTile(frame: idleIndex, hoop: hoop, balls: inPlay.balls,
                                            frameWidth: frameWidth, frameHeight: frameHeight)
        }
        idleIndex &+= 1
        switch idleRegion {
        case .full, .guarded:
            return nil
        case .hoopTile:
            return hoopTile(hoop)
        case .alternate:
            return idleIndex % 2 == 1 ? hoopTile(hoop) : nil
        case .cycle:
            return DetectionRegion.searchTile(frame: idleIndex, frameWidth: frameWidth, frameHeight: frameHeight)
        }
    }

    /// The search tile whose centre is nearest the hoop's.
    private func hoopTile(_ hoop: CGRect) -> CGRect? {
        DetectionRegion.hoopTile(hoop: hoop, frameWidth: frameWidth, frameHeight: frameHeight)
    }

    /// The hoop NetWatch should sample under this frame.
    var netHoop: CGRect? { tracker.lockedHoop ?? check.heldHoop ?? calibratedHoop }

    /// One processed frame. `luma` renders brightness at NetWatch's grid
    /// points (nil = couldn't read the frame).
    mutating func process(time: Double, scene: SceneDetections, region: CGRect?,
                          luma: ([CGPoint]) -> [UInt8]?) -> DetectionLogEntry {
        lastTime = time
        // CourtCalibrationService.updateBaskets
        let balls = scene.balls.map { $0.box.cgRect }
        smoother.observe(scene.baskets.map { .init(rect: $0.box.cgRect, confidence: $0.confidence) },
                         balls: balls, at: time)

        // watchNet (before the tracker, as in the app)
        let points = net.aim(at: netHoop, aspect: tracker.aspect)
        let activity = net.observe(points.isEmpty ? nil : luma(points), at: time)

        let event = tracker.update(balls: balls, hoop: calibratedHoop, time: time)
        inPlay.update(tracker.ballsInPlay, at: time, aspect: tracker.aspect)
        var calls: [NetCheck<Void>.Call] = []
        switch event {
        case .started:
            if let call = check.flush(meter: net.meter) { calls.append(call) }
        case .resolved(let outcome):
            calls += check.submit(outcome, context: (), now: time, meter: net.meter)
        case nil:
            if let call = check.due(now: time, meter: net.meter) { calls.append(call) }
        }
        for call in calls {
            published.append(ShotReplay.Call(time: call.outcome.rimArrivalTime ?? call.outcome.lastSeenTime,
                                             result: call.result, confidence: call.confidence))
        }

        // logTelemetry
        let top = scene.balls.first, basket = scene.baskets.first
        var entry = DetectionLogEntry(timestampSec: time,
                                      ballConfidence: top.map(\.confidence),
                                      ballBox: top.map(\.box.array),
                                      rimConfidence: basket.map(\.confidence),
                                      rimBox: basket.map(\.box.array),
                                      state: tracker.isTrackingShot ? "tracking" : "idle")
        entry.balls = scene.balls.map { $0.box.array + [$0.confidence] }
        entry.baskets = scene.baskets.map { $0.box.array + [$0.confidence] }
        entry.region = region.map { Box($0).array }
        switch event {
        case .started:
            entry.event = "start"
        case .resolved(let outcome):
            entry.event = outcome.result == .make ? "make" : "miss"
            entry.eventConfidence = outcome.confidence
        case nil:
            break
        }
        entry.netActivity = activity
        if let pick = pendingPick {
            entry.hoopPick = Box(pick).array
            pendingPick = nil
        }
        if let last = calls.last {
            entry.checkedEvent = last.result == .make ? "make" : "miss"
            entry.checkedConfidence = last.confidence
        }
        return entry
    }

    /// A frame with nothing usable (the phone being moved).
    mutating func blank(time: Double) -> DetectionLogEntry {
        // The camera keeps delivering frames while the phone moves, and
        // CVPipeline picks a region for each (the search tiles, once lost).
        let region = region()
        return process(time: time, scene: SceneDetections(balls: [], baskets: [], views: []), region: region,
                       luma: { _ in nil })
    }

    /// End of the recording: anything still held is settled with the
    /// footage there is and published, as CVPipeline.stop() hands it to the
    /// session.
    mutating func finish() {
        if let call = check.flush(meter: net.meter) {
            published.append(ShotReplay.Call(time: call.outcome.rimArrivalTime ?? call.outcome.lastSeenTime,
                                             result: call.result, confidence: call.confidence))
        }
    }
}
