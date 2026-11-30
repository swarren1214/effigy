# Effigy

Markerless motion capture for The Hollow Saint: 1–4 iPhones or iPads track the performer with
ARKit and stream to a Mac, which fuses them into one skeleton and sends animation to Unreal.

- **Effigy** (Mac) — pairing, live wall, calibration, takes, cleanup, export, Unreal inbox.
- **Effigy Camera** (iPhone and iPad, one universal app) — body tracking, streaming, local recording.
- **EffigyKit** (Swift package) — everything shared: protocol, pairing, fusion, solver, exporters.

Plan: see "Effigy — Implementation Plan" (Claude doc). This build covers Phases 1 and 2.

## Build

Double-click `scripts/build.command`. It runs the EffigyKit tests, builds and installs
`/Applications/Effigy.app`, builds Effigy Camera and installs it on any iPhone or iPad that's
plugged in by USB and unlocked. Output goes to `build.log`.

Or open `Effigy.xcodeproj` in Xcode and run the `Effigy` or `EffigyCamera` scheme.
Requires Xcode 26+, macOS 26+, iOS 26+, and a device with an A12 chip or newer for body tracking.

## Use

1. Open Effigy on the Mac. Open Effigy Camera on each device (same Wi-Fi).
2. On the Mac click **Add a Phone…**, tap the Mac on the device, type the 6-digit code.
3. **Calibrate:** print the floor marker (exactly 20 cm), lay it flat in the middle, run the
   three steps (marker, walk, T-pose).
4. **Live:** type a take name and press **Record** (⌘R). Press again to stop.
5. **Takes:** review, adjust cleanup, then **Send to Unreal Inbox** (choose the project in
   Settings first) or **Export File…**.
6. In Unreal: Tools → Execute Python Script… → `<Project>/Effigy/import_effigy.py`.

## Output

Takes are written as glTF binary (`.glb`) on an Effigy skeleton whose bones are named like the
UE5 Mannequin (root, pelvis, spine_01…05, neck_01…02, head, clavicle/upperarm/lowerarm/hand,
thigh/calf/foot/ball). Right-click an imported animation → Retarget Animations to put it on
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
