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
//                            [--tap SEGMENT=x,y ...]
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
// hoop replaced by any other at once.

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

func makePipeline() -> AppPipeline {
    let strong = Double(HoopTrack.CV.hoopConfidence)
    let smoother = HoopRectSmoother(weakConfidence: noWeak ? strong : Double(HoopTrack.CV.hoopCandidateConfidence),
                                    homeSec: oldApp ? 0 : HoopTrack.CV.hoopHomeSec,
                                    searchSec: noProvisional ? 0 : HoopTrack.CV.hoopSearchSec)
    return AppPipeline(frameWidth: frameWidth, frameHeight: frameHeight, smoother: smoother,
                       tiledSearch: !noTiles, idleRegion: idleRegion)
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
    for frame in seg {
        if let point = tap, let target = pipeline.otherHoops.first(where: { $0.insetBy(dx: -0.01, dy: -0.01).contains(point) }) {
            pipeline.preferHoop(target)
            print("\(name): tapped the hoop at \(fmt(target.midX, 3)),\(fmt(target.midY, 3)) at \(fmt(frame.t, 2)) s")
            tap = nil
        }
        let region = pipeline.region()
        let (list, view) = boxes(for: region, in: frame)
        viewCounts[view, default: 0] += 1
        let entry = pipeline.process(time: frame.t, scene: scene(list), region: region, luma: { _ in nil })
        entries.append(entry)
        log += (try? entry.jsonLine()) ?? ""
        let state: Int
        switch pipeline.hoopState { case .looking: state = 0; case .tracking: state = 1; case .lost: state = 2 }
        let h = pipeline.calibratedHoop ?? .zero
        hoopCSV += "\(name),\(fmt(frame.t, 4)),\(state),\(fmt(h.minX)),\(fmt(h.minY)),\(fmt(h.width)),\(fmt(h.height)),\(view)\n"
    }
    pipeline.finish()
    // What the tracker did, frame by frame and call by call (TraceReplay
    // replays the log exactly as ShotReplay.run does).
    let trace = TraceReplay.run(entries, netCheck: false)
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
if !labels.isEmpty {
    print("== all")
    print(ShotEvaluation.score(calls: allCalls, labels: allLabels).summary)
}
print("views:", viewCounts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
