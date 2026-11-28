# CameraBar

CameraBar lives in `~/Projects/CameraBar`; its data and tools are in a separate local `~/Projects/home-cameras` project
(C driver, ignore zones, alert settings and Cloudflare Worker, `events/`). The paths below starting with `../` mean that project.

Menu bar app for the ELRO CS74Q cameras through the Pinnacle Dazzle DVC100. **100% Swift** (it replaced the
earlier Python watcher; the C driver `../dvc100.c` remains only for the command-line tools `view.sh` / `record.sh`).

```sh
./build.sh --run        # needs: brew install libusb
```

- **Driver** (`Capture.swift`): the EM2820 + SAA7113 setup and isochronous capture, on libusb.
- **Detection** (`Motion.swift`, `LineNoise.swift`): same detector, thresholds, ignore zones (`../zones.json`) and
  line-noise filter as the earlier Python version (checked frame by frame: same hits, same boxes, colour
  conversion identical to OpenCV, filter within 0.24/255). Only the quad view is watched; the CS74Q menu or full screen raise nothing.
- **Events** (`Watcher.swift`, `AppleAI.swift`): composite (background median + sharpest subject frame), Apple's
  built-in AI upscaling and Vision recognition in-process, plus the shape rule (tall, narrow motion box = person); pictures `_compare.jpg`, `_ai.jpg`, `_person.jpg`.
- **Incidents** (`VideoWriter.swift`): one per camera, ends after 60 s without motion; `video.mp4` is written live
  as H.265 by Apple's encoder: camera enlarged 2x, line noise removed, temporal noise reduction, light sharpening,
  camera colours (~1 MB a minute).
- **Alerts** (`Store.swift`): one per incident for a person / vehicle / cat / dog, photo through a Telegram bot
  and/or picture via the Cloudflare Worker + text via ntfy (`../notify/notify.json`). Switches (paused cameras, alerts on/off) are kept in
  `~/.config/home-cameras/settings.json`.
- **Home pause** (`Presence.swift`): while someone is home according to [PresenceBar](https://github.com/frichez/PresenceBar)
  (`get PresenceBar` through AppLink, read every minute), motion detection is paused on camera 1 (indoors;
  `"home_pause_cameras"` in `settings.json` for others). When PresenceBar can't tell, the cameras are watched.
- The Mac is kept from idle-sleeping while CameraBar runs; the stream reconnects by itself.

The panel shows the live quad picture (click it for a larger live window with the ignore zones), a switch per
camera and **Pause all**, the iPhone alerts switch, the home-pause switch with who is home, and the latest incidents (click one to
open its video). It does not add itself to the login items. Only one program can use the Dazzle: quit CameraBar
before using `../view.sh` or `../record.sh` (the panel offers to stop them when they hold the Dazzle).

Testing: `open build/CameraBar.app --args -testEventCamera 4` forces one event on camera 4 after 5 s.

## API (AppLink)

Other apps on this Mac use CameraBar through AppLink (`Sources/AppLink.swift`, `Sources/CameraAPI.swift`):
distributed notifications, no port and no server. The protocol is described in AlexaBridge's README
(`~/Projects/AlexaBridge`).

- `get CameraBar`: cameras, paused ones (since when), ones held while someone is home, problems, whether
  iPhone alerts are on, and today's incidents (start, seconds, camera, recognised, real, alert_sent).
- `do CameraBar pause` / `resume`, with `{"cameras": [1, 2]}` or for all cameras.
- event `incident` `{"camera", "found", "time", "alerts_on"}`: once per incident, when a person, vehicle or pet
  is first recognised.

AlexaBridge uses these for "Alexa, quoi de neuf caméras", "caméras en pause" / "reprise", and to say
"Personne détectée dans l'allée" (only while iPhone alerts are on). All the voice handling is in AlexaBridge.
