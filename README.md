# CameraBar

CameraBar lives in `~/Projects/CameraBar`; its data and tools are in a separate local `~/Projects/home-cameras` project
(C driver, ignore zones, alert settings, `events/`). The paths below starting with `../` mean that project.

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
  built-in AI upscaling and Vision recognition in-process, and people found by Apple's Core ML YOLOv3 inside the
  motion (`Models/YOLOv3FP16.mlmodel`, 124 MB, from developer.apple.com/machine-learning/models, not in git:
  download it there; without it the older scene-label and shape rules are used); pictures `_compare.jpg`, `_ai.jpg`, `_person.jpg`.
- **Incidents** (`VideoWriter.swift`): one per camera, ends after 60 s without motion; `video.mp4` is written live
  as H.265 by Apple's encoder: camera enlarged 2x, line noise removed, temporal noise reduction, light sharpening,
  camera colours (~1 MB a minute).
- **Alerts** (`Store.swift`): one per incident for a person or vehicle, photo through a Telegram bot
  (`../notify/notify.json`). Switches (paused cameras, alerts on/off) are kept in
  `~/.config/home-cameras/settings.json`.
- **Home pause** (`Presence.swift`): while someone is home according to [PresenceBar](https://github.com/frichez/PresenceBar)
  (`get PresenceBar` through AppLink, read every minute), motion detection is paused on camera 1 (indoors;
  `"home_pause_cameras"` in `settings.json` for others). When PresenceBar can't tell, the cameras are watched.
- **Lamp** (`Lamp.swift`): a Wi-Fi bulb from the Smart Life app (Tuya), switched on the home network with Tuya's
  local protocol 3.3 (TCP 6668, AES-128-ECB, CRC32; address found from its UDP 6667 broadcast), no cloud. The
  panel's lamp button switches it; **Auto** keeps it on while camera 1 is watching (nobody home, not paused) and
  off otherwise. Its id and local key are read from `~/.config/home-lamp/devices.json`, written once by a Smart
  Life login (outside this repo); without that file, or while the bulb isn't found on the network (checked every
  minute), the lamp row is hidden. macOS asks once for Local Network
  access.
- **Telegram commands** (`/photo`, `/lamp`, `/pause 1`, …) are in
  [CommandBridge](../CommandBridge/README.md), through this API: `do CameraBar photo {"camera": 2}` saves the live
  picture as a temporary JPEG and returns its path; `do CameraBar lamp {"on": true}` switches the lamp.
- The Mac is kept from idle-sleeping while CameraBar runs; the stream reconnects by itself. `pkill` / SIGTERM
  quits like the Quit button, so a running incident is finished (video closed, row written).

The panel shows the live quad picture (click it for a larger live window with the ignore zones), a switch per
camera and **Pause all**, the iPhone alerts switch, the home-pause switch with who is home, and the latest incidents (click one to
open its video). It does not add itself to the login items. Only one program can use the Dazzle: quit CameraBar
before using `../view.sh` or `../record.sh` (the panel offers to stop them when they hold the Dazzle).

Testing: `open build/CameraBar.app --args -testEventCamera 4` forces one event on camera 4 after 5 s.

## API (AppLink)

Other apps on this Mac use CameraBar through AppLink (`Sources/AppLink.swift`, `Sources/CameraAPI.swift`):
distributed notifications, no port and no server. The protocol is described in CommandBridge's README
(`~/Projects/CommandBridge`).

- `get CameraBar`: cameras with their names and live status, paused ones (since when), ones held while someone
  is home, motion now, problems, whether iPhone alerts are on, the lamp (on, auto, problem), and today's incidents
  (start, seconds, camera, recognised, real, alert_sent).
- `do CameraBar pause` / `resume`, with `{"cameras": [1, 2]}` or for all cameras.
- `do CameraBar photo`, optionally `{"camera": 2}`: the live picture saved as a temporary JPEG,
  `{"file", "caption"}`; the caller deletes the file.
- `do CameraBar lamp`, optionally `{"on": true, "why": "Telegram"}`: reads or switches the lamp, `{"on", "auto"}`.
- event `incident` `{"camera", "found", "time", "alerts_on"}`: once per incident, when a person or vehicle
  is first recognised.

CommandBridge uses these for "Alexa, quoi de neuf caméras", "caméras en pause" / "reprise", and to say
"Personne détectée dans l'allée" (only while iPhone alerts are on), and for the Telegram commands. All the voice
and chat handling is in CommandBridge.
