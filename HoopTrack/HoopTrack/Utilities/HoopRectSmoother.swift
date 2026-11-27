// HoopTrack/Utilities/HoopRectSmoother.swift
// Pure value-type EMA smoother for per-frame hoop bounding boxes, and the
// rules for which hoop is the one being shot at.
// Replaces the 10-frame-accumulation lock in the previous CourtCalibrationService.
//
// The app (CourtCalibrationService), shot-eval's replay and the simulator all
// feed it through `observe(_:at:)`, so they choose the same hoop.

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

nonisolated struct HoopRectSmoother: Sendable {

    enum State: Sendable, Equatable {
        /// No basket ever seen.
        case looking
        /// Recent basket detection; smoothedRect is current.
        case tracking
        /// No detection for longer than lostTimeoutSec. Last-known rect preserved.
        case lost
    }

    /// One frame's hoop box and the detector's confidence in it.
    struct Candidate: Sendable, Equatable {
        var rect: CGRect
        var confidence: Double
    }

    /// Exponential-moving-average factor. Higher = more responsive to new
    /// detections; lower = smoother but laggier. 0.4 keeps jitter low while
    /// reacting within ~3 frames to real phone movement at 60 fps.
    let alpha: Double

    /// How long since the last basket detection before transitioning to `lost`.
    /// 0.5 s covers a typical hand-over-lens occlusion without prematurely
    /// tearing down the known rect.
    let lostTimeoutSec: Double

    /// See HoopTrack.CV: boxes at `strongConfidence` count at once; weaker
    /// ones down to `weakConfidence` once they've held one place for
    /// `weakSettleSec`, and always keep the hoop being tracked.
    let strongConfidence: Double
    let weakConfidence: Double
    let weakSettleSec: Double
    /// After the hoop is lost, another hoop that was in view all along
    /// (a known other) is only taken after this long.
    let homeSec: Double

    private(set) var state: State = .looking
    private(set) var smoothedRect: CGRect?
    private var lastSeenTimestamp: Double = 0
    private var lostSince: Double?

    /// The hoop the player tapped. It's never swapped for another hoop
    /// automatically; reset() forgets it.
    private(set) var preferredRect: CGRect?
    /// Other hoops in view on the last frame (not the one tracked), for the
    /// player to tap if the app picked the wrong one.
    private(set) var others: [CGRect] = []
    /// Every other hoop seen while the hoop was tracked. Once the hoop is
    /// lost, one of these is a hoop nobody's shooting at (it was in view the
    /// whole time), so it waits `homeSec`; a box anywhere else means the
    /// phone moved, and the biggest is taken at once.
    private var knownOthers: [CGRect] = []
    private static let maxKnownOthers = 8

    /// A weak box being watched to see whether it stays put.
    private struct Settling: Sendable {
        var rect: CGRect
        var since: Double
        var lastSeen: Double
        var hits: Int
    }
    private var settling: [Settling] = []
    /// A weak box gone for longer than this starts settling again. Tiled
    /// search shows a given tile every other frame, so a rim inside one
    /// tile is seen ~15 times a second at 60 fps.
    private static let settleGapSec = 0.35

    init(alpha: Double = 0.4, lostTimeoutSec: Double = 0.5,
         strongConfidence: Double = Double(HoopTrack.CV.hoopConfidence),
         weakConfidence: Double = Double(HoopTrack.CV.hoopCandidateConfidence),
         weakSettleSec: Double = HoopTrack.CV.hoopSettleSec,
         homeSec: Double = HoopTrack.CV.hoopHomeSec) {
        self.alpha = alpha
        self.lostTimeoutSec = lostTimeoutSec
        self.strongConfidence = strongConfidence
        self.weakConfidence = weakConfidence
        self.weakSettleSec = weakSettleSec
        self.homeSec = homeSec
    }

    // MARK: - One frame

    /// Takes one frame's hoop boxes (possibly none) and moves the tracked
    /// hoop on. Which hoop:
    /// - while tracking, a box overlapping it, however weak;
    /// - once lost, a box where it was; else the biggest hoop that wasn't
    ///   in view while tracking (the phone moved), or after `homeSec` any
    ///   other hoop — never, if the player chose this one;
    /// - otherwise the player's hoop if it's in view, else the biggest —
    ///   the nearest hoop, the one the camera was set up for.
    mutating func observe(_ candidates: [Candidate], at timestamp: Double) {
        let valid = candidates.filter { $0.rect.width > 0 && $0.rect.height > 0 && $0.confidence >= weakConfidence }
        let accepted = settle(valid, at: timestamp)

        switch state {
        case .tracking:
            if let rect = choose(from: valid.map(\.rect)) {
                update(basketRect: rect, timestamp: timestamp)
            } else {
                updateNoDetection(timestamp: timestamp)
                if state == .lost { lostSince = timestamp }
            }
        case .lost:
            if let home = smoothedRect, let rect = Self.bestOverlap(valid.map(\.rect), with: home) {
                update(basketRect: rect, timestamp: timestamp)
            } else if preferredRect == nil {
                let known = knownOthers
                let new = accepted.filter { box in !known.contains { Self.overlap(box, $0) >= 0.2 } }
                if let rect = Self.biggest(new) {
                    // Somewhere it's never been seen: the picture moved.
                    knownOthers = []
                    update(basketRect: rect, timestamp: timestamp)
                } else if timestamp - (lostSince ?? timestamp) >= homeSec, let rect = Self.biggest(accepted) {
                    update(basketRect: rect, timestamp: timestamp)
                }
            }
        case .looking:
            let preferred = preferredRect.flatMap { Self.bestOverlap(accepted, with: $0) }
            if let rect = preferred ?? Self.biggest(accepted) {
                update(basketRect: rect, timestamp: timestamp)
            }
        }
        if state == .tracking { lostSince = nil }

        var seen: [CGRect] = []
        for rect in accepted where smoothedRect.map({ Self.overlap(rect, $0) < 0.2 }) ?? true {
            if !seen.contains(where: { Self.overlap($0, rect) >= 0.5 }) { seen.append(rect) }
        }
        others = seen
        if state == .tracking { remember(seen) }
    }

    private mutating func remember(_ hoops: [CGRect]) {
        for hoop in hoops {
            if let i = knownOthers.firstIndex(where: { Self.overlap($0, hoop) >= 0.5 }) {
                knownOthers[i] = hoop
            } else {
                knownOthers.append(hoop)
            }
        }
        if knownOthers.count > Self.maxKnownOthers { knownOthers.removeFirst(knownOthers.count - Self.maxKnownOthers) }
        // The tracked hoop isn't an "other" (a box that drifted onto it).
        if let current = smoothedRect { knownOthers.removeAll { Self.overlap($0, current) >= 0.2 } }
    }

    /// The player tapped this hoop: track it from now on.
    mutating func prefer(_ rect: CGRect, at timestamp: Double) {
        preferredRect = rect
        smoothedRect = rect
        state = .tracking
        lastSeenTimestamp = timestamp
        lostSince = nil
        settling = []
        others = []
        knownOthers = []
    }

    /// The boxes that count as hoops this frame: the strong ones, and weak
    /// ones that have held one place for `weakSettleSec`.
    private mutating func settle(_ valid: [Candidate], at t: Double) -> [CGRect] {
        settling.removeAll { t - $0.lastSeen > Self.settleGapSec }
        var accepted: [CGRect] = []
        for candidate in valid {
            if candidate.confidence >= strongConfidence {
                accepted.append(candidate.rect)
                continue
            }
            if let i = settling.indices.first(where: { Self.overlap(settling[$0].rect, candidate.rect) >= 0.3 }) {
                settling[i].rect = candidate.rect
                settling[i].lastSeen = t
                settling[i].hits += 1
                if settling[i].hits >= 3, t - settling[i].since >= weakSettleSec { accepted.append(candidate.rect) }
            } else {
                settling.append(Settling(rect: candidate.rect, since: t, lastSeen: t, hits: 1))
            }
        }
        return accepted
    }

    // MARK: - Building blocks

    /// Call when a basket detection is produced for the current frame.
    mutating func update(basketRect: CGRect, timestamp: Double) {
        let next: CGRect
        switch state {
        case .looking, .lost:
            // Fresh start — snap to the new rect rather than blending with
            // stale or nil state.
            next = basketRect
        case .tracking:
            next = ema(from: smoothedRect ?? basketRect, to: basketRect, alpha: alpha)
        }

        smoothedRect = next
        lastSeenTimestamp = timestamp
        state = .tracking
    }

    /// Call once per frame when no basket was detected.
    mutating func updateNoDetection(timestamp: Double) {
        guard state == .tracking else { return }
        if timestamp - lastSeenTimestamp > lostTimeoutSec {
            state = .lost
        }
    }

    mutating func reset() {
        state = .looking
        smoothedRect = nil
        lastSeenTimestamp = 0
        lostSince = nil
        preferredRect = nil
        settling = []
        others = []
        knownOthers = []
    }

    /// Which of this frame's hoop detections is the one being tracked.
    ///
    /// Gyms often have more than one basket in view. Taking the most
    /// confident box each frame made the smoother average two hoops into a
    /// box between them. Instead: while tracking, only a box overlapping the
    /// current one counts; otherwise (first sighting, or lost after the
    /// phone moved) take the biggest box.
    func choose(from candidates: [CGRect]) -> CGRect? {
        let valid = candidates.filter { $0.width > 0 && $0.height > 0 }
        if state == .tracking, let current = smoothedRect {
            return Self.bestOverlap(valid, with: current)
        }
        return Self.biggest(valid)
    }

    /// Intersection over union.
    static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        let w = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let h = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        guard w > 0, h > 0 else { return 0 }
        let inter = Double(w * h)
        let union = Double(a.width * a.height + b.width * b.height) - inter
        return union > 0 ? inter / union : 0
    }

    // MARK: - Private

    /// The box overlapping `rect` most, if it overlaps by at least 0.2.
    private static func bestOverlap(_ boxes: [CGRect], with rect: CGRect) -> CGRect? {
        let best = boxes.map { ($0, overlap($0, rect)) }.max { $0.1 < $1.1 }
        return best.flatMap { $0.1 >= 0.2 ? $0.0 : nil }
    }

    private static func biggest(_ boxes: [CGRect]) -> CGRect? {
        boxes.max { $0.width * $0.height < $1.width * $1.height }
    }

    private func ema(from a: CGRect, to b: CGRect, alpha: Double) -> CGRect {
        let blend: (Double, Double) -> Double = { old, new in (1 - alpha) * old + alpha * new }
        return CGRect(
            x:      blend(a.origin.x, b.origin.x),
            y:      blend(a.origin.y, b.origin.y),
            width:  blend(a.width,    b.width),
            height: blend(a.height,   b.height)
        )
    }
}
