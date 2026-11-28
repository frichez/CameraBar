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
  (`http://127.0.0.1:8787/presence`, read every minute), motion detection is paused on camera 1 (indoors;
  `"home_pause_cameras"` in `settings.json` for others). When PresenceBar can't tell, the cameras are watched.
- The Mac is kept from idle-sleeping while CameraBar runs; the stream reconnects by itself.

The panel shows the live quad picture (click it for a larger live window with the ignore zones), a switch per
camera and **Pause all**, the iPhone alerts switch, the home-pause switch with who is home, and the latest incidents (click one to
open its video). It does not add itself to the login items. Only one program can use the Dazzle: quit CameraBar
before using `../view.sh` or `../record.sh` (the panel offers to stop them when they hold the Dazzle).

Testing: `open build/CameraBar.app --args -testEventCamera 4` forces one event on camera 4 after 5 s;
`--args -presenceURL http://127.0.0.1:8799/presence` reads presence from a test server instead of PresenceBar.

## Alexa (optional)

When AlexaBridge (`~/Projects/AlexaBridge`) runs, CameraBar speaks on the Echo once per real incident ("Personne
détectée dans l'allée"), unless iPhone alerts are switched off. It also answers "Alexa, quoi de neuf caméras",
"caméras en pause" and "caméras reprise" (see `Sources/Voice.swift`, `Sources/AlexaLink.swift`).
Without AlexaBridge, nothing changes.
