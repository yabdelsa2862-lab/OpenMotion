# OpenMotion

An iPhone app that works as an **autonomous camera operator and editor** for a phone gimbal. Press record: it finds
the subject, keeps them framed, decides the shot with Apple Intelligence, and cuts a short vertical reel afterwards.
It also lets you **track in any app**, which is useful when the gimbal's own motion tracking only works inside the
maker's app.

## What it does

- **Tracking** on the phone: people (face + body pose), objects, vehicles, groups. Reads which way each camera
  turns by itself (auto-calibration), for front and rear cameras and all four ways of holding the phone.
- **AI director** (Apple Intelligence, on device): picks who or what to film and how tight, ignores reflections and
  screens, and can look at the camera picture (iOS 27).
- **Gestures**: point at a person or thing and it goes there; an open hand brings it back; look at someone and it
  follows them. It shakes its head ("no") when there is nothing worth filming.
- **Voice / typed commands**: "follow the person on the left", "wide shot", "come back".
- **Auto-editor**: from the raw recording it picks the best 1.5–4 s clips and exports a 9:16 reel to Photos.
  The original recording is kept.
- **Ultra-wide tracking** on rear cameras that have it: the main lens records while the ultra-wide watches.
- **Screen tracking extension**: steers the gimbal while another app records (DJI Bluetooth only).
- Apple Watch remote, Live Activity, and a PC / iPad remote view.

## Gimbals

| | |
|---|---|
| DJI Osmo Mobile SE | tested |
| Gimbals with Apple **DockKit** (Insta360 Flow, Hohem iSteady, Ugreen, DJI Osmo Mobile 8 …) | built on Apple's API, **not yet tried on real hardware** |
| Other DJI Osmo Mobile models | same Bluetooth path, untested |
| Anything else | works as camera + director + editor; needs a driver for pan/tilt |

Details, and how to add your gimbal: [docs/GIMBALS.md](docs/GIMBALS.md).

## Build it

Needs Xcode 26+ (iOS 26 SDK), [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) and an
iPhone. Apple Intelligence features need a device that supports it.

```bash
git clone <this repo's URL>
cd OpenMotion
cp Config/Local.xcconfig.example Config/Local.xcconfig   # put in your bundle id and Apple Team ID
xcodegen generate
open OsmoAIDirector.xcodeproj
```

Run it on your phone from Xcode. The project file is generated, so it is not in the repo.

### Make an IPA

```bash
scripts/build-ipa.sh             # signed for your own devices (uses the Team ID in Config/Local.xcconfig)
scripts/build-ipa.sh --unsigned  # unsigned, for AltStore / SideStore / Sideloadly to sign
```

The result is `dist/OpenMotion.ipa`. Note: a free Apple account cannot sign the Watch app and the extensions with
an app group; if signing fails, remove those targets from `project.yml` for a phone-only build.

## Layout

```
Sources/        the app (Camera, Tracking, AIDirector, BLE, Views, Remote …)
SharedGimbal/   pan/tilt PID control and the DJI protocol, shared with the extension
Broadcast/      screen-tracking extension     Watch/ LiveActivity/   Watch app and Live Activity
Shared/         values shared by all targets  Config/                build settings
scripts/        IPA build, icon generator     docs/                  gimbal support notes
```

## Privacy

Everything runs on the phone. The camera picture never leaves the device, and no account or key is needed. The
optional remote view only listens on your local network and needs a 6-digit PIN shown in the app.

## Licence

MIT. See [LICENSE](LICENSE). `Sources/Models/YOLOv3Tiny.mlmodel` is the YOLOv3-tiny detector (Redmon & Farhadi, [darknet](https://github.com/pjreddie/darknet))
as a Core ML model, and keeps its own licence.
