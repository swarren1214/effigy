# Effigy

Markerless motion capture for The Hollow Saint: 1–4 iPhones or iPads track the performer with
ARKit and stream to a Mac, which fuses them into one skeleton and sends animation to Unreal.

- **Effigy** (Mac) — pairing, live wall, calibration, takes, cleanup, export, Unreal inbox.
- **Effigy Camera** (iPhone and iPad, one universal app) — body tracking, streaming, local recording.
- **EffigyKit** (Swift package) — everything shared: protocol, pairing, fusion, solver, exporters.

Plan: see "Effigy — Implementation Plan" (Claude doc). This build covers Phases 1–4.

## Build

Double-click `scripts/build.command`. It runs the EffigyKit tests, builds and installs
`/Applications/Effigy.app`, builds Effigy Camera and installs it on any iPhone or iPad that's
plugged in by USB and unlocked. Output goes to `build.log`.

Or open `Effigy.xcodeproj` in Xcode and run the `Effigy` or `EffigyCamera` scheme.
Requires Xcode 26+, macOS 26+, iOS 26+, and a device with an A12 chip or newer for body tracking.

## Releases and updates

Effigy updates itself from this repository's GitHub Releases. It checks when it opens and every
six hours (Settings → General → Updates; Effigy → Check for Updates…), downloads
`Effigy-<version>.zip` in the background, and offers **Relaunch to Update**. A download is only
installed if it's Effigy, the version the release names, and signed by the same certificate as
the running copy.

To publish a release: write `scripts/RELEASE_NOTES.md` (first line `# Effigy 1.2.0`, then the
notes), then double-click `scripts/release.command`. It sets the version and build number, runs
the tests, builds and zips the app, installs it here, commits, tags `v1.2.0`, pushes and creates
the GitHub release. Without a notes file it asks for the version and GitHub writes the notes.
Pushing needs your usual GitHub sign-in; creating the release uses GitHub CLI if it's signed in,
otherwise the same sign-in git uses.

## Use

1. Open Effigy on the Mac. Open Effigy Camera on each device (same Wi-Fi).
2. On the Mac click **Add a Phone…**, tap the Mac on the device, type the 6-digit code.
3. **Calibrate:** print the floor marker (exactly 20 cm), lay it flat in the middle, run the
   three steps (marker, walk, T-pose).
4. **Live:** type a take name and press **Record** (⌘R). Press again to stop.
5. **Takes:** review, adjust cleanup, then **Send to Unreal Inbox** (choose the project in
   Settings first) or **Export File…**.
6. In Unreal: Tools → Execute Python Script… → `<Project>/Inbox/import_inbox.py`.

## Phase 3: Live Link, face and audio

- **Live Link:** Settings → Unreal → *Install Live Link Plugin in Project* writes
  `Plugins/EffigyLiveLink` into your project. Reopen the project (Unreal rebuilds the plugin with
  Xcode once), then Window → Live Link → + Source → **Effigy**. Turn on *Stream the skeleton to
  Unreal*. The subject uses the Effigy skeleton: drive a mesh imported from an Effigy take with a
  Live Link Pose node, and put it on a MetaHuman with Retarget Pose From Mesh.
- **Live Link Face:** Settings → Face & Audio. Enter the face device's IP and OSC port (shown in
  Live Link Face's OSC settings). Record in Effigy starts and stops the face recording with the
  take's slate and number. Epic doesn't fully document the OSC commands, so they're editable.
  Set Live Link Face's timecode to NTP so the face lines up.
- **Dialogue:** a WAV per take from the chosen Mac input, with a level meter and clip warning.
- **Sequences:** Send to Unreal Inbox also sends the WAV and a manifest; `import_inbox.py`
  builds `LS_<Asset>` with the body animation and the dialogue lined up. Add the processed face
  to that Sequence after MetaHuman Animator runs.

## Phase 4: final pass

When every camera's full recording has arrived, Effigy runs Apple's Vision 3D body pose over
each camera's video, fits it onto ARKit's joints frame by frame, fills joints ARKit lost, and
writes `<Cam>.final.joints`. Processing always uses the best file: final, then the phone's own,
then the live stream. Run it by hand from the take inspector, or turn off the automatic run in
Settings → General.

## Phase 5: fingers, library, shared inbox

- **Fingers:** the final pass also runs Vision's hand pose on every other frame of each camera,
  measures how far each finger is curled and writes `<Cam>.hands.json`. Cameras are blended by
  confidence, short gaps are bridged, and hands nobody saw ease back to a relaxed pose. The
  skeleton gains the Mannequin finger bones (thumb/index/middle/ring/pinky _01…_03). Curls are
  a single bend per finger (no spread), and Vision drops hands it can't tell left from right.
  Takes processed before Phase 5 need the final pass run again to get fingers.
