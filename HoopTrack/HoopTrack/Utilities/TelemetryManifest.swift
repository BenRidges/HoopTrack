// TelemetryManifest.swift
// manifest.json for a shared session (CV-A): which frames were pulled from
// the video, what the detector saw in each, and what every shot turned out
// to be. Tools/dataset/build_dataset.py turns a folder of these into a
// training set; the boxes are the starting labels, the shots say where the
// model went wrong.
//
// Boxes here are normalised [x, y, w, h] with the origin at the TOP-left,
// as image tools expect — not Vision's bottom-left.
//
// Pure logic; TelemetryCaptureService does the file and video work.

import Foundation

nonisolated struct TelemetryManifest: Codable, Sendable, Equatable {

    /// 2 added per-frame detections, triggers and the shots list.
    static let currentSchema = 2

    struct Detection: Codable, Sendable, Equatable {
        /// "ball" or "basket" (the model's class names).
        let label: String
        let box: [Double]
        let confidence: Double
    }

    struct Frame: Codable, Sendable, Equatable {
        let file: String
        /// Where the frame really is in the video (may differ slightly from
        /// the time asked for).
        let timestampSec: Double
        let width: Int
        let height: Int
        /// Why it was picked: baseline, around_shot, flicker or boundaries.
        let trigger: String
        /// From the log frame nearest `timestampSec`; empty when there was none.
        let detections: [Detection]
        /// Set when that log frame was detected in a crop (a hoop search tile
        /// or the crop around a shot), as [x, y, w, h] with the origin at the
        /// top-left: its boxes only cover that part of the picture, so
        /// anything outside it is unlabelled, not background.
        var detectionRegion: [Double]? = nil

        enum CodingKeys: String, CodingKey {
            case file, width, height, trigger, detections
            case timestampSec = "timestamp_sec"
            case detectionRegion = "detection_region"
        }
    }

    struct Shot: Codable, Sendable, Equatable {
        /// Release time for auto calls, tap time for hand-logged shots.
        let videoSec: Double
        /// "make" or "miss", after any correction.
        let result: String
        /// The tracker's confidence; nil = logged by hand.
        let autoConfidence: Double?
        let needsReview: Bool
        let userCorrected: Bool

        enum CodingKeys: String, CodingKey {
            case result
            case videoSec       = "video_sec"
            case autoConfidence = "auto_confidence"
            case needsReview    = "needs_review"
            case userCorrected  = "user_corrected"
        }
    }

    var schemaVersion = TelemetryManifest.currentSchema
    let sessionId: String
    let sessionKind: String
    let appVersion: String
    let modelVersion: String
    let sessionStartedAt: String
    let sessionDurationSec: Double
    var boxFormat = "normalised [x, y, w, h], origin top-left"
    let totalShots: Int
    let frameCount: Int
    let triggerSummary: [String: Int]
    let frames: [Frame]
    let shots: [Shot]

    enum CodingKeys: String, CodingKey {
        case frames, shots
        case schemaVersion      = "schema_version"
        case sessionId          = "session_id"
        case sessionKind        = "session_kind"
        case appVersion         = "app_version"
        case modelVersion       = "model_version"
        case sessionStartedAt   = "session_started_at"
        case sessionDurationSec = "session_duration_sec"
        case boxFormat          = "box_format"
        case totalShots         = "total_shots"
        case frameCount         = "frame_count"
        case triggerSummary     = "trigger_summary"
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    // MARK: - Building

    /// The detections logged for the frame nearest `time`, if one is within
    /// `tolerance`. `log` must be in time order.
    static func detections(near time: Double, in log: [DetectionLogEntry],
                           tolerance: Double = 1.0 / 40) -> [Detection] {
        labels(near: time, in: log, tolerance: tolerance).detections
    }

    /// The boxes for a frame at `time`, from the log frame nearest it within
    /// `tolerance`, and the region they cover when that frame was detected in
    /// a crop (top-left origin). While the hoop is searched for, every other
    /// logged frame is a zoomed tile whose boxes leave out everything outside
    /// it, so a frame detected whole is used instead when it's about as
    /// close (within half a frame more). A picture taken exactly on a crop
    /// frame keeps that frame's boxes: a neighbour's would put a moving ball
    /// a frame out. `log` must be in time order.
    static func labels(near time: Double, in log: [DetectionLogEntry],
                       tolerance: Double = 1.0 / 40) -> (detections: [Detection], region: [Double]?) {
        let near = entries(within: tolerance, of: time, in: log)
        func gap(_ e: DetectionLogEntry) -> Double { abs(e.timestampSec - time) }
        guard var entry = near.min(by: { gap($0) < gap($1) }) else { return ([], nil) }
        if entry.region != nil,
           let whole = near.filter({ $0.region == nil }).min(by: { gap($0) < gap($1) }),
           gap(whole) <= gap(entry) + Self.halfFrameSec {
            entry = whole
        }
        return (detections(in: entry), entry.region.flatMap(topLeft))
    }

    /// Half a frame at 60 fps.
    private static let halfFrameSec = 1.0 / 120

    private static func detections(in entry: DetectionLogEntry) -> [Detection] {
        var out: [Detection] = []
        if let balls = entry.balls {
            for ball in balls where ball.count >= 5 {
                if let box = topLeft(Array(ball.prefix(4))) {
                    out.append(Detection(label: "ball", box: box, confidence: ball[4]))
                }
            }
        } else if let ball = entry.ballBox, let box = topLeft(ball) {
            out.append(Detection(label: "ball", box: box, confidence: entry.ballConfidence ?? 0))
        }
        // Every hoop box, weak ones included (from 0.25): each carries its
        // confidence, so the dataset builder chooses its own bar.
        if let baskets = entry.baskets {
            for basket in baskets where basket.count >= 5 {
                if let box = topLeft(Array(basket.prefix(4))) {
                    out.append(Detection(label: "basket", box: box, confidence: basket[4]))
                }
            }
        } else if let rim = entry.rimBox, let box = topLeft(rim) {
            out.append(Detection(label: "basket", box: box, confidence: entry.rimConfidence ?? 0))
        }
        return out
    }

    /// Vision box (origin bottom-left) to image box (origin top-left).
    static func topLeft(_ box: [Double]) -> [Double]? {
        guard box.count >= 4, box[2] > 0, box[3] > 0 else { return nil }
        return [box[0], 1 - box[1] - box[3], box[2], box[3]]
    }

    /// Why a sampled timestamp was picked (FrameSampler's triggers).
    static func trigger(for time: Double, log: [DetectionLogEntry], shotTimes: [Double]) -> String {
        let edge = HoopTrack.Telemetry.boundaryFrames
        let boundary = log.prefix(edge).map(\.timestampSec) + log.suffix(edge).map(\.timestampSec)
        if boundary.contains(where: { abs($0 - time) < 1e-6 }) { return "boundaries" }
        if shotTimes.contains(where: { abs($0 - time) <= 0.334 }) { return "around_shot" }
        let step = 1.0 / HoopTrack.Telemetry.baselineSampleFPS
        let phase = time.truncatingRemainder(dividingBy: step)
        if phase < 1e-3 || step - phase < 1e-3 { return "baseline" }
        return "flicker"
    }

    /// The log entries no further than `tolerance` from `time`.
    private static func entries(within tolerance: Double, of time: Double,
                                in log: [DetectionLogEntry]) -> ArraySlice<DetectionLogEntry> {
        // First entry at or after the window's start.
        var low = 0, high = log.count
        while low < high {
            let mid = (low + high) / 2
            if log[mid].timestampSec < time - tolerance { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < log.count, log[end].timestampSec <= time + tolerance { end += 1 }
        return log[low..<end]
    }
}
