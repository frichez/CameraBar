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
so passing cars don't trigger events. On 30/11 it was enlarged to the top band and the whole lit corner across the
road (`[150,0] [346,0] [346,100] [222,80] [222,36] [150,36]`): at night passing cars' headlights light that corner,
and the lights rule took it for a car in the driveway (6 alerts on 29-30/11). Replayed through the detector on all
camera 4 incidents with a person or vehicle, the 6 no longer trigger; the people are still caught, 1-2 s later when
they come in by that corner, and the arrival at night of 29/11 22:11 is still a vehicle by its lights. A car
arriving at night now starts its incident when it turns into the driveway, not when its lights reach the corner. CameraBar's live window shows the zones darkened with a yellow outline.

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

**Live check between the triggers** (`Watcher.liveCheck`). A trigger comes at most every 10 s and looks at 1 s of
video, so a person who is hidden or half out of the picture at those moments is missed. On 29/11 13:48 someone walked
from the car to the house and back on camera 4 for about 15 s: YOLO scored 0.9-0.99 between the triggers, at most
0.35 at them, and no alert went out. So while an incident runs and its camera sees motion, YOLO also looks at the
whole live picture every half second (about 15 ms). A person inside the live motion box at 0.6, twice in the
incident, starts an event at once, counted as a person ("person seen live" then "person (YOLO live)" in the log).
Not with light at the lens. It stops once the incident has alerted.

On 30/11 08:43 a car parked on camera 4 in bright morning light and two people got out: nothing was recognised. On
the whole picture the people, small and washed out, scored 0.02-0.65. So the live check also looks at pieces of the
picture (`Yolo.scorePieces`: 200×200 squares on a 3×2 grid, enlarged 2x to 416, those overlapping the motion, a
person counting inside the motion only), where they reach 0.63-0.90. The person score is the best of the two.
Replayed on all 290 incidents of 27-30/11: no incident with nothing recognised confirms, and the people are found
in more incidents, sooner (29/11 12:45 and 30/11 08:43 now, 30/11 08:09 at 95 s instead of 106 s).

On the driveway the live check also looks for a **car arriving**: YOLO's car score inside the motion at 0.8, and
under 0.3 in the same box on the picture from 0.6 s before the incident started (`Incident.before`), twice ("vehicle
seen live", "vehicle (YOLO live)"). The second test leaves out the parked car, which scores 0.6-0.85 whenever someone
walks past it. On the 117 camera 4 videos only the 08:43 arrival passes (0.88-0.99, 1.7 s after the first motion).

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

The arrival of 30/11 18:00 was missed. The car turned in at an angle, so its two lights were only 1.7 times a light's
size apart; the rule asked for 2 times (`Headlights.pairGap`, now 1.7). Its pair was also seen only for 1 s, mostly
in the ignore zone, and once parked one headlight was hidden. So a second rule counts **one headlight driving in**:
a light inside the motion that moves at least 40 px over the event's frames, steadily (no jump over 15 px between
two frames, size within 2x), seen in at least 10 of them (`Headlights.travelling`). Lamps don't move. Replayed
through the detector with the zones, the event filter and the event box on all 92 driveway videos (30/11): the two
rules together match only the 5 car arrivals at night (tonight's: pair in 4 frames, light moving 60 px). Without the
ignore zone the looser pair would also take passing cars on the road; the zone keeps them out.

Each light is followed on its own: in the next frames, the nearest light within 15 px (up to 2 frames missed). On
1/12 18:06 the first version, which followed "the biggest light inside the box", missed an arrival: the car's two
headlights entered the box one after the other (about 120 then 260 pixels), and the jump from one to the other
broke the size rule; the pair itself showed in only 1 frame. Replayed on the 47 driveway videos then on disk, the
new version matches the same 7 videos as before (all car arrivals), the 18:06 one at its first trigger.

**Walking in the dark: tried and removed.** The outdoor cameras' infrared doesn't work, so before dawn the
driveway is almost black (mean grey 11). On 1/12 07:33 two people walked from the door to the street and changed
only 30-100 pixels a frame, where an event needs about 1,000: no event at all. A tracker of faint changes (every
0.2 s while the picture was dark: the centre of the pixels more than 15 grey levels away from 0.2 s before, followed
until it had moved 80 px) found them, and replayed on the 251 videos on disk it fired only on real people. Live, it
fired 7 times in 90 minutes at dusk on 1/12 with nobody there, each with a box covering (nearly) the whole picture: the live
picture in the dark has faint noise all over, which the saved videos don't keep (their compression smooths it
away), and the noise's centre drifted far enough. It was removed the same day. A new attempt has to be tested on
live frames, not on the saved videos, and needs the changes grouped in a person-sized area.

**Dim people** (only without YOLO): at night or far away a person scores low but steadily ("people" 0.12-0.29 on most frames),
where leaves, shadows and light reach 0.12 on at most 4 of 9 frames: 0.12 on 2/3 of the pictures also counts as a
person. **No pets:** Apple's animal recogniser called people at night "cat", so cats and dogs are not looked for.

**Night mode:** at dusk and dawn the cameras switch to or from infrared, and the picture's brightness changes over
about 3 seconds. Motion detection scales its background to the picture's brightness, so a whole-picture fade is
not motion, and after a sudden change (a lamp) it waits until the picture is steady again (`Motion.swift`).

## iPhone alerts (`notify/`)