- **Library:** every take from every session in one table. Search, filter by session and
  rating, rate inline, double-click to open in Takes. Select several to send to Unreal or export
  them together; each is processed with its own session's calibration and performer.
- **Shared inbox:** Effigy and Reliquary both deliver through `~/Developer/unreal-drop`
  (UnrealDrop). Files land in `<Project>/Inbox/<Tool>/<Group>/` with a `.drop.json` manifest
  written last; one script, `Inbox/import_inbox.py`, imports everything waiting and skips what
  it already imported. Reliquary's Settings has a toggle to drop finished assets there too.

## Phase 6: capture to game

Settings → Unreal → *Capture to game*:

- **Auto-import** installs `Plugins/HearthInbox` in the project: a content-only editor plugin
  (Python, nothing to compile). Restart Unreal once; after that it checks the Inbox every few
  seconds while the editor is open (not during Play) and imports anything Effigy or Reliquary
  sent. `Inbox/import_inbox.py` still works by hand.
- **Retarget to MetaHuman:** the first take creates `IK_Effigy`, `IK_<body>` and
  `RTG_Effigy_To_<body>` in `/Game/Effigy/Retarget` (chains auto-mapped, MetaHuman A-pose
  aligned to Effigy's T-pose), then every take is retargeted to `A_<Character>_<Take>_MH` on the
  MetaHuman skeleton. The MetaHuman is the first one in the project, or the folder / Blueprint
  / body mesh you name. The Level Sequence uses the MetaHuman body and animation.
- **Send automatically** when a take is rated at or above a threshold (it must be processed and
  not sent yet).

Per take: record → rate → it appears in Unreal on your MetaHuman with a Sequence and dialogue.
The face is still processed in MetaHuman Animator. Check the retargeter's hands and feet once;
later takes reuse it.

## Imported animations

Library → **Import Animations…** (or drop files on the library) brings in animation from other
tools, so stock and purchased clips sit beside your takes:

- **BVH** and **glTF / GLB** are read directly. **FBX**, **USD / USDZ** and **DAE** are converted
  with Blender in the background (it must be installed; nothing opens on screen).
- Bones are matched by name — Mixamo, UE5 Mannequin / MetaHuman, Unity humanoid, Rigify,
  3ds Max Biped, Daz, Character Creator, CMU and ARKit rigs all work. Up axis, facing and units
  (cm, m) are worked out from the rest pose. Joints the file doesn't have (eyes, toes, extra spine
  segments, clavicles) are carried by the nearest bone; finger bones become finger bends.
- The clip is solved onto the Effigy skeleton exactly like a take, so preview, export and
  **Send to Unreal** (into `/Game/Effigy/Imported`, retargeted to your MetaHuman) all work the same.
- Select one item to preview it under the table (play, scrub, loop; character and skeleton).
  Takes preview there too.
- The inspector edits an imported clip without touching the file: **speed** (0.1×–4×), **In/Out**
  trim (pin to the playhead), **reverse**, **mirror**, **in place** (removes travel for cycles) and
  **root motion**. The preview follows as you drag.
