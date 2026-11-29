# CameraBar: technical notes

How CameraBar works inside: hardware, detection rules with their measurements, files, code and API. For using
it, see the [README](../README.md).

Watching an **ELRO CS74Q** quad CCTV processor (4 cameras) on the Mac through a **Pinnacle Dazzle DVC100**
USB video grabber (USB `2304:021a`, Empia EM2820 + Philips SAA7113), with motion detection, Apple AI pictures,
incident videos and iPhone alerts. No kernel extension and no Pinnacle software: macOS leaves the vendor-class
video interface unclaimed, so libusb drives it directly, with the register sequences of the Linux `em28xx` and
`saa7115` drivers.

Wiring: CS74Q **MONITOR VIDEO** (yellow) → Dazzle yellow input. Keep the CS74Q on **fixed quad view**.
The tooling was started on Windows (see [windows/HANDOVER-windows.md](../windows/HANDOVER-windows.md) for the findings and the CS74Q
menu; the original scripts are in `windows/`), then ported to Python on the Mac and finally to Swift.

## Command-line tools (C + ffmpeg)

```bash
brew install libusb ffmpeg
make -C tools               # builds tools/dvc100 (the C driver)
tools/dvc100 -s             # decoder status: signal locked? 50/60 Hz?
tools/view.sh               # enhanced live quad view in ffplay (destripe, denoise, contrast/colour, sharpen)
tools/view.sh -c 4          # one camera enlarged (1=TL 2=TR 3=BL 4=BR)
tools/view.sh -r            # raw, for comparison
tools/record.sh out.mp4 60  # record 60 s to H.264 MP4 (omit seconds = until Ctrl-C)
```

`dvc100` writes raw YUYV 4:2:2 720×576 @ 25 fps (PAL) to stdout. Options: `-i composite|svideo`, `-n frames`,
`-N` (NTSC 720×480), `-v` (fps stats). Only one program can use the Dazzle at a time: quit CameraBar before using
these tools (CameraBar's panel offers to stop them when they hold the Dazzle).

## Ignore zones (`zones.json`)

Motion inside these polygons never triggers an event. Each polygon is a list of `[x, y]` points in pixels of the
camera's tile (346×278, 0,0 at the tile's top-left). Camera 4 has one zone over the road in its top-right corner,
so passing cars don't trigger events. CameraBar's live window shows the zones darkened with a yellow outline.

## Line noise

The CS74Q adds horizontal stripes that drift over time (periods of about 2.9 and 6.4 rows were measured). They
average out over many frames but stay in a single frame, and AI upscaling would sharpen them. CameraBar removes them
per frame (`LineNoise.swift`): a vertical low-pass above 0.28 cycles/row (real vertical detail stops at 0.25
because the CS74Q repeats each field), plus adaptive notches at any sharp peak of the vertical spectrum. Frames are
read without a deinterlacer, which would shift the stripes to a frequency the filter can't separate from detail.

## Incidents and motion events (`events/`)

Motion triggers that follow each other **on the same camera** form one **incident**: it starts with the camera's
first trigger and ends after 60 s without motion on that camera (at most 15 min per video). Someone arriving by car
and walking to the door is one incident; walking on from the driveway (camera 4) to the terrace (camera 3) makes
two. Each incident gets a folder `events/YYYY-MM-DD/incident_HH-MM-SS_camN/` with:

- `video.mp4`: that camera only, enlarged 2× (692×556), from 5 s before its first motion to the end, in the
  camera's own colours: line noise removed, temporal noise reduction, light sharpening, H.265 (~1 MB a minute);
- one set of pictures: `camN_HH-MM-SS_compare.jpg` (raw with box | Apple AI | person close-up), `_ai.jpg` and
  `_person.jpg`, from the trigger whose picture went to the iPhone (else the first one with a person or vehicle,
  else the first trigger); the other triggers' pictures are deleted when the incident ends. No close-up when
  the motion covers more than 60% of the picture's width or height.

`events/incidents.csv` has one row per incident (start, end, camera, what was recognised, whether an alert went
out), `events/events.csv` one row per trigger, and everything is logged to `events/watch.log`.

## What's in the picture (YOLO + Apple Vision)

iPhone alerts only go out for a **person or vehicle** (`alert_on` in `notify/notify.json`); birds, cats, insects,
leaves and light changes are saved on the Mac but don't alert.

**People: YOLO.** After each trigger, Apple's Core ML **YOLOv3** object detector (`Models/YOLOv3FP16.mlmodel`,
124 MB from developer.apple.com/machine-learning/models, not in git) looks at a square crop around the motion box in
3 frames (trigger, +0.5 s, +1 s), enlarged by the Apple AI upscaler. Only a person *inside the motion* counts: one
frame at 0.6, or two frames of the incident at 0.3, or a person inside the motion on the whole AI picture at 0.45
(a dim person at dusk can be lost on the enlarged crop: the terrace on 28/11 17:11 scored 0.00 there, 0.52 on the
whole picture) ("person (YOLO)" in the log, which also shows each trigger's best score). Not frames with light at the lens at night (below). Tested on 3,369 frames of the 208 incidents of 27-29/11:
7 of the 8 people found, none of the false alarms (spider on camera 1, water drop on camera 3, insects on camera 4,
a lamp switching off). Vision's close-up check (below) still counts a person too.
Before 29/11 people came from Vision's whole-picture "people" label, which is a guess about the scene (an empty
living room scores 0.20-0.23), plus the dim-person and shape rules: that gave ~58 false alerts in two days. CameraBar
goes back to those rules only when the model file is missing ("person detector: no YOLOv3" in the log).

