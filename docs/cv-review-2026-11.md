# Shot tracking review — November 2026

A review of the image recognition stack (detector → hoop tracking → shot
state machine → court position / arc) and what the overhaul changed. The
end of the doc lists what to do next, most valuable first. It sits alongside
`upgrade-cv-detection.md`, which is still the long-range plan; this doc is
about where the code actually stood and stands.

Nothing here has been run on a phone yet. It has been measured two ways
(see "Measured" below): a physics simulator of 55 situations, and the
shipped pipeline, Core ML model included, run on four hand-labelled real
clips (118 shots) on a Mac. None of those clips is filmed from the app's
own setup, a phone straight behind the shooter.

## What was broken

| Area | Problem | Effect |
|---|---|---|
| Hoop detection | `CoreMLBallDetector` looked for a label containing `"rim"`. The bundled model's classes are `ball`, `basket`, `person`. | The hoop was never found, and shot detection is gated on a hoop rect, so **automatic make/miss never ran**. Every logged shot came from the manual buttons. |
| Make/miss | "Make" = ball centre anywhere inside the hoop box grown by 20 % × 50 % after the apex. "Miss" = ball below the box. | Rim bounces, balls passing in front of or behind the rim, and anything dropping past the backboard all counted as makes. |
| Shot start | A shot began when the top-confidence ball rose 5 % of the frame and then fell 3 %. | Dribbles, passes and rebounds started shots; with two balls on court the tracker jumped between them. |
| Release point | The "release" box was taken at the apex. | Shot position and arc were computed from a point near the hoop, not the shooter. |
| Court position | `(ball.x − hoop.x) / hoop.width` and `(hoop.y − ball.y) / hoop.height`, clamped to 0–1. | Image offsets aren't court distances: almost every shot landed in the paint. |
| Release angle | Read off the image trajectory. | Perspective makes on-screen angles meaningless when the camera is behind the shooter. |
| Recording | `AVCaptureMovieFileOutput` was added from the main thread while the session queue rebuilt the session and removed every output. | Sessions were never recorded. |
| Frame rate | The 720p preset only offers 30 fps formats; the 60 fps code then set a max frame duration shorter than the min on 120 fps formats (AVFoundation throws). | 30 fps at best: a fast ball moves a third of a rim width between frames. |
| Orientation | Landscape allowed both directions; capture was fixed at 0°. | Turning the phone the other way flipped the picture, and "up" for the tracker. |
| Dribble counting | ARKit frames handed to Vision as `.up` in portrait, on the main thread. | Wrist "height" was actually side-to-side motion, and the UI stuttered. |

## What it does now

**Detector** (`ML/CoreMLBallDetector.swift`): matches classes by label (`ball`
by substring, `basket`/`rim`/`hoop` as whole words), uses per-class
thresholds (ball 0.30, hoop 0.45), returns up to four ball candidates and
runs on all compute units. The model has NMS built in, so the hand-rolled
YOLO decoder is gone.

**Hoop** (`Services/CourtCalibrationService.swift`): EMA smoother with a
0.5 s lost timeout. The detector passes up to three basket boxes, and the
smoother stays with the one that overlaps the hoop it's tracking, so a
second hoop in the gym can't pull the box across. The HUD shows searching /
tracking / lost, with a coach card until the hoop is found.

**Shots** (`Utilities/ShotTracker.swift`): a pure struct, unit tested.

- Measures everything in rim widths, so it works at any distance from the hoop.
- Between shots it keeps a short track for every ball in view, so any of
  them can start a shot. Another ball higher in the frame no longer blocks
  it.
- From release on, a Kalman filter (`Utilities/BallFilter.swift`) predicts
  where the ball should be: free flight under gravity, with gravity and
  perspective taken from the ball's apparent size. It picks the least
  surprising detection each frame: one noisy box doesn't derail the track,
  a crossing ball or a second shooter's ball can't take it over, and the
  gate widens on its own across missed frames. A ball that goes out of the
  top of the frame is followed back in through that edge.
