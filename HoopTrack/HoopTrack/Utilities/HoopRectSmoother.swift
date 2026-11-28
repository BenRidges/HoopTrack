// HoopTrack/Utilities/HoopRectSmoother.swift
// Pure value-type EMA smoother for per-frame hoop bounding boxes, and the
// rules for which hoop is the one being shot at.
// Replaces the 10-frame-accumulation lock in the previous CourtCalibrationService.
//
// The app (CourtCalibrationService), shot-eval's replay and the simulator all
// feed it through `observe(_:balls:at:)`, so they choose the same hoop.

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
    /// See HoopTrack.CV.hoopShotVote: until a tap or the shots settle it,
    /// the hoop the shots come down at is the one held.
    let shotVote: Bool
    let voteLead: Int
    let confirmShots: Int
    /// Image width / height, for the vote's trackers.
    let aspect: Double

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

    /// A hoop in view with a tracker of its own, calling every shot as if
    /// this were the hoop held (see `vote`).
    private struct Target: Sendable {
        var rect: CGRect
        var lastSeen: Double
        var tracker: ShotTracker
        /// Shots that came down at it (Outcome.cameDownAtRim).
        var arrivals = 0
        /// The ball's first box in the shot it's following, if any: which
        /// way the ball has gone since (`voteShot`).
        var flightFrom: CGRect?
    }
    private var targets: [Target] = []
    /// Shots have come down at the held hoop, clearly more than elsewhere:
    /// the vote is over until another hoop is chosen.
    private(set) var confirmedByShots = false
    /// `voteShot` only while the ball is no bigger than this many times a
    /// ball at that hoop's depth: at least two thirds of the way out to it.
    private static let voteCropScale = 1.5
    /// A hoop out of view this long loses its tracker and its count. A
    /// crop around the held hoop's shot hides the others for a second or
    /// two; the phone is on a stand, so a hoop out of view is still there.
    private static let targetHoldSec = 10.0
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
         searchSec: Double = HoopTrack.CV.hoopSearchSec,
         shotVote: Bool = HoopTrack.CV.hoopShotVote,
         voteLead: Int = HoopTrack.CV.hoopVoteLead,
         confirmShots: Int = HoopTrack.CV.hoopConfirmShots,
         aspect: Double = 16.0 / 9.0) {
        self.alpha = alpha
        self.lostTimeoutSec = lostTimeoutSec
        self.strongConfidence = strongConfidence
        self.weakConfidence = weakConfidence
        self.weakSettleSec = weakSettleSec
        self.homeSec = homeSec
        self.searchSec = searchSec
        self.shotVote = shotVote
        self.voteLead = voteLead
        self.confirmShots = confirmShots
        self.aspect = aspect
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
    ///   other hoop — never, if the player chose this one;
    /// - whichever hoop the shots come down at (`vote`), until the player
    ///   taps one or the shots confirm the one held.
    /// `balls` are the frame's ball boxes, as the shot tracker gets them.
    mutating func observe(_ candidates: [Candidate], balls: [CGRect] = [], at timestamp: Double) {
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
                startVote()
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
        vote(balls, at: timestamp)
        if state == .tracking { lostSince = nil }
        updateOthers(accepted, at: timestamp)
    }

    // MARK: - Which hoop the shots go to

    /// The biggest hoop is usually the one being shot at, but not always:
    /// with the phone under one basket and the player shooting at the far
    /// one, the near basket is the biggest and no shot ever comes down at
    /// it. So until the player taps a hoop, every hoop in view (seen on a
    /// few frames) gets a ShotTracker of its own, fed the same balls, and
    /// each counts the shots that came down at it (Outcome.cameDownAtRim):
    /// through its rim height within 1.5 rim widths of its centre, with the
    /// ball no bigger than one at its depth. That's the tracker's own idea
    /// of a shot, measured in that hoop's rim widths, so it holds near or
    /// far. A shot at one hoop crosses another's rim height well to one
    /// side (or never rises to it), and a ball between the camera and a far
    /// hoop is too big to be at it, so neither counts there.
    /// - another hoop with `voteLead` more shots than the held one takes
    ///   over (and isn't provisional: a bigger hoop can't take it back);
    /// - `confirmShots` at the held hoop, `voteLead` more than at any other,
    ///   end the vote: the held hoop stays, as a tapped one would (until
    ///   it's lost and another chosen, which starts a new vote).
    private mutating func vote(_ balls: [CGRect], at t: Double) {
        guard shotVote, preferredRect == nil, !confirmedByShots, state != .looking,
              let held = smoothedRect else {
            targets = []
            return
        }
        // Two hoops never overlap in the picture: a box touching the held
        // one is the same hoop boxed another way (ring only, ring and net).
        let watched = [held] + recentOthers.filter { $0.sightings >= Self.takeoverSightings && !$0.rect.intersects(held) }
            .map(\.rect)
        for hoop in watched {
            if let i = targets.firstIndex(where: { Self.overlap($0.rect, hoop) >= 0.3 }) {
                targets[i].rect = hoop
                targets[i].lastSeen = t
            } else {
                targets.append(Target(rect: hoop, lastSeen: t, tracker: ShotTracker(aspect: aspect)))
            }
        }
        targets.removeAll { t - $0.lastSeen > Self.targetHoldSec }
        for i in targets.indices {
            if case .resolved(let outcome)? = targets[i].tracker.update(balls: balls, hoop: targets[i].rect, time: t),
               outcome.cameDownAtRim {
                targets[i].arrivals += 1
                lastCounted = outcome
            }
            let ball = targets[i].tracker.shotBallBox
            targets[i].flightFrom = ball == nil ? nil : (targets[i].flightFrom ?? ball)
        }

        let heldIndex = targets.firstIndex { Self.overlap($0.rect, held) >= 0.3 }
        let heldShots = heldIndex.map { targets[$0].arrivals } ?? 0
        let rival = targets.indices.filter { $0 != heldIndex && !targets[$0].rect.intersects(held) }
            .max { targets[$0].arrivals < targets[$1].arrivals }
        let rivalShots = rival.map { targets[$0].arrivals } ?? 0
        if let rival, rivalShots >= heldShots + voteLead {
            // The shots go there. Snap, as for any new hoop; the one held
            // is still in view, an other hoop now.
            let rect = targets[rival].rect
            recentOthers.append(Seen(rect: held, lastSeen: t))
            knownOthers.append(held)
            smoothedRect = rect
            state = .tracking
            lastSeenTimestamp = t
            lostSince = nil
            provisionalUntil = nil
        } else if heldShots >= confirmShots, heldShots >= rivalShots + voteLead {
            confirmedByShots = true
            targets = []
        }
    }

    /// The last shot the vote counted (for traces).
    private(set) var lastCounted: ShotTracker.Outcome?

    /// The vote so far: each hoop watched and the shots that came down at it.
    var shotCounts: [(rect: CGRect, shots: Int)] { targets.map { ($0.rect, $0.arrivals) } }

    /// While the vote is open, a shot in flight at a hoop other than the one
    /// held: the nearest such hoop the ball is moving toward, and the ball.
    /// In the full frame a ball near a far rim is ~10 px and mostly missed,
    /// so the vote would only ever see the start of a shot there; CVPipeline
    /// crops around this on every other frame, as it crops around the held
    /// hoop for that hoop's shots (the frames between keep the held hoop in
    /// view). One ball rises past the height of several hoops, so several
    /// trackers follow it; a crop around all of them rarely fits the frame,
    /// and one around a hoop the ball is leaving loses it. A ball on its way
    /// sideways passes over the nearest hoop ahead of it before any further
    /// one, and comes down at the first it was shot at.
    var voteShot: (hoop: CGRect, ball: CGRect)? {
        guard let held = smoothedRect else { return nil }
        let shots = targets.filter { Self.overlap($0.rect, held) < 0.3 }.compactMap { target -> (hoop: CGRect, ball: CGRect, ahead: Bool)? in
            guard let ball = target.tracker.shotBallBox, let from = target.flightFrom else { return nil }
            let hoop = target.tracker.lockedHoop ?? target.rect
            // Only once the ball is out by that hoop (no bigger than 1.5×
            // a ball at its depth): that's where it's too small to see in
            // the full frame. A pass or a dribble near the camera crosses a
            // far hoop's picture at 2–4× that size, and a crop there only
            // gives the held hoop's tracker a better look at it.
            let atRimWidth = Double(hoop.width) * ShotTracker.Tuning().ballToRimAtRim
            guard min(Double(ball.width), Double(ball.height) / aspect) <= Self.voteCropScale * atRimWidth else { return nil }
            // Sideways since the shot started, in ball widths: under one,
            // it's going straight up (or away), and any hoop may be ahead.
            let moved = Double(ball.midX - from.midX)
            let toHoop = Double(hoop.midX - ball.midX)
            let ahead = abs(moved) < Double(max(ball.width, from.width)) || moved * toHoop >= 0
                || abs(toHoop) <= Double(hoop.width)
            return (hoop, ball, ahead)
        }.filter(\.ahead)
        func gap(_ shot: (hoop: CGRect, ball: CGRect, ahead: Bool)) -> Double {
            let dx = Double(shot.hoop.midX - shot.ball.midX) * aspect, dy = Double(shot.hoop.midY - shot.ball.midY)
            return dx * dx + dy * dy
        }
        return shots.min { gap($0) < gap($1) }.map { ($0.hoop, $0.ball) }
    }

    /// A new hoop was chosen automatically: count its shots from scratch.
    private mutating func startVote() {
        targets = []
        confirmedByShots = false
        lastCounted = nil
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
        targets = []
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
        startVote()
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
        for i in targets.indices { targets[i].lastSeen += gap }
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
        startVote()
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