- Stored in `~/Movies/Effigy/_Imported/<id>/`: `clip.json` (name, rating, edits), `motion.efm`
  (the clip on Effigy's joints) and `Source/` (a copy of the original).

Positions carry the motion, so bone twist the joints can't show (forearm roll) isn't kept.

## Shot camera (One-to-One Shot Plan, S1)

Takes → inspector → Export → **Camera in Unreal** picks one of the take's phones. Send to Unreal
then also sends `<Asset>.camera.json` (and, unless switched off, that phone's video), and the
import adds to `LS_<Asset>`:

- a **Cine Camera** keyed every frame with the phone's position and direction, in the same space
  as the body (session calibration and floor snap applied), on a 36 mm filmback with the focal
  length that gives the phone's exact field of view;
- a **camera cut** to it, so the Sequence plays through the phone's framing;
- the phone's video as a **media track** (copied to `Content/Movies/Effigy`, with a media source in
  `<Session>/Plates`). It isn't shown behind the camera yet; assign a media texture to view it.

The camera is placed with the same axis mapping the import used for the body: the importer
compares a few solved body points from the camera file with the imported animation's bones and
records the result under `camera` in `Inbox/import_report.json` ("matches the imported body
within … cm"). Film in landscape for a game shot; portrait works and gives a portrait filmback.
The lens centre is assumed to be the image centre, and one focal length is used for the take.

## Hero takes (One-to-One Shot Plan, S2)

- **Roles:** right-click a phone in the sidebar → **Use as the Hero Camera**. It's the camera
  filming the shot; the others are witnesses. New takes start with the hero as their shot camera
  (Takes → Export → Camera in Unreal changes it per take).
- **Solve:** the shot camera counts double where cameras disagree, so the result favours what the
  shot shows.
- **Match check:** after the final pass, Accuracy shows how closely the solve sits on the performer
  in the shot camera's own video: typical and worst-5% error in pixels of a 1920-wide image, frames
  over the 8 px target, pass or fail, and a graph over the take. It's saved in `accuracy.json`
  under `hero`. Vision's body points and Effigy's joints aren't exactly the same spots, so a
  perfect solve still reads a few pixels.

Not built yet from S2: the phone's hero viewfinder, re-anchoring to the floor marker mid-take,
and the scene origin in the Unreal level.

## Hand poses

Takes → inspector → **Hands**: add a held pose at the playhead (weapon grip, fist, open, point,
pinch, cupped or relaxed), pick the hands, and set its start and end from the playhead. Poses
ease in and out over 0.12 s and override the fingers the cameras saw; they show as a pink row
on the timeline. They're saved with the take and applied whenever it's processed or sent.

## Take preview

The Takes view shows any mix of three layers (toolbar at the top left of the preview):

- **Video:** a camera's own recording. The skeleton and character are drawn through that
  camera's lens (its recorded intrinsics, pose and calibration), so they sit on the performer.
  Pick the camera when there's more than one. Needs takes recorded with this version of
  Effigy Camera (it writes `<Cam>.camera.json`) and the phone's files received.
- **Skeleton:** the solved Effigy skeleton, always drawn on top.
- **Character:** the built-in character (Quaternius "Universal Base Characters", CC0 — a textured,
  skinned human on a UE5 Mannequin skeleton, in `Effigy/Resources/PreviewCharacter.usdz`), the
  simple capsule mannequin, or **Load Character…** for a rigged `.usdz`, `.scn`
  or `.dae` whose bones use UE5 Mannequin / MetaHuman names. Its bind pose (T or A) is lined up
  to Effigy's automatically and it's scaled to the performer's hip height. To use a MetaHuman,
  export its body from Unreal or Blender as USD.

With Video off it's a free 3D view: drag to orbit, scroll to zoom.

## Accuracy (plan phases A–G)

- **A · Measure:** every take gets an accuracy report (`accuracy.json`, Takes → inspector →
  Accuracy): how well the solve lines up with each camera's video, bone steadiness, foot slide,
  share of frames measured by 2+ cameras, and the marker-touch test (touch the floor marker's
  centre during a take). **Compare With Reference…** imports a BVH of the same performance from
  another system and reports joint error after lining it up in time and space. Synthetic multi-camera
  scenes run in `swift test`.
- **B · Triangulate:** the final pass now also runs Vision's 2D body and hand detection on every
  frame of every camera (`<Cam>.keypoints`, using the lens data in `<Cam>.camera.json`). With two or
  more calibrated cameras, each joint is triangulated from where the cameras agree; a camera that
  disagrees is dropped for that joint.
- **C · Solve the whole take:** the triangulated points are refined over the whole take at once:
  robust reprojection in every camera, smooth motion and steady bone lengths. The phones' own 3D
  only fills joints the 2D detector doesn't have (spine, toes).
- **D · Calibrate with the body:** **Refine Calibration From This Take** tunes each camera's full
  position, focal length and lens distortion against the performer, and reports each camera's
  error before and after.
- **E · Live:** joint limits (no impossible twists or folds) in every solve, and the live view
  filters joint angles rather than positions.
- **F · Fingers:** with a hand seen by two cameras, every finger segment gets its own bend plus
  a spread, instead of one curl per finger. Held hand poses still override.
- **G · Mac cameras:** sidebar → **Add a Mac Camera** uses webcams or Continuity Camera as extra
  angles, tracked on the Mac with Vision and trusted less than phones. Place one in the room by
  recording a take with your phones and refining calibration from it.

## Output

Takes are written as glTF binary (`.glb`) on an Effigy skeleton whose bones are named like the
UE5 Mannequin (root, pelvis, spine_01…05, neck_01…02, head, clavicle/upperarm/lowerarm/hand,
thigh/calf/foot/ball, and the fingers). Right-click an imported animation → Retarget Animations to put it on
Manny, Quinn or a MetaHuman. BVH export is there for Blender and MotionBuilder.

Sessions live in `~/Movies/Effigy/<Session>/`: `session.json`, `calibration.json`,
`performer.json`, and `Takes/<Take>/` with each device's `.joints`, the phone's full `.mov`,
and `take.json`.

## Layout

```
EffigyKit/            shared Swift package + tests (swift test)
Effigy/               Mac app (App/, Views/, Effigy.icon)
EffigyCamera/         iOS/iPadOS app (App/, Views/, EffigyCamera.icon)
Effigy.xcodeproj      both apps; folders are synced, so new files are picked up automatically
scripts/build.command build, test, install
```