- A shot starts from a ball rising fast toward rim height. The model
  often boxes the rim itself as a ball, so between shots a box much wider
  than tall that sits on the hoop is ignored. A track may only link boxes
  a ball could fly between (13 m/s), a rise made of one jump isn't a
  shot, and a ball that keeps growing as it comes back at the lens (a
  pass from under the hoop) is dropped without a call. With the phone
  close behind the shooter the ball at release is wider than the rim; it
  is tracked anyway and the shot starts once it flies away.
- Release is the frame of peak upward speed: close to where the ball left
  the hands, not the apex.
- The rim is held where it was at release until the shot resolves. The
  ball passing through the net makes the detected box jump, and that used
  to move the make line mid-shot.
- A make has to drop through the rim line inside the rim's width. It then
  has to leave below the net, or disappear into it and stay gone for
  0.45 s. A ball that comes back up is a bounce, not a make.
- From one camera that column is a ray: a short miss dropping in front of
  the rim (or, facing the shooter, beyond it) looks the same in 2D. So a
  make is only sure if the ball's size puts it at the rim's depth: no more
  than 10% bigger than a ball in the ring (0.239 m in 0.49 m), and not
  coming back toward the camera (facing the shooter: going back out) just
  before it drops, which is what a bounce off the rim or board does. A
  doubted make waits for the net check (`ShotTracker.Doubts`).
- Another ball right next to the shot ball at the rim (two people at one
  hoop) can be followed instead of it, so that call is flagged.
- Pausing drops a shot in the air instead of calling it on resume.
- Timeouts and lost-ball guesses get low confidence. Shots under 0.6 are
  flagged "Check" in the summary, which has a one-tap "They're all right".

**Net check** (`Utilities/NetMotion.swift`):

- A make keeps the net swinging for half a second after the ball has gone
  through. A ball passing in front of or behind the net only flickers.
- The pipeline samples brightness on a 12 × 10 grid where the net hangs.
  It compares the movement 0.2–0.7 s after the ball reached the rim with
  the quiet before the shot.
- Calls the tracker is sure of (a ball seen leaving the net, a clear miss)
  show at once. The rest wait up to 0.7 s and are then settled:
  - a settled make with a swinging net is confirmed;
  - one with a still net is flagged;
  - a make the ball's size doubted, with a still net that is known to swing
    on clean makes, becomes a flagged miss;
  - a ball lost at the rim with a swinging net becomes a flagged make;
  - a grazing miss with a big swing is flagged;
  - with a second ball at the rim the net can't say which went in, so the
    flag stays.
- It learns from clean makes whether this net moves at all, per view (a
  phone moved to another spot starts over). On a bare rim or a chain net
  it stands aside rather than flag every make.
- On the labelled clips (`hoop-footage`, 2026-11) the Somorin nets
  separate cleanly, measured from the tracker's arrival: makes 2.0–6.8,
  misses 0.45–1.3, rim hits included. The thin alec-park nets don't (makes
  around 0.9), and there the check stands aside.
- `shot-eval` runs the same check (`--no-net` to compare without it).

**Where from** (`Utilities/ShotGeometry.swift`):

- Distance comes from apparent size. Ball size is taken from the shorter
  side of the box, because motion blur stretches it along the flight. A ball is 0.239 m across and a rim
  0.457 m, and with the camera's real field of view
  (`activeFormat.videoFieldOfView`) that gives depth for each.
- Lateral offset comes from the angle. With the camera behind the hoop,
  facing the shooter, left and right are mirrored.
- The result becomes normalised court coordinates and a zone.

**Arc**: projectile physics from the horizontal distance and the flight time
from release to rim height, assuming a 2.2 m release height. Angles outside
20–80° or flights outside 0.35–2.5 s are thrown away rather than stored.

**Close-up detection while a shot is in flight**
(`Utilities/DetectionRegion.swift`):

- Once the shot ball is being tracked, the detector runs on a square crop
  around the hoop, the net and the ball instead of the letterboxed frame.
  That gives up to ~2× more pixels on the ball at the moments that decide
  make or miss.
- Between shots it goes back to the full frame, so a release anywhere is
  seen.
- To switch it off, set `HoopTrack.CV.focusDuringShots` to false.

