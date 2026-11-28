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
    /// For this long after a hoop is chosen automatically, a clearly bigger
    /// one replaces it (see `isSearching`).
    let searchSec: Double

    private(set) var state: State = .looking
    private(set) var smoothedRect: CGRect?
    private var lastSeenTimestamp: Double = 0
    private var lostSince: Double?
    /// The last frame observed, to notice a gap (a pause, the camera
    /// interrupted): time nobody could see isn't counted against a hoop.
    private var lastObserved: Double?
    /// Until when an automatic choice can still give way to a bigger hoop.
    private var provisionalUntil: Double?

    /// The hoop the player tapped. It's never swapped for another hoop
    /// automatically; reset() forgets it.
    private(set) var preferredRect: CGRect?

    /// A hoop in view other than the tracked one: when it was last seen,
    /// and on how many frames.
    private struct Seen: Sendable {
        var rect: CGRect
        var lastSeen: Double
        var sightings = 1
    }
    /// Other hoops seen in the last `otherHoldSec`. Held across frames: a
    /// search tile shows only part of the picture, and a weak box can drop
    /// out for a frame, so one frame's boxes would make the list blink.
    private var recentOthers: [Seen] = []
    private static let otherHoldSec = 0.6
    /// Every other hoop seen while the hoop was tracked. Once the hoop is
    /// lost, one of these is a hoop nobody's shooting at (it was in view the
    /// whole time), so it waits `homeSec`; a box anywhere else means the
    /// phone moved, and the biggest is taken at once.
    private var knownOthers: [CGRect] = []
    private static let maxKnownOthers = 8

    /// A weak box being watched to see whether it stays put.
    private struct Settling: Sendable {
        /// Where it was first seen: it has to stay there, not just move a
        /// little each frame.
        var anchor: CGRect
        var rect: CGRect
        var since: Double
        var lastSeen: Double
        var hits: Int
    }
    private var settling: [Settling] = []
    /// A weak box gone for longer than this starts settling again. Tiled
    /// search shows a given tile every sixth frame, so a rim inside one
    /// tile is seen ~10 times a second at 60 fps.
    private static let settleGapSec = 0.35
    /// A frame this long after the previous one follows a gap.
    private static let gapSec = 0.5
    /// A hoop this many times the area of the chosen one replaces it while
    /// the choice is provisional (jitter and partial boxes never do)...
    private static let biggerFactor = 1.25
    /// ...once it's been seen on this many frames: one stray box mustn't
    /// take the hoop away. A near rim found by the tiled search turns up in
    /// its tile every sixth frame, so this takes ~0.2 s of the second.
    private static let takeoverSightings = 3

    init(alpha: Double = 0.4, lostTimeoutSec: Double = 0.5,
         strongConfidence: Double = Double(HoopTrack.CV.hoopConfidence),
         weakConfidence: Double = Double(HoopTrack.CV.hoopCandidateConfidence),
         weakSettleSec: Double = HoopTrack.CV.hoopSettleSec,
         homeSec: Double = HoopTrack.CV.hoopHomeSec,
         searchSec: Double = HoopTrack.CV.hoopSearchSec) {
        self.alpha = alpha
        self.lostTimeoutSec = lostTimeoutSec
        self.strongConfidence = strongConfidence
        self.weakConfidence = weakConfidence
        self.weakSettleSec = weakSettleSec
        self.homeSec = homeSec
        self.searchSec = searchSec
    }

    /// Other hoops in view (not the one tracked), for the player to tap if
    /// the app picked the wrong one.
    var others: [CGRect] { recentOthers.map(\.rect) }

    /// Still choosing: no hoop held, or one chosen automatically a moment
    /// ago that a bigger hoop could still replace. CVPipeline keeps the tiled
    /// search running meanwhile, so a near rim that only scores as a hoop
    /// when zoomed in gets its chance before the choice settles.
    var isSearching: Bool { state != .tracking || provisionalUntil != nil }

    // MARK: - One frame

    /// Takes one frame's hoop boxes (possibly none) and moves the tracked
    /// hoop on. Which hoop:
    /// - first the biggest; for `searchSec` after an automatic choice a hoop
    ///   clearly bigger than it takes over (the near hoop, found by the
    ///   zoomed search or once a weak box has settled);
    /// - while tracking, a box overlapping it, however weak;
    /// - once lost, a box where it was; else the biggest hoop that wasn't
    ///   in view while tracking (the phone moved), or after `homeSec` any
    ///   other hoop — never, if the player chose this one.
    mutating func observe(_ candidates: [Candidate], at timestamp: Double) {
        skipGap(before: timestamp)
        let valid = candidates.filter { $0.rect.width > 0 && $0.rect.height > 0 && $0.confidence >= weakConfidence }
        let accepted = settle(valid, at: timestamp)

        switch state {
        case .tracking:
            if let until = provisionalUntil, timestamp >= until { provisionalUntil = nil }
            if provisionalUntil != nil, let current = smoothedRect,
               let bigger = Self.biggest(accepted.filter { box in
                   Self.overlap(box, current) < 0.2 && Self.area(box) >= Self.biggerFactor * Self.area(current)
                       && seenBefore(box) >= Self.takeoverSightings - 1
               }) {
                // Snap, as for any new hoop. The one it replaces is still in
                // view: an other hoop now.
                recentOthers.append(Seen(rect: current, lastSeen: timestamp))
                knownOthers.append(current)
                smoothedRect = bigger
                lastSeenTimestamp = timestamp
            } else if let rect = choose(from: valid.map(\.rect)) {
                update(basketRect: rect, timestamp: timestamp)
            } else {
                updateNoDetection(timestamp: timestamp)
                if state == .lost {
                    lostSince = timestamp
                    provisionalUntil = nil
                }
            }
        case .lost:
            if let home = smoothedRect, let rect = Self.bestOverlap(valid.map(\.rect), with: home) {
                update(basketRect: rect, timestamp: timestamp)
            } else if preferredRect == nil {
                let known = knownOthers
                let new = accepted.filter { box in !known.contains { Self.overlap(box, $0) >= 0.2 } }
                if let rect = Self.biggest(new) {
                    // Somewhere no hoop was seen before: the picture moved.
                    knownOthers = []
                    choose(rect, at: timestamp)
                } else if timestamp - (lostSince ?? timestamp) >= homeSec, let rect = Self.biggest(accepted) {
                    choose(rect, at: timestamp)
                }
            }
        case .looking:
            if let rect = Self.biggest(accepted) { choose(rect, at: timestamp) }
        }
        if state == .tracking { lostSince = nil }
        updateOthers(accepted, at: timestamp)
    }

    /// The player tapped this hoop: track it from now on.
    mutating func prefer(_ rect: CGRect, at timestamp: Double) {
        preferredRect = rect
        smoothedRect = rect
        state = .tracking
        lastSeenTimestamp = timestamp
        lastObserved = timestamp
        lostSince = nil
        provisionalUntil = nil
        settling = []
        recentOthers.removeAll { Self.overlap($0.rect, rect) >= 0.2 }
        knownOthers.removeAll { Self.overlap($0, rect) >= 0.2 }
    }

    /// How many earlier frames showed `box` as another hoop.
    private func seenBefore(_ box: CGRect) -> Int {
        recentOthers.filter { Self.overlap($0.rect, box) >= 0.3 }.map(\.sightings).max() ?? 0
    }

    /// An automatic choice: provisional for `searchSec`.
    private mutating func choose(_ rect: CGRect, at timestamp: Double) {
        update(basketRect: rect, timestamp: timestamp)
        provisionalUntil = timestamp + searchSec
    }

    /// After a gap in the frames, moves every clock on by the gap, so a
    /// pause doesn't use up the lost timeout, the home wait or the search.
    private mutating func skipGap(before timestamp: Double) {
        defer { lastObserved = timestamp }
        guard let last = lastObserved, timestamp - last > Self.gapSec else { return }
        let gap = timestamp - last
        lastSeenTimestamp += gap
        lostSince = lostSince.map { $0 + gap }
        provisionalUntil = provisionalUntil.map { $0 + gap }
        for i in recentOthers.indices { recentOthers[i].lastSeen += gap }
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
                guard Self.overlap(settling[i].anchor, candidate.rect) >= 0.3 else {
                    // Drifted away from where it started: start again here.
                    settling[i] = Settling(anchor: candidate.rect, rect: candidate.rect, since: t, lastSeen: t, hits: 1)
                    continue
                }
                settling[i].rect = candidate.rect
                settling[i].lastSeen = t
                settling[i].hits += 1
                if settling[i].hits >= 3, t - settling[i].since >= weakSettleSec { accepted.append(candidate.rect) }
            } else {
                settling.append(Settling(anchor: candidate.rect, rect: candidate.rect, since: t, lastSeen: t, hits: 1))
            }
        }
        return accepted
    }

    private mutating func updateOthers(_ accepted: [CGRect], at t: Double) {
        let current = smoothedRect
        let seen = accepted.filter { rect in current.map { Self.overlap(rect, $0) < 0.2 } ?? true }
        for rect in seen {
            if let i = recentOthers.firstIndex(where: { Self.overlap($0.rect, rect) >= 0.3 }) {
                recentOthers[i].lastSeen = t
                recentOthers[i].sightings += 1
                // A box cut off at a tile's edge doesn't shrink it.
                if Self.area(rect) >= 0.7 * Self.area(recentOthers[i].rect) { recentOthers[i].rect = rect }
            } else {
                recentOthers.append(Seen(rect: rect, lastSeen: t))
            }
        }
        recentOthers.removeAll { other in
            t - other.lastSeen > Self.otherHoldSec || current.map { Self.overlap(other.rect, $0) >= 0.2 } == true
        }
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
        lastObserved = nil
        provisionalUntil = nil
        preferredRect = nil
        settling = []
        recentOthers = []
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
        boxes.max { area($0) < area($1) }
    }

    private static func area(_ rect: CGRect) -> Double {
        Double(rect.width * rect.height)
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