One alert per incident, e.g. "Person: Driveway", with the time and the AI picture with the motion box (close-up
below it). CameraBar writes the picture as a temporary `camerabar-alert-*.jpg` and asks CommandBridge
(`do CommandBridge alert {"file", "title", "text", "filename"}`, AppLink, 45 s timeout). CommandBridge sends it to
the Telegram chat as a photo (bot in `~/.config/home-alexa/telegram.json`), deletes the file and answers whether
Telegram took it. If not (CommandBridge not running, Telegram refused), the incident isn't marked as alerted, the
log says "notification failed: …", and the next trigger of the incident tries again.

`notify/notify.json` holds `names` (camera names, also used in the panel) and `alert_on` (default person and
vehicle). The **iPhone alerts** switch is in `settings.json`.

History: until 29/11 CameraBar sent to Telegram itself (token in `notify.json`), and before 29/11 also through
ntfy, with the picture in a Cloudflare Worker (on iOS some ntfy alerts never showed).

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
- **Alerts** (`Store.swift`, `Notifier`): one per incident for a person or vehicle; the photo is sent by
  CommandBridge (`do CommandBridge alert`). Camera names and `alert_on` in `notify/notify.json`. Switches (paused cameras, alerts on/off) are kept in
  `~/.config/home-cameras/settings.json`.
- **Home pause** (`Presence.swift`): while someone is home according to
  [PresenceBar](https://github.com/frichez/PresenceBar) (`get PresenceBar` through AppLink, read when PresenceBar's
  `change` event says someone came or left, at the start, when PresenceBar starts or quits, and once more when the
  last reading is 25 min old, since PresenceBar sends nothing when it can't read the router; no polling), motion
  detection is paused on camera 1 (indoors; `"home_pause_cameras"` in `settings.json` for others). When PresenceBar
  can't tell, the cameras are watched.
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
- The Mac is kept from idle-sleeping while CameraBar runs; the stream reconnects by itself, after a USB error and
  also when the picture freezes. On 3/12 the Dazzle kept giving the same frame (or none) from about 13:50 to 19:26
  with no USB error, so nothing moved and an arrival was missed. A live analogue picture always has some noise, so
  every frame is compared with the one before (a sample of 1 byte in 61); after 15 s without a new one
  (`Watcher.frozenAfter`, checked every 5 s) CameraBar logs "picture frozen" and reconnects. Black frames (CS74Q
  off) count as new: they have their own check. `pkill` / SIGTERM
  quits like the Quit button, so a running incident is finished (video closed, row written).

Testing: `open build/CameraBar.app --args -testEventCamera 4` forces one event on camera 4 after 5 s.

## API (AppLink)

Other apps on this Mac use CameraBar through AppLink (`Sources/AppLink.swift`, `Sources/CameraAPI.swift`):
distributed notifications, no port and no server. The protocol is described in CommandBridge's README
(`~/Projects/CommandBridge`).

- `get CameraBar`: cameras with their names and live status, paused ones (since when), ones held while someone
  is home, motion now, problems, whether iPhone alerts are on, the lamp (on, auto, problem), and today's incidents
  (id, start, seconds, camera, recognised, real, alert_sent, false_alarm). An incident's `id` is its folder under
  `events/`, `2026-11-30/incident_07-18-38_cam4`; the alerts sent through CommandBridge carry it too (`incident`).
- `do CameraBar pause` / `resume`, with `{"cameras": [1, 2]}` or for all cameras.
- `do CameraBar photo`, optionally `{"camera": 2}`: the live picture saved as a temporary JPEG,
  `{"file", "caption"}`; the caller deletes the file.
- `do CameraBar video`, optionally `{"incident": id}`: a copy of that incident's video (the latest with a person or
  vehicle without it) as a temporary `camerabar-video-*.mp4`, `{"file", "caption", "seconds"}`; the caller deletes
  the file. While the incident is still being filmed the answer is `{"still_filming": true}`; with `"wait": true`
  it comes when the incident ends (up to 20 min: give the call a long timeout).
- `do CameraBar false_alarm {"incident": id}` (`"false": false` to undo): marks the incident as a false alarm. It
  is a row in `events/false-alarms.csv` (time, incident, mark or undone, recognised, by), the last row of an
  incident counts; the log says it too, and the panel's list shows "· false alarm". The incident stays as it was
  (kept, with its video), as an example for tuning the detection. Telegram's **False alarm** button calls it.
- `do CameraBar lamp`, optionally `{"on": true, "why": "Telegram"}`: reads or switches the lamp, `{"on", "auto"}`.
- event `incident` `{"camera", "found", "time", "alerts_on"}`: once per incident, when a person or vehicle
  is first recognised.
- event `picture` `{"ok": false, "why": "frozen" | "no_picture", "seconds"}`: no live picture for 2 minutes, then
  `{"ok": true}` once it is back. "Live" means a frame differs from the one before. This time isn't reset by the
  watchdog's reconnect, so a Dazzle that freezes again after each reconnect still counts. `no_picture` means the
  CS74Q has been off (black) for 2 minutes. Nothing is sent for an unplugged Dazzle (the laptop taken away), and
  the count starts again after the Mac sleeps. Checked by the frozen-picture timer, every 5 s.

CommandBridge uses these for "Alexa, quoi de neuf caméras", "caméras en pause" / "reprise", and to say
"Personne détectée dans l'allée" (only while iPhone alerts are on), and for the Telegram commands. All the voice
and chat handling is in CommandBridge.

## Notes

- Bandwidth: alt setting 7 (3×1024 bytes/microframe), ~20.8 MB/s, 25 fps, no drops.
- The CS74Q repeats each field, so there is no combing.
- The outdoor cameras' infrared lights don't work (black picture at night).
- Audio is not handled.