**Finding the hoop** (changed 28 November 2026, after the app never found
the rim on Ben's first gym test):

- The live screen used to be landscape-right only with capture fixed at
  0°. A phone propped the other way round gave the model an upside-down
  gym, where no hoop scored over 0.44, so the hoop was never found. Both
  landscape holds now work: capture and preview turn with the phone
  (`LiveOrientation`) and the hoop search starts again.
- A near rim seen from low and to one side scored ~0.35 in the full frame
  (over 0.45 in only 18–27% of frames), while far rims scored 0.8, so the
  app locked onto a hoop nobody was shooting at. Weak boxes (≥ 0.25) now
  count once they've held still for 0.4 s, and keep a hoop being tracked.
- While no hoop is held, and for a second after one is chosen, every
  other frame is one of three zoomed tiles (`DetectionRegion.searchTile`):
  twice the pixels per rim, and the near rims passed 0.45 in 99% of
  samples. A choice is provisional for that second: a clearly bigger hoop
  found meanwhile (usually the near one, in its tile) takes over, so a
  strong far rim seen on the first frame doesn't win by being first.
- The other hoops in view are drawn as dashed brackets; tapping one tracks
  it and it's never swapped automatically. That's the fix for a camera set
  up under one hoop to film shots at another.
- Measured on Ben's clip (2 samples/s, share of the time locked on the
  hoop being shot at, four camera positions): before 100 / 0 / 0 / 0%,
  now 100 / 97 / 91 / 0% (the last needs the tap). No box off a hoop
  held one place long enough to count.

**Capture**: 1280×720 at 60 fps when the camera has such a format, in
either landscape hold. HEVC recording is fed from the same buffers as the CV, so
video offsets line up with shots and the replay can jump to each one. When
the phone reaches `.serious` thermal state, detection drops to every other
frame and recording stays at full rate. This happens before iOS throttles
the phone itself.

**Logging**: with "Help improve shot tracking" on, these go to
`detections.jsonl` for every frame:
- the ball candidates and every hoop candidate (the hoop smoother chooses
  among them, and so does the replay);
- the detection crop;
- net movement;
- the tracker's call, and the call as published after the net check.

That's enough to replay the session offline. Older logs still decode, and
times start at the video's first frame.

After the session, the sampled frames are saved with a `manifest.json`
(`Utilities/TelemetryManifest.swift`). It holds each frame's boxes and every
shot's outcome: auto or by hand, confidence, flagged, corrected. That's
what `Tools/dataset/build_dataset.py` turns into training data (see
`docs/training-review-2026-11.md`).

**Dribbles** (`Services/DribblePipeline.swift`): body pose rather than hand pose,
because at 2–3 m hands are too small. It runs at about 30 fps on the camera
queue. A bounce counts when a wrist moves at least 12 % of torso length,
which filters out jitter.

## Measured (7 November 2026)

Two measurements, both in `Tools/HoopTrackCore`, and both now regression
tests in `swift test`.

**Real footage.** `cv-replay` runs the shipped pipeline on a video on a Mac
(`Tools/cv/README.md`). Four CC BY clips with every shot labelled by hand,
before and after the fixes in this round:

