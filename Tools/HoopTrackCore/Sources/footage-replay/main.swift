// footage-replay — the app's per-frame pipeline on a real clip, without a
// phone or a Mac.
//
// The detector is run beforehand, on every frame, in each view the app can
// ask for (Tools/cv/views.py, or any script writing the same format):
//   f        the full frame
//   t0 t1 t2 the three hoop-search tiles (DetectionRegion.searchTile)
//   hc       a square around the hoop being shot at, standing in for the
//            crop CVPipeline detects in while a shot is in flight
// footage-replay then runs AppPipeline (the hoop smoother, the region choice,
// ShotTracker and NetCheck, as CVPipeline does) and on each frame hands it
// the boxes of the view CVPipeline would have chosen. No net brightness is
// available, so the net check never changes a call (as for logs from before
// net sampling).
//
//   swift run footage-replay VIEWS.jsonl OUT_DIR [--meta META.json] [--labels LABELS.csv]
//                            [--segment NAME ...] [--old-app] [--no-tiles] [--no-weak]
//                            [--no-provisional] [--no-crop] [--idle guarded|full|hoop-tile|alternate|cycle]
//                            [--tap SEGMENT=x,y ...] [--no-vote] [--no-vote-crop]
//                            [--vote-lead N] [--vote-confirm N] [--vote-log] [--hot] [--hot-tiles|--hot-full]
//
// VIEWS.jsonl: one line per frame, in time order:
//   {"t": seconds, "s": "segment", "f": [[cls, conf, x, y, w, h], ...], "t0": [...], ...}
//   cls 0 = ball, 1 = basket; boxes Vision-normalised (origin bottom-left).
// META.json: {"hc": {"segment": [x, y, w, h]}} — the hc view's region,
//   Vision-normalised. Without it, crop frames use the full frame's boxes.
// Each segment is its own session (a fresh pipeline).
//
// Writes OUT_DIR/<segment>.detections.jsonl (what the app would have logged,
// for shot-eval), OUT_DIR/hoop.csv (per frame: the hoop the app held and the
// view it detected in), OUT_DIR/calls.csv (as published), OUT_DIR/trace.csv
// (per frame: the shot ball the tracker followed) and OUT_DIR/decisions.csv
// (per call: release, rim arrival, doubts; tracker alone, no net check), and
// with --labels prints the score per segment and overall.
//
// --old-app approximates the app before the hoop-finding fixes (Nov 2026):
// hoop boxes from 0.45 only, no tiled search, no provisional choice, a lost
// hoop replaced by any other at once, no shot vote.
//
// The shot vote (HoopRectSmoother.vote: the hoop the shots come down at is
// held until a tap): --no-vote switches it off, --no-vote-crop leaves out its
// crops around shots at other hoops, --vote-lead / --vote-confirm override
// HoopTrack.CV.hoopVoteLead / hoopConfirmShots, and --vote-log writes
// OUT_DIR/votes.csv, every call each of the vote's trackers made. Changes of
// the hoop held, and the vote's counts, are printed as they happen.
//
// --hot runs it as on a hot phone (CVPipeline.isHot): every other frame is
// dropped before detection, and the region is chosen as the app does when hot.

import Foundation
@testable import HoopTrack
@testable import ShotSimulation

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}
func options(_ name: String) -> [String] {
    var values: [String] = []
    while let v = option(name) { values.append(v) }
    return values
}
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