**Vehicles: Apple Vision** looks at the AI picture, the close-up and 8 frames spread over the trigger's video.

**Shape rule** (only without YOLO): a person far away (about 25×70 pixels) is too small for Vision, so a motion box at least twice as
tall as it is wide and at least 15% of the picture's height also counts as a person ("person (shape)" in the log).
Birds, leaves and shadows make wide or square boxes. Vision is still needed for people close by (big, wide boxes),
and for vehicles. If the check can't run, the alert is sent anyway. Thresholds are in `AppleAI.swift`
(`Recognition`) and `Watcher.uprightShape`.
Not at night when the box is partly white-hot (at least 4% of it, in 2 frames): that is the camera's own infrared on
an insect or a web at the lens, not a body (people at night: 0-0.3%; the insects on camera 4 on 28/11: 8-17%).
`Watcher.glare`.
Not either when the box is back to how it was within 0.2 s: something fell past the lens in a flash (a water drop on
camera 3 on 29/11 08:09, top to bottom in 3 frames); a person keeps the box changed. Of the 633 person events on disk,
only that drop and one insect match. `Flash` in `Motion.swift`.

**Parked car:** the car parked in the driveway is in every Driveway picture, so a vehicle only counts where the
motion is: in the close-up, or, when the motion is too big for one, only if no vehicle was in the picture just
before the motion started. On the close-up a lower person score (0.20) is enough.

**Cars at night:** in the dark Vision sees no car, only its lights. Two bright round lights side by side inside the
motion, in at least 2 of the event's frames, count as a vehicle ("vehicle (lights)" in the log). On the 30 night
incidents of 27-28/11 only the two car arrivals had such a pair; lamps switching on and light patches don't.
Close to the camera both headlights glare into one wide blob shaped like a dumbbell (two lobes, narrower middle):
that counts too. Both rules run on the driveway camera (4) only: indoors a bright window or floor can look alike.
Tested on all 115 videos on disk (28/11): only the 3 driveway car arrivals match.
Lights under 20 pixels don't count: that is a car passing on the street past the driveway (3x3 px on 28/11 23:28).

**Dim people** (only without YOLO): at night or far away a person scores low but steadily ("people" 0.12-0.29 on most frames),
where leaves, shadows and light reach 0.12 on at most 4 of 9 frames: 0.12 on 2/3 of the pictures also counts as a
person. **No pets:** Apple's animal recogniser called people at night "cat", so cats and dogs are not looked for.

**Night mode:** at dusk and dawn the cameras switch to or from infrared, and the picture's brightness changes over
about 3 seconds. Motion detection scales its background to the picture's brightness, so a whole-picture fade is
not motion, and after a sudden change (a lamp) it waits until the picture is steady again (`Motion.swift`).

## iPhone alerts (`notify/`)

One alert per incident, e.g. "Person: Driveway", with the time and the AI picture with the motion box (close-up
below it), through **Telegram** (`telegram_token`, `telegram_chat` in `notify/notify.json`; keep it private):
a private bot sends the picture itself to your chat. Set it up
once: in Telegram, talk to **@BotFather**, `/newbot`, pick a name; then run `notify/telegram-setup.sh` in a
terminal, paste the token (hidden) and send the bot a message when asked. The pictures are stored by Telegram.
The same chat takes commands while CommandBridge runs (`~/Projects/CommandBridge`): `/photo` (the 4 cameras now),
`/photo 2` (one camera), `/status`, `/home`, `/heat`, `/heat office on`, `/lamp on|off`, `/pause 1`,
`/resume 1`, `/help` (tap the menu button next to the text field). Only your chat is answered.
Until 29/11 alerts also went through ntfy, with the picture in a Cloudflare Worker; on iOS some ntfy alerts never
showed, so that channel was removed.

Edit `names` or `alert_on` in `notify.json`; remove the two `telegram_` keys to stop the alerts. Alerts only come
while CameraBar runs and the Mac is awake. Test: `notify/test.sh 30` (sends in 30 s; lock the phone).

## Code

- **Driver** (`Capture.swift`): the EM2820 + SAA7113 setup and isochronous capture, on libusb.
- **Detection** (`Motion.swift`, `LineNoise.swift`): same detector, thresholds, ignore zones (`zones.json`) and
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
  (`notify/notify.json`). Switches (paused cameras, alerts on/off) are kept in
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
  [CommandBridge](../../CommandBridge/README.md), through this API: `do CameraBar photo {"camera": 2}` saves the live
  picture as a temporary JPEG and returns its path; `do CameraBar lamp {"on": true}` switches the lamp.
- The Mac is kept from idle-sleeping while CameraBar runs; the stream reconnects by itself. `pkill` / SIGTERM
  quits like the Quit button, so a running incident is finished (video closed, row written).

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

## Notes

- Bandwidth: alt setting 7 (3×1024 bytes/microframe), ~20.8 MB/s, 25 fps, no drops.
- The CS74Q repeats each field, so there is no combing.
- The outdoor cameras' infrared lights don't work (black picture at night).
- Audio is not handled.
