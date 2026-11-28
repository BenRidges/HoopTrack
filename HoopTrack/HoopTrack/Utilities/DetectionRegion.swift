// DetectionRegion.swift
// Where to point the detector during a shot. The model takes a 640 px
// square; a full 1280×720 frame is letterboxed into it at half scale, so a
// ball near a hoop 6–7 m away is only ~10 px across. While a shot is in
// flight the only things that matter are the hoop and the shot ball, so
// CVPipeline crops a square around both — up to ~2× more pixels on the
// ball for the moments that decide make or miss.
//
// Vision's `regionOfInterest` takes and returns rects normalised to the
// region, so boxes have to be mapped back to full-frame coordinates.
// Both directions live here so they can be unit tested.

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

nonisolated enum DetectionRegion {

    /// A square crop around the hoop and the ball (Vision-normalised, origin
    /// bottom-left), or nil when the full frame is the better choice: no
    /// shot in flight, or a crop that wouldn't fit in the frame.
    ///
    /// - Parameters:
    ///   - hoop: smoothed rim box.
    ///   - ball: the shot ball's last box.
    ///   - frameWidth/frameHeight: pixel size of the camera frame.
    ///   - marginRims: padding around hoop + ball, in rim widths, so a fast
    ///     ball is still inside the crop next frame.
    ///   - minSidePx: never crop tighter than this — upsampling beyond the
    ///     model's input adds nothing.
    static func around(hoop: CGRect, ball: CGRect?,
                       frameWidth: Double, frameHeight: Double,
                       marginRims: Double = 2.5,
                       minSidePx: Double = 448) -> CGRect? {
        guard let ball, frameWidth > 0, frameHeight > 0,
              hoop.width > 0, hoop.height > 0 else { return nil }

        func px(_ r: CGRect) -> (minX: Double, minY: Double, maxX: Double, maxY: Double) {
            (Double(r.minX) * frameWidth, Double(r.minY) * frameHeight,
             Double(r.maxX) * frameWidth, Double(r.maxY) * frameHeight)
        }
        let h = px(hoop), b = px(ball)
        let margin = marginRims * Double(hoop.width) * frameWidth
        // The net hangs below the rim; keep it in.
        let netDrop = 1.5 * Double(hoop.width) * frameWidth
        let minX = min(h.minX, b.minX) - margin
        let maxX = max(h.maxX, b.maxX) + margin
        let minY = min(h.minY - netDrop, b.minY) - margin
        let maxY = max(h.maxY, b.maxY) + margin

        let side = max(maxX - minX, maxY - minY, minSidePx)
        // A square taller than the frame can't be cropped; the full frame
        // then loses little anyway.
        guard side <= frameHeight else { return nil }

        let centreX = (minX + maxX) / 2, centreY = (minY + maxY) / 2
        let originX = min(max(0, centreX - side / 2), frameWidth - side)
        let originY = min(max(0, centreY - side / 2), frameHeight - side)
        return CGRect(x: originX / frameWidth, y: originY / frameHeight,
                      width: side / frameWidth, height: side / frameHeight)
    }

    /// Where to look on `frame` while no hoop is held: the full frame on even
    /// frames, and on odd ones the next of three squares as tall as the
    /// frame can fit (half its width, overlapping by half a square, centred
    /// vertically). A square goes into the model unscaled-to-fit, so a rim
    /// gets twice the pixels of the letterboxed full frame; any rim less than
    /// a quarter of the frame wide lies whole in one of them. Nil = full frame.
    static func searchTile(frame: Int, frameWidth: Double, frameHeight: Double) -> CGRect? {
        guard frame % 2 == 1, frameWidth > 0, frameHeight > 0 else { return nil }
        let side = min(frameHeight, frameWidth / 2)
        let tile = (frame / 2) % 3
        let originX = Double(tile) * (frameWidth - side) / 2
        let originY = (frameHeight - side) / 2
        return CGRect(x: originX / frameWidth, y: originY / frameHeight,
                      width: side / frameWidth, height: side / frameHeight)
    }

    /// The search tile whose centre is nearest the hoop's.
    static func hoopTile(hoop: CGRect, frameWidth: Double, frameHeight: Double) -> CGRect? {
        [1, 3, 5].compactMap { searchTile(frame: $0, frameWidth: frameWidth, frameHeight: frameHeight) }
            .min { abs($0.midX - hoop.midX) < abs($1.midX - hoop.midX) }
    }

    /// Where to look on `frame` between shots, once the hoop is held
    /// (`HoopTrack.CV.idleHoopTile`): the full frame on even frames, so a
    /// ball anywhere is found; on odd ones the hoop's tile, which gives a far
    /// ball rising towards the rim twice the pixels, but only while every
    /// ball in play (`balls`, see BallsInPlay) is well inside it. A ball
    /// outside the tile is seen on every other frame only, and one across its
    /// edge comes back cut, smaller and off-centre: a shot taken from there
    /// starts late, from half the sightings, so the flight filter starts
    /// without the ball's speed and loses it. Nil = full frame.
    ///
    /// - Parameter marginDiameters: how far inside the tile each ball has to
    ///   be, in its own diameters: a shot ball moves up to ~1.5 diameters a
    ///   frame at 30 fps, and its box is the ball plus blur.
    static func idleTile(frame: Int, hoop: CGRect, balls: [CGRect],
                         frameWidth: Double, frameHeight: Double,
                         marginDiameters: Double = 2) -> CGRect? {
        guard frame % 2 == 1, frameWidth > 0, frameHeight > 0,
              let tile = hoopTile(hoop: hoop, frameWidth: frameWidth, frameHeight: frameHeight) else { return nil }
        for ball in balls {
            let diameterPx = min(Double(ball.width) * frameWidth, Double(ball.height) * frameHeight)
            let dx = marginDiameters * diameterPx / frameWidth, dy = marginDiameters * diameterPx / frameHeight
            if !tile.contains(ball.insetBy(dx: CGFloat(-dx), dy: CGFloat(-dy))) { return nil }
        }
        return tile
    }

    /// Maps a box Vision returned for `region` back to full-frame coordinates.
    static func toFullFrame(_ rect: CGRect, from region: CGRect) -> CGRect {
        CGRect(x: region.minX + rect.minX * region.width,
               y: region.minY + rect.minY * region.height,
               width: rect.width * region.width,
               height: rect.height * region.height)
    }
}