let metaPath = option("--meta")
let labelsPath = option("--labels")
let onlySegments = Set(options("--segment"))
let oldApp = flag("--old-app")
let noTiles = flag("--no-tiles") || oldApp
let noWeak = flag("--no-weak") || oldApp
let noProvisional = flag("--no-provisional") || oldApp
let noCrop = flag("--no-crop")
/// --no-vote: the biggest hoop, as before the shot vote (HoopTrack.CV.hoopShotVote).
let noVote = flag("--no-vote") || oldApp
/// --vote-lead N / --vote-confirm N: HoopTrack.CV.hoopVoteLead / hoopConfirmShots.
let voteLead = option("--vote-lead").flatMap(Int.init) ?? HoopTrack.CV.hoopVoteLead
let voteConfirm = option("--vote-confirm").flatMap(Int.init) ?? HoopTrack.CV.hoopConfirmShots
/// --vote-log: OUT_DIR/votes.csv, every call each of the vote's trackers made.
let voteLog = flag("--vote-log")
/// --no-vote-crop: the vote's shots at other hoops get no crop.
let noVoteCrop = flag("--no-vote-crop")
/// --hot: CVPipeline's load shedding when the phone is hot. --hot-tiles /
/// --hot-full: the idle tile kept on, or turned off, when hot, whatever
/// HoopTrack.CV.idleHoopTileWhenHot says.
let hot = flag("--hot")
let hotTiles = flag("--hot-tiles")
let hotFull = flag("--hot-full")
var voteCSV = "segment,t,hoop_x,hoop_y,hoop_w,result,confidence,rim_arrival,rim_offset,came_down,release_t,release_x,release_y,release_d,last_seen,rel_dx,rel_dy,apex_dx,apex_dy,last_dx,last_dy,n,rim_ball\n"
let idleRegion = option("--idle").flatMap(IdleRegion.init(rawValue:)) ?? .app
/// --tap SEGMENT=x,y: the player taps the other-hoop bracket at this point
/// (Vision-normalised) as soon as the app offers one there.
var taps: [String: CGPoint] = [:]
for spec in options("--tap") {
    let parts = spec.split(separator: "=", maxSplits: 1)
    let xy = parts.count == 2 ? parts[1].split(separator: ",").compactMap { Double($0) } : []
    if xy.count == 2 { taps[String(parts[0])] = CGPoint(x: xy[0], y: xy[1]) }
}
guard args.count == 2 else {
    FileHandle.standardError.write(Data("usage: footage-replay VIEWS.jsonl OUT_DIR [--meta M] [--labels L] [--segment S ...] [--old-app] [--no-tiles] [--no-weak] [--no-provisional] [--no-crop]\n".utf8))
    exit(2)
}
let viewsURL = URL(fileURLWithPath: args[0])
let outURL = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

// MARK: - Input

struct Frame {
    let t: Double
    let segment: String
    var views: [String: [(cls: Int, conf: Double, box: CGRect)]]
}

func readFrames() throws -> [Frame] {
    let text = try String(contentsOf: viewsURL, encoding: .utf8)
    var frames: [Frame] = []
    for line in text.split(whereSeparator: \.isNewline) {
        guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let t = object["t"] as? Double, let segment = object["s"] as? String else { continue }
        if !onlySegments.isEmpty && !onlySegments.contains(segment) { continue }
        var views: [String: [(cls: Int, conf: Double, box: CGRect)]] = [:]
        for name in ["f", "t0", "t1", "t2", "hc"] {
            guard let list = object[name] as? [[Double]] else { continue }
            views[name] = list.compactMap { v in
                v.count >= 6 ? (Int(v[0]), v[1], CGRect(x: v[2], y: v[3], width: v[4], height: v[5])) : nil
            }
        }
        frames.append(Frame(t: t, segment: segment, views: views))
    }
    return frames
}

var hcRegions: [String: CGRect] = [:]
if let metaPath, let data = FileManager.default.contents(atPath: metaPath),
   let meta = try JSONSerialization.jsonObject(with: data) as? [String: Any],
   let hc = meta["hc"] as? [String: [Double]] {
    for (name, v) in hc where v.count == 4 { hcRegions[name] = CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) }
}

// MARK: - Choosing the view

let frameWidth = 1280.0, frameHeight = 720.0
let tiles = [1, 3, 5].compactMap { DetectionRegion.searchTile(frame: $0, frameWidth: frameWidth, frameHeight: frameHeight) }

func close(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) < 1e-6 && abs(a.minY - b.minY) < 1e-6 && abs(a.width - b.width) < 1e-6
}
func centre(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }

/// The boxes the app's detector would have returned for `region`, and the
/// view they came from.
func boxes(for region: CGRect?, in frame: Frame) -> ([(cls: Int, conf: Double, box: CGRect)], String) {
    let full = frame.views["f"] ?? []
    guard let region else { return (full, "f") }
    if let k = tiles.firstIndex(where: { close($0, region) }) {
        return (frame.views["t\(k)"] ?? [], "t\(k)")
    }
    // A shot crop. Only what's inside it can be found. Inside the hoop
    // square, the hc view's boxes (detected with about the crop's pixels);
    // elsewhere the full frame's.
    let inside = { (b: (cls: Int, conf: Double, box: CGRect)) in region.contains(centre(b.box)) }
    guard !noCrop, let hc = hcRegions[frame.segment], region.intersects(hc) else {
        return (full.filter(inside), "crop-f")
    }
    let fromHC = (frame.views["hc"] ?? []).filter { hc.contains(centre($0.box)) }
    let fromFull = full.filter { !hc.contains(centre($0.box)) }
    return ((fromHC + fromFull).filter(inside), "crop")
}

/// CoreMLBallDetector's filtering: balls from 0.30 (top 4), hoops from the
/// candidate floor (top maxHoopCandidates).
func scene(_ list: [(cls: Int, conf: Double, box: CGRect)]) -> SceneDetections {
    let hoopFloor = noWeak ? Double(HoopTrack.CV.hoopConfidence) : Double(HoopTrack.CV.hoopCandidateConfidence)
    let balls = list.filter { $0.cls == 0 && $0.conf >= Double(HoopTrack.CV.ballConfidence) }
        .sorted { $0.conf > $1.conf }.prefix(4)
        .map { Detection(box: Box($0.box), confidence: $0.conf, source: .ball(0)) }
    let baskets = list.filter { $0.cls == 1 && $0.conf >= hoopFloor }
        .sorted { $0.conf > $1.conf }.prefix(HoopTrack.CV.maxHoopCandidates)
        .map { Detection(box: Box($0.box), confidence: $0.conf, source: .ball(-1)) }
    return SceneDetections(balls: Array(balls), baskets: Array(baskets), views: [])
}

/// The hoop smoother as configured by the flags (the pipeline's, and
/// TraceReplay's for trace.csv / decisions.csv).
func makeSmoother() -> HoopRectSmoother {
    let strong = Double(HoopTrack.CV.hoopConfidence)
    return HoopRectSmoother(weakConfidence: noWeak ? strong : Double(HoopTrack.CV.hoopCandidateConfidence),
                            homeSec: oldApp ? 0 : HoopTrack.CV.hoopHomeSec,
                            searchSec: noProvisional ? 0 : HoopTrack.CV.hoopSearchSec,
                            shotVote: !noVote, voteLead: voteLead, confirmShots: voteConfirm)
}

func makePipeline() -> AppPipeline {
    AppPipeline(frameWidth: frameWidth, frameHeight: frameHeight, smoother: makeSmoother(),
                       tiledSearch: !noTiles, idleRegion: idleRegion, voteCrop: !noVoteCrop,
                idleTileWhenHot: hotTiles ? true : hotFull ? false : HoopTrack.CV.idleHoopTileWhenHot)
}

// MARK: - Run

func fmt<T: BinaryFloatingPoint>(_ x: T, _ digits: Int = 5) -> String {
    let scale = pow(10.0, Double(digits))
    let v = (Double(x) * scale).rounded() / scale
    return digits == 0 ? String(Int(v)) : String(v)
}

let frames = try readFrames()
var order: [String] = []
var bySegment: [String: [Frame]] = [:]
for frame in frames {
    if bySegment[frame.segment] == nil { order.append(frame.segment) }
    bySegment[frame.segment, default: []].append(frame)
}

let labels = labelsPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
    .map(ShotEvaluation.labels(fromCSV:)) ?? []

var hoopCSV = "segment,t,state,x,y,w,h,view\n"
var traceCSV = "segment,t,tracking,event,shot_x,shot_y,shot_w,shot_h\n"
var decisionsCSV = "segment,time,result,confidence,release_t,release_x,release_y,release_w,rim_arrival,last_seen,doubts\n"
var callsCSV = "segment,time,result,confidence\n"
var allCalls: [ShotReplay.Call] = []
var allLabels: [ShotEvaluation.Label] = []
var viewCounts: [String: Int] = [:]

