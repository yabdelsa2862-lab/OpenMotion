# Gimbal support

OpenMotion does the thinking on the phone (find the subject, decide the shot, work out how far to turn) and then
sends a **pan/tilt speed** to the gimbal. Supporting a gimbal means knowing how to send that one number pair.

| Gimbal | How | Status |
|---|---|---|
| DJI Osmo Mobile SE | DJI Bluetooth protocol (`SharedGimbal/DUMLProtocol.swift`) | **Tested** |
| Other DJI Osmo Mobile models | Same code path (service `FFF0`). Newer models may differ | Untested |
| Any gimbal that supports Apple **DockKit** (Insta360 Flow / Flow Pro, Hohem iSteady, Ugreen, DJI Osmo Mobile 8 …) | Apple's API, no vendor protocol (`Sources/BLE/DockKitGimbal.swift`) | Written to Apple's documented API, **not yet tried on real hardware** |
| Anything else | No speed control yet. The app still works as a camera, director and auto-editor (virtual gimbal mode) | See below |

## DockKit gimbals

Dock the phone and connect the gimbal in iOS as the maker describes. OpenMotion notices it, turns off the system's
own tracking and steers the gimbal itself. If a maker does not allow motor control from apps, the app shows
"This gimbal does not allow motor control from apps" and you can still use the system's own tracking. Reports
from real gimbals are welcome: open an issue with the model and the `DOCK` lines from the Xcode console.

The "track inside other apps" screen-broadcast extension uses the DJI protocol only. DockKit gimbals already track
in other camera apps through iOS itself.

## Adding another gimbal

1. Open **BLE Inspector** in the app (it lists the services, characteristics and every packet sent and received).
2. Find the characteristic the maker's app writes to, and capture what it sends while you move the joystick in the
   maker's own app (Apple's *PacketLogger*, from the Additional Tools for Xcode, can record it).
3. Add a driver beside `DockKitGimbal.swift` with one method that turns `(yaw, pitch)` in -1...1 into those bytes,
   and route to it in `OsmoBLEManager.dispatchVelocityPackets` the way `usingDockKit` does.
4. The pan/tilt direction does not need to be known in advance: the app measures it itself (Auto-calibrate).

Please only add protocols you have verified on a real device.