/// The balls DetectionRegion.idleTile keeps inside the zoomed view: the
/// tracker's balls in play (ShotTracker.ballsInPlay) and, for `holdSec`
/// after it was last seen, any of them near the lens. With the phone close
/// behind the shooter, the shooter's head and body hide the ball from the
/// gather to the release, and it comes back where it went; a tile that
/// left it out would see only every other frame of the shot's start. A
/// ball that near is big enough that the zoom adds nothing for it.
nonisolated struct BallsInPlay: Sendable {
    /// A ball at least this wide on the letterboxed full frame, in model
    /// input pixels (of 640), is near the lens: three times the size below
    /// which the detector starts missing balls.
    static let nearInputPx = 24.0
    /// Gather, set point and push take ~0.5 s, and the start rule fires a
    /// little after the release.
    static let holdSec = 1.0

    private(set) var balls: [CGRect] = []
    private var near: [(box: CGRect, time: Double)] = []

    /// After each frame: the tracker's balls in play then. `aspect` is the
    /// frame's width over its height.
    mutating func update(_ inPlay: [CGRect], at time: Double, aspect: Double) {
        near.removeAll { time - $0.time > Self.holdSec }
        for ball in inPlay where min(Double(ball.width), Double(ball.height) / aspect) * 640 >= Self.nearInputPx {
            near.append((ball, time))
        }
        balls = inPlay + near.map(\.box)
    }

    mutating func reset() {
        balls = []
        near = []
    }
}