for name in order {
    let seg = bySegment[name] ?? []
    guard let first = seg.first, let last = seg.last else { continue }
    var pipeline = makePipeline()
    var log = ""
    var entries: [DetectionLogEntry] = []
    var tap = taps[name]
    var heldBefore: CGRect?
    var lastVoteTotal = 0, lastConfirmed = false
    var mirrors: [(rect: CGRect, tracker: ShotTracker, path: [(Double, CGRect)])] = []
    pipeline.isHot = hot
    var frameIndex = 0          // CVPipeline.frameIndex
    for frame in seg {
        if let point = tap, let target = pipeline.otherHoops.first(where: { $0.insetBy(dx: -0.01, dy: -0.01).contains(point) }) {
            pipeline.preferHoop(target)
            print("\(name): tapped the hoop at \(fmt(target.midX, 3)),\(fmt(target.midY, 3)) at \(fmt(frame.t, 2)) s")
            tap = nil
        }
        // CVPipeline: when hot, every other camera frame is skipped.
        frameIndex += 1
        if hot && frameIndex % 2 == 1 { continue }
        let region = pipeline.region()
        let (list, view) = boxes(for: region, in: frame)
        viewCounts[view, default: 0] += 1
        let sceneNow = scene(list)
        let entry = pipeline.process(time: frame.t, scene: sceneNow, region: region, luma: { _ in nil })
        if voteLog {
            // Mirror of the vote's trackers (same hoops, same balls, made on
            // the same frame), to log every call each one made.
            let balls = sceneNow.balls.map { $0.box.cgRect }
            var next: [(rect: CGRect, tracker: ShotTracker, path: [(Double, CGRect)])] = []
            for (rect, _) in pipeline.shotCounts {
                let old = mirrors.first { HoopRectSmoother.overlap($0.rect, rect) >= 0.3 }
                var tracker = old?.tracker ?? ShotTracker()
                var path = old?.path ?? []
                let event = tracker.update(balls: balls, hoop: rect, time: frame.t)
                if case .started = event { path = [] }
                if let b = tracker.shotBallBox, path.last?.1 != b { path.append((frame.t, b)) }
                if case .resolved(let o)? = event {
                    let rel = o.release.box
                    let last = path.last?.1 ?? rel
                    let apex = path.max { $0.1.midY < $1.1.midY }?.1 ?? rel
                    let w = Double(rect.width), hy = Double(rect.width) * 16 / 9
                    func dx(_ b: CGRect) -> String { fmt((Double(b.midX) - Double(rect.midX)) / w, 2) }
                    func dy(_ b: CGRect) -> String { fmt((Double(b.midY) - Double(rect.maxY)) / hy, 2) }
                    voteCSV += "\(name),\(fmt(frame.t, 3)),\(fmt(rect.midX, 3)),\(fmt(rect.midY, 3)),\(fmt(rect.width, 4)),"
                        + "\(o.result == .make ? "make" : "miss"),\(fmt(o.confidence, 2)),\(o.rimArrivalTime.map { fmt($0, 3) } ?? ""),"
                        + "\(o.rimOffset.map { fmt($0, 2) } ?? ""),\(o.cameDownAtRim ? 1 : 0),\(fmt(o.release.time, 3)),"
                        + "\(fmt(rel.midX, 3)),\(fmt(rel.midY, 3)),\(fmt(o.release.ballDiameter, 4)),\(fmt(o.lastSeenTime, 3)),"
                        + "\(dx(rel)),\(dy(rel)),\(dx(apex)),\(dy(apex)),\(dx(last)),\(dy(last)),\(path.count),"
                        + "\(o.rimBallScale.map { fmt($0, 2) } ?? "")\n"
                    path = []
                }
                next.append((rect, tracker, path))
            }
            mirrors = next
        }
        entries.append(entry)
        log += (try? entry.jsonLine()) ?? ""
        let state: Int
        switch pipeline.hoopState { case .looking: state = 0; case .tracking: state = 1; case .lost: state = 2 }
        let h = pipeline.calibratedHoop ?? .zero
        // Which hoop is held, whenever that changes (not the EMA moving it).
        if let held = pipeline.calibratedHoop, heldBefore.map({ HoopRectSmoother.overlap($0, held) < 0.2 }) ?? true {
            print("\(name): holds the hoop at \(fmt(held.midX, 3)),\(fmt(held.midY, 3)) from \(fmt(frame.t, 2)) s")
        }
        if let held = pipeline.calibratedHoop { heldBefore = held }
        let votes = pipeline.shotCounts.map { "\(fmt($0.rect.midX, 2)),\(fmt($0.rect.midY, 2))=\($0.shots)" }.joined(separator: " ")
        if pipeline.shotCounts.map(\.shots).reduce(0, +) != lastVoteTotal || pipeline.hoopConfirmedByShots != lastConfirmed {
            print("\(name): \(fmt(frame.t, 2)) s shot vote \(votes)\(pipeline.hoopConfirmedByShots ? " confirmed" : "")")
            lastVoteTotal = pipeline.shotCounts.map(\.shots).reduce(0, +)
            lastConfirmed = pipeline.hoopConfirmedByShots
        }
        hoopCSV += "\(name),\(fmt(frame.t, 4)),\(state),\(fmt(h.minX)),\(fmt(h.minY)),\(fmt(h.width)),\(fmt(h.height)),\(view)\n"
    }
    pipeline.finish()
    // What the tracker did, frame by frame and call by call (TraceReplay
    // replays the log exactly as ShotReplay.run does).
    let trace = TraceReplay.run(entries, netCheck: false, smoother: makeSmoother())
    for fr in trace.frames {
        var event = ""
        switch fr.event {
        case .started?: event = "start"
        case .resolved(let o)?: event = o.result == .make ? "make" : "miss"
        default: break
        }
        let b = fr.shotBall ?? .zero
        traceCSV += "\(name),\(fmt(fr.time, 4)),\(fr.tracking ? 1 : 0),\(event),\(fmt(b.midX)),\(fmt(b.midY)),\(fmt(b.width)),\(fmt(b.height))\n"
    }
    for d in trace.decisions {
        let o = d.outcome
        var doubts: [String] = []
        if o.doubts.contains(.tooBigForRim) { doubts.append("tooBigForRim") }
        if o.doubts.contains(.cameBack) { doubts.append("cameBack") }
        if o.doubts.contains(.secondBall) { doubts.append("secondBall") }
        decisionsCSV += "\(name),\(fmt(d.call.time, 3)),\(d.call.result == .make ? "make" : "miss"),\(fmt(d.call.confidence, 3)),"
            + "\(fmt(o.release.time, 3)),\(fmt(o.release.box.midX)),\(fmt(o.release.box.midY)),\(fmt(o.release.box.width)),"
            + "\(o.rimArrivalTime.map { fmt($0, 3) } ?? ""),\(fmt(o.lastSeenTime, 3)),\(doubts.joined(separator: "+"))\n"
    }
    try log.write(to: outURL.appendingPathComponent("\(name).detections.jsonl"), atomically: true, encoding: .utf8)
    let calls = pipeline.published
    for call in calls {
        callsCSV += "\(name),\(fmt(call.time, 3)),\(call.result == .make ? "make" : "miss"),\(fmt(call.confidence, 3))\n"
    }
    allCalls += calls
    if !labels.isEmpty {
        let mine = labels.filter { $0.time >= first.t && $0.time <= last.t }
        allLabels += mine
        let report = ShotEvaluation.score(calls: calls, labels: mine)
        print("== \(name) (\(fmt(first.t, 0))–\(fmt(last.t, 0)) s)")
        print(report.summary)
    }
}
try hoopCSV.write(to: outURL.appendingPathComponent("hoop.csv"), atomically: true, encoding: .utf8)
try callsCSV.write(to: outURL.appendingPathComponent("calls.csv"), atomically: true, encoding: .utf8)
try traceCSV.write(to: outURL.appendingPathComponent("trace.csv"), atomically: true, encoding: .utf8)
try decisionsCSV.write(to: outURL.appendingPathComponent("decisions.csv"), atomically: true, encoding: .utf8)
if voteLog { try voteCSV.write(to: outURL.appendingPathComponent("votes.csv"), atomically: true, encoding: .utf8) }
if !labels.isEmpty {
    print("== all")
    print(ShotEvaluation.score(calls: allCalls, labels: allLabels).summary)
}
print("views:", viewCounts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