| Clip | View | Detected | Right | Phantom shots |
|---|---|---|---|---|
| Somorin dusk, cam 1 | 45° behind the shooter (closest to the app's) | 27/27 → 27/27 | 25 → 27 | 0 → 0 |
| Somorin dusk, cam 2 | same, darker | 26/29 → 29/29 | 25 → 29 | 9 → 2 |
| Alec park, 11 Jul | side-on, far | 18/22 → 17/22 | 18 → 17 | 12 → 6 |
| Alec park, 1 Aug | camera low, looking up at the rim | 6/40 → 6/40 | 4 → 2 | 5 → 3 |

On the first three, every shot called is now called right (73/73), and
phantom shots fell from about 1.8 to 0.7 a minute. The alec 11 Jul shot
lost (153.05) was a lucky match before: a phantom's close-up crop caught
the real release against the trees. The 1 Aug clip is a detector problem:
the hoop is found on about 1% of frames, so it says little about the
tracker.

**Simulator** (`swift run -c release -Xswiftc -enable-testing shot-sim`,
55 scenarios × 200 shots):

| | Detected | Right, of all shots | Phantoms (non-shot play) |
|---|---|---|---|
| Before, seed 1 / 2 | 81.0% / 80.0% | 66.8% / 66.4% | 3.5 / 3.9 a minute |
| After, seed 1 / 2 | 88.3% / 88.2% | 74.7% / 74.5% | 2.6 / 2.7 a minute |
| Seed 11 (no change was tuned on it) | 80.1% → 88.0% | 65.2% → 73.5% | 4.2 → 3.1 a minute |

No scenario got worse by more than 3 points, the mean time from the ball
reaching the rim to the call is unchanged (~0.3 s), and many more of the
wrong calls are now flagged "Check" (on back-iron misses 5% → 96%).

What each part of the round added, applied in order (simulator seeds 1 and
2; real clips on the old logs):

- Shot start (rim-shaped boxes, link speed, one-jump rule, cooldown from
  the last sighting, passes back toward the lens, close camera): most of
  it. Right calls +5.5 / +6.3 points, phantoms down a third; on the real
  clips phantoms 26 → 9.
- Ball filter with gravity and perspective, shape and re-entry rules:
  +0.3 / +0.1 points on the simulator; on the real clips +1 right on each
  dusk clip, −1 on alec 1 Aug (559.50, below).
- Make/miss depth doubts, per-view net learning, the second-ball flag:
  +1.6 / +1.1 points; cam 1 to 27/27.
- Telemetry and tooling (every hoop logged, End right after a shot keeps
  it, the pipeline stopped off the frame race): what the replay scores
  now equals what the app records, in every simulator scenario.

## Known limits

- **Small ball at release.** Close-up detection only applies during flight.
  The release itself is still detected in the letterboxed full frame, where
  a far ball is about 10 px across.
- **Close-up mapping.** Vision returns boxes relative to the region of
  interest, and `DetectionRegion.toFullFrame` maps them back. This is unit
  tested but not yet checked on a device. With Profile → Developer → Show
  detection boxes on, a misplaced box is obvious in the first shot.
- **Depth from size** is roughly ±15–20 % at range, and box size is noisy
  frame to frame. Zones near the three-point line will sometimes be wrong.
- **Rim line.** The rim line sits at a fixed fraction of the hoop box. A camera
  well below rim height sees the rim as a thin ellipse and the line drifts.
- **In front of the rim.** Size only separates a ball clearly nearer the
  camera than the rim: about 0.7 m short from 7 m away. A short air ball
  closer to the rim than that, seen from behind the shooter, is still a
  sure make; on a net that swings only the bounced ones get caught later.
  Side-on there is no size trend, so only the "too big" cue applies.
  In the simulator this is still the biggest source of wrong calls
  (frontrim and airshort scenarios). None of the real clips is from that
  position, so it needs footage before it's tightened.
- **Release height** is assumed. A tall shooter or a jumper shifts the arc by
  a few degrees.
- **Tuning.** `ShotTracker.Tuning` values are physical where they can be
  (ball and rim sizes, gravity, ball speeds) and say where each comes from.
  Some were settled on the simulator and the four clips (the filter's
  noise levels, the bounce kick, `gateSigma`). Four clips is a small set,
  and none is from the app's own viewpoint.
- **Mac, not phone.** `cv-replay` runs every frame; a phone that falls
  behind drops frames, which the replay doesn't model. The tracker only
  sees what a Mac's detector saw.
- **Stale hoop boxes.** When the hoop box is old and covers only part of
  the rim, the ball filter can take a fixed false ball nearby for the shot
  ball kicked out sideways (alec 1 Aug 559.50). A fix for it broke
  another clip, so it waits for more footage.
- **Net check.** It needs the net in the grid below the detected rim. A
  shooter standing in front of the net adds noise to both windows. That's
  why it only settles calls the tracker wasn't sure of, and why its own
  calls are flagged.

## Tuning it

`Tools/HoopTrackCore` is a Swift package of the app's pure logic. It's built
from symlinks into the app target and needs no simulator.

```
cd Tools/HoopTrackCore
swift test                                        # 260 tests
swift run shot-eval detections.jsonl labels.csv   # replay + score a session
```

To get a scored session:

1. Record a session with sharing on.
2. Pull `Documents/Telemetry/<session id>/detections.jsonl` from the device
   (Xcode → Devices → Download Container).
3. Write `labels.csv` by watching the session video: one `seconds,make|miss`
   line per shot, timed to when the ball reaches the rim.

The report shows how many shots were detected, how many calls were right,
which way the wrong calls went, phantom shots and missed shots. Change
`ShotTracker.Tuning`, re-run, compare.

Four labelled real clips (118 shots, CC BY footage) are already in
`Tools/HoopTrackCore/Tests/Fixtures/RealClips` as the logs the shipped
pipeline wrote for them (gzipped; the videos stay out of git), and
`RealClipFixtureTests` holds each to a floor in `swift test`. Raise the
floors when a change does better.

Until there are labelled sessions, `swift run shot-sim` benchmarks the same
code path on simulated footage. It covers shot physics with rim, board and
net, a phone behind the shooter or behind the hoop, a detector noise model
and a rendered net for NetWatch. Run it with `--list` to see the scenarios,
`--trace` to see what the tracker did on each failure, and `--dump <dir>` to
write `detections.jsonl` and `labels.csv` for `shot-eval`. The sources are
in `Tools/HoopTrackCore/Sources/ShotSimulation`. In release builds,
`@testable` needs `swift run -c release -Xswiftc -enable-testing shot-sim`.

Without a phone, `cv-replay` (macOS) runs the shipped pipeline itself —
`CVPipeline`, `CoreMLBallDetector` on the bundled model, net check, crops —
on any video file, writes the same `detections.jsonl`, the calls, annotated
frames per shot, and checks that `shot-eval` on that log makes the calls the
pipeline made. `Tools/cv/replay.sh clip.mp4 labels.csv` runs it from Linux
over ssh. See `Tools/cv/README.md`.

## Next, in order of payoff

1. **Record from the app's own setup.** Five to ten minutes of shooting
   with the phone straight behind the shooter, at chest height, about 3 m
   back, with makes, rim-outs and short misses. That's the one view none
   of the four clips has, and where the simulator still calls short misses
   makes. Label it, run `cv-replay`, add it to the fixtures.
2. **Label 20–30 real sessions** and tune `ShotTracker.Tuning` with
   `shot-eval` until the numbers stop improving. Commit the labelled logs as
   fixtures so regressions show up in `swift test`.
3. **Check close-up detection on device**, then try a tighter
   `minSidePx` and margin.
4. **Retrain from this viewpoint** with the new loop in
   `docs/training-review-2026-11.md`. That means footage of a phone behind
   the shooter at chest height, in gyms and outdoors, at dusk. Shared
   sessions, ranked by where the app went wrong, are the best labels it
   produces. The real clips show what the model gets wrong most: the rim
   boxed as a ball (it needs rims as hard negatives for "ball"), hoops seen
   from below, and small balls against trees. The tracker works around the
   first; only training fixes the other two. Settle the model licence
   first.
5. **Better position from the shooter.** The model already detects `person`.
   - At release, take the person box nearest the ball. The bottom of the box
     is where the feet touch the floor.
   - Add a one-time calibration (tap the free-throw line or the rim on
     screen) to get camera height and tilt. Ground-plane geometry then gives
     position to well under a metre, much tighter than ball size.
6. **Smooth sizes before depth.** Feed the ball filter's box sizes, rather
   than the median of five raw boxes, into `CourtPositionEstimator`.
7. **Sound** (Phase E of `upgrade-cv-detection.md`). A tiny on-device
   classifier for rim, backboard and net audio is a third opinion that
   works even when the net is out of shot. It needs labelled audio first, so
   the first step is an opt-in "record sound" for session videos. That adds
   the microphone permission and a privacy-label change, so it's
   deliberately not built yet.
