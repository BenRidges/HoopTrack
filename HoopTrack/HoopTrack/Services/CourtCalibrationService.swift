// HoopTrack/Services/CourtCalibrationService.swift
// Tracks the rim per frame using the detector's hoop class, smoothed by
// HoopRectSmoother (EMA, 0.5 s lost timeout). Runs on the camera queue.

import AVFoundation
import CoreGraphics

nonisolated enum CalibrationState: Sendable, Equatable {
    /// No hoop has been seen yet.
    case looking
    /// Hoop is in frame and the smoother has a rect.
    case tracking(hoopRect: CGRect)
    /// Briefly lost — last-known rect stays usable as a fallback.
    case lost(lastKnownHoopRect: CGRect)

    var isTracking: Bool {
        if case .tracking = self { return true }
        return false
    }

    /// The live rect, or the last-known one during a short drop-out.
    var hoopRect: CGRect? {
        switch self {
        case .looking:         return nil
        case .tracking(let r): return r
        case .lost(let r):     return r
        }
    }
}

nonisolated final class CourtCalibrationService {

    private(set) var state: CalibrationState = .looking
    private var smoother: HoopRectSmoother

    init(smoother: HoopRectSmoother = HoopRectSmoother()) {
        self.smoother = smoother
    }

    /// Other hoops in view, for the player to pick from.
    var otherHoops: [CGRect] { smoother.others }

    /// No hoop held, or one chosen a moment ago that a bigger hoop could
    /// still replace: CVPipeline runs the tiled search meanwhile.
    var isSearching: Bool { smoother.isSearching }

    /// A shot the hoop vote follows at a hoop other than the one held, for
    /// CVPipeline to crop around (HoopRectSmoother.voteShot).
    var voteShot: (hoop: CGRect, ball: CGRect)? { smoother.voteShot }

    func reset() {
        smoother.reset()
        state = .looking
    }

    /// Called once per frame with that frame's hoop detections (may be
    /// empty) and its ball boxes, as the shot tracker gets them: until the
    /// player taps a hoop, the shots decide which one is held
    /// (HoopRectSmoother's shot vote).
    func updateBaskets(_ baskets: [BallDetection], balls: [CGRect], timestamp: CMTime) {
        smoother.observe(baskets.map { .init(rect: $0.boundingBox, confidence: Double($0.confidence)) },
                         balls: balls, at: CMTimeGetSeconds(timestamp))
        refreshState()
    }

    /// The player tapped this hoop.
    func prefer(_ rect: CGRect, timestamp: Double) {
        smoother.prefer(rect, at: timestamp)
        refreshState()
    }

    private func refreshState() {
        switch smoother.state {
        case .looking:  state = .looking
        case .tracking: state = .tracking(hoopRect: smoother.smoothedRect ?? .zero)
        case .lost:     state = .lost(lastKnownHoopRect: smoother.smoothedRect ?? .zero)
        }
    }
}
