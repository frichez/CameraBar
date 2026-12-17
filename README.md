# CameraBar

CameraBar watches the four home cameras from the Mac's menu bar. When something moves, it films it. When the
moving thing is a **person or a vehicle**, it has the picture sent to your phone through Telegram, by
CommandBridge.

It works with an **ELRO CS74Q** quad camera box and a **Pinnacle Dazzle DVC100** USB video grabber, without
any Pinnacle software or driver to install.

## What you need

- The CS74Q's **MONITOR VIDEO** output (yellow) plugged into the Dazzle's yellow input, and the Dazzle plugged
  into the Mac. Keep the CS74Q on its **fixed quad view** (all 4 cameras on screen).
- [Homebrew](https://brew.sh) and `libusb`: `brew install libusb`.
- **For people detection** (recommended): Apple's YOLOv3 model. Download `YOLOv3FP16.mlmodel` (124 MB) from
  [developer.apple.com/machine-learning/models](https://developer.apple.com/machine-learning/models/) and put it in
  `Models/`. Without it CameraBar still works, but it mistakes more things for people.
- **For phone alerts:** CommandBridge running on the same Mac, with its Telegram bot set up (see
  [Phone alerts](#phone-alerts)).
- Optional: [PresenceBar](https://github.com/frichez/PresenceBar) and [CommandBridge](https://github.com/frichez/CommandBridge)
  (pause indoors while someone is home).

## Start and stop

```bash
./build.sh --run
```

After that, open `build/CameraBar.app`. CameraBar doesn't start by itself at login. Quit it with **Quit** in its
panel. A running incident is finished properly first.

CameraBar doesn't keep the Mac awake: it sleeps when idle, as macOS is set, and the cameras are watched only while
it is awake. If the camera picture drops out or freezes, it reconnects by itself. If the picture is still gone after
2 minutes, the Echo says so through CommandBridge, and says again when it is back.

## The panel

Click the camera icon in the menu bar. If the icon is hidden behind the notch, open CameraBar again from
Spotlight or the Finder: the panel then opens as a window.

- **Live picture** of the 4 cameras. Click it for a larger live window, which also shows the ignore zones.
- **A switch per camera**, and **Pause all**. Paused cameras stay paused after a restart.
- **iPhone alerts**: switch the phone alerts on or off. Recording goes on either way.
- **Pause while someone is home**: see [While you're home](#while-youre-home).
- **Lamp** and **Auto**: see [The lamp](#the-lamp).
- **Incidents**: the latest events with a person or vehicle. Click one to watch its video. Tick **Show all** to
  also see the motion where nothing was recognised (light, leaves, birds).

What the menu bar icon tells you:

- **Crossed-out camera:** no picture. Either the CS74Q is off or the Dazzle is unplugged (for example, the
  laptop is away from the screen it's plugged into). CameraBar waits and starts watching again by itself when
  the picture is back.
- **Blue house on a camera:** that camera is paused because someone is home.

Only the quad view is watched. While the CS74Q shows its menu or one camera full screen, nothing is recorded.

## When something moves

Each camera is watched separately. Motion on a camera starts an **incident**, which ends after 60 seconds with no
motion on that camera. Someone parking and walking to the door is one incident on the driveway camera. Walking
on to the terrace starts a second one on the terrace camera.

For each incident CameraBar keeps:

- **a video** of that camera, starting 5 seconds before the motion, at twice the size, in the camera's own
  colours;
- **a set of pictures:** the raw picture with the motion box, an AI-sharpened version, and a close-up of the
  moving thing.

### What counts as a person or a vehicle

- **People:** CameraBar looks for a person *where the motion is*, at each motion and also every half second
  in between, so someone who walks through quickly or is hidden for a moment is still caught. It also looks at
  enlarged parts of the picture, for someone small or washed out in bright light. Something that only looks like
  a person elsewhere in the picture (an armchair, a coat) doesn't count.
- **Vehicles:** by day, a car where the motion is, also a car driving in between two motions (not the parked
  one). At night, only on the driveway camera, a pair of headlights, or one headlight driving in or out, even
  slowly (followed for the whole incident, outside the road's ignore zone).
- **Not counted:** the car already parked in the driveway; cars passing on the street; insects, spiders or water
  drops on the lens at night; lamps switching on or off; birds, leaves, shadows and light changes. Pets aren't
  looked for.

**Limits to know:**

- The outdoor cameras' infrared lights don't work, so at night the garden and terrace are mostly black.
- A person very far away, or in the dark where the picture is almost black, may be missed. The alert picture of
  someone seen in the dark is mostly black; the video shows a faint shape at best.
- A car that stops on the street without coming in doesn't alert.

### Clean-up

Incidents where **nothing was recognised** are kept for one day, then moved to the Trash. Incidents with a
person or vehicle are kept until you delete them.

## Phone alerts

When a person or vehicle is seen, you get **one Telegram message per incident**, for example "Person: Driveway",
with the time and the picture. Under it, two buttons:

- **Video**: the incident's video comes as an answer to the alert. If the incident is still being filmed, it comes
  when the incident ends (60 s after the last motion).
- **False alarm**: CameraBar keeps the incident as a false alarm, to tune the detection later (the panel's list
  shows "· false alarm"). The button then reads "False alarm (tap to undo)".

CameraBar decides when to alert; **CommandBridge** sends the message, so alerts
only come while both run and the Mac is awake. If CommandBridge isn't running, CameraBar logs it and tries again
at the next motion of the same incident.

The Telegram bot is set up in CommandBridge (its `telegram-setup.sh`), which also has a test:
`CommandBridge test-alert 30` sends the live picture as an alert in 30 seconds.

Use the **iPhone alerts** switch to stop the alerts for a while. The camera names used in alerts are in
`notify/notify.json` (`names`), and `alert_on` sets what alerts (`["person", "vehicle"]`).

## Commands from Telegram

While **CommandBridge** runs, the same Telegram chat also takes commands. Tap the menu button next to the text
field to see them:

| Command | What it does |
|---|---|
| `/photo` | a picture of the 4 cameras now |
| `/photo 2` | camera 2 only, larger |
| `/status` | cameras, today's incidents, who is home, temperatures |
| `/video` | the video of the latest incident with a person or vehicle |
| `/pause 1`, `/resume 1` | pause or resume a camera (all of them without a number) |
| `/lamp on`, `/lamp off` | switch the lamp |
| `/home`, `/heat` | who is home, the heating |

Only your own chat is answered.

## While you're home

With **Pause while someone is home** on (the default), CameraBar knows whether anyone's phone is on the
home Wi-Fi: PresenceBar sees it and tells CommandBridge, which tells CameraBar as soon as someone comes or leaves.
CameraBar doesn't talk to PresenceBar itself. While someone is home, the **living-room camera (1)** is paused. The outdoor cameras
keep watching.

- When the last person leaves, the living-room camera watches again even if it was paused by hand (for example
  by **Pause all** the evening before). A pause made while nobody is home holds until you resume it.
- If PresenceBar or CommandBridge isn't running, or PresenceBar can't tell, all cameras are watched (after a minute,
  so that a restart doesn't count).
- PresenceBar checks the Wi-Fi every 5 minutes, so watching resumes up to 5 minutes after the last person leaves.
- Someone arriving is usually filmed before their phone joins the Wi-Fi.

To pause other cameras too, add for example `"home_pause_cameras": [1, 3]` to
`~/.config/home-cameras/settings.json`.

## The lamp

The **Lamp** button switches the living-room Wi-Fi bulb (a Nedis bulb, in the Smart Life app) directly over the
home network.

- **Auto** keeps it on while the living-room camera is watching (nobody home), and off when someone comes home or
  the camera is paused. A click by hand holds until that changes.
- The button is hidden while the bulb can't be found (for example, switched off at the wall). It comes back by
  itself within a minute.
- The bulb's key comes from a one-time Smart Life login, done with `~/Projects/home-lamp/login.py`.

## Ignore zones

Motion inside an ignore zone never starts an incident. The driveway camera has one over the road and the corner
across it, so passing cars and their headlights at night are ignored. The zones are in `zones.json`, as lists of `[x, y]` points in pixels of one camera's picture
(346×278). The large live window shows them darkened, with a yellow outline.

## Command-line tools

To look at or record the cameras without CameraBar (quit CameraBar first: only one program can use the Dazzle):

```bash
brew install libusb ffmpeg
make -C tools                # once
tools/view.sh                # live view of the 4 cameras
tools/view.sh -c 4           # camera 4 only, larger
tools/record.sh out.mp4 60   # record 60 seconds (without a number: until Ctrl-C)
```

If one of these is still holding the Dazzle, CameraBar's panel offers to stop it.

## API (AppLink)

CameraBar's public API, for the other apps on this Mac. It runs over AppLink (`Sources/AppLink.swift`), which uses
distributed notifications: no port, no server, nothing reachable from the network. The handlers are in
`Sources/CameraAPI.swift`; the protocol is described in
[CommandBridge's README](https://github.com/frichez/CommandBridge#applink). From a shell, CommandBridge can call it:
`CommandBridge get CameraBar`, `CommandBridge telegram pause 1`.

CameraBar listens to CommandBridge's `home` event to pause the living-room camera while someone
is home, and sends its phone alerts through CommandBridge (`do CommandBridge alert`). Everything else here is
answers and events.

### Reading: `get CameraBar`

```json
{
  "api": 1,
  "cameras": [1, 2, 3, 4],
  "names": {"1": "Living room", "2": "Garden", "3": "Terrace", "4": "Driveway"},
  "camera_status": {"1": "held, someone is home", "2": "watching", "3": "paused since 22:10", "4": "watching"},
  "paused": {"3": "2026-12-04T22:10:05"},
  "home_hold": [1],
  "motion_now": [4],
  "problem": null,
  "no_picture": false,
  "no_dazzle": false,
  "alerts_on": true,
  "lamp": {"on": true, "auto": true, "problem": null},
  "incidents_today": [
    {"id": "2026-12-05/incident_08-57-12_cam4", "start": "2026-12-05T08:57:12", "seconds": 74, "camera": 4,
     "recognised": ["person"], "real": true, "alert_sent": true, "false_alarm": false}
  ]
}
```

- `camera_status` is what the panel shows: `watching`, `motion`, `starting` / `learning` / `relearning` (learning
  the background, after a start or a view change), `no picture`, `paused since HH:MM`, or `held, someone is home`
  (paused by [While you're home](#while-youre-home)). `paused` lists the pauses made by hand
  or by `pause`, with their time; `home_hold` the cameras held while someone is home.
- `motion_now`: the cameras with an incident going on. Wait for it to be empty before restarting CameraBar.
- `problem` is a short English text while the picture is missing or reconnecting ("Picture frozen - reconnecting"),
  else `null`. `no_picture`: the CS74Q is off (black picture). `no_dazzle`: the Dazzle isn't plugged in.
- `lamp` is there only when a lamp is set up. `on` is `null` while the bulb can't be found, with `problem` saying why.
- `incidents_today`: oldest first. `real` is true when a person or vehicle was recognised; `recognised` can also hold
  labels such as `"vehicle (headlights)"`. An incident's `id` is its folder under `events/`; the alerts sent through
  CommandBridge carry it too.

### Actions: `do CameraBar <action> {args}`

| Action | Args | Answer |
|---|---|---|
| `pause` | `{"cameras": [1, 2]}`, or none for all | The state, as `get`. Stops motion detection on those cameras until `resume`. |
| `resume` | `{"cameras": [1, 2]}`, or none for all paused | The state, as `get`. |
| `photo` | `{"camera": 2}`, or none for all 4 | `{"file", "caption"}`: the live picture as a temporary JPEG (one camera at twice the size). The caller deletes the file. |
| `video` | `{"incident": id}`, or none for the latest with a person or vehicle; `"wait": true` | `{"file", "caption", "seconds"}`: a copy of the incident's video as a temporary `camerabar-video-*.mp4`. The caller deletes the file. |
| `false_alarm` | `{"incident": id, "false": true, "why": "Telegram"}` | `{"incident", "false_alarm"}`. Marks the incident as a false alarm (`"false": false` undoes it). |
| `lamp` | `{"on": true, "why": "Telegram"}`, or none to read it | `{"on", "auto"}`. Switches or reads the Wi-Fi lamp. |

- `video` while the incident is still being filmed: the answer is `{"still_filming": true}`. With `"wait": true` the
  answer comes when the incident ends (up to 20 minutes: give the call a long timeout).
- `false_alarm` adds a row to `events/false-alarms.csv` (time, incident, mark or undone, recognised, by); the last
  row of an incident counts. The incident and its video are kept, as an example for tuning the detection.
- An unknown camera number is ignored. A failure comes back as an AppLink error with a short English reason
  (`no such incident`, `no lamp set up`, …).

### Events

Sent to whoever listens (`AppLink.onEvent(from: "CameraBar")`), only on a change, never at launch.

| Event | Body | When |
|---|---|---|
| `incident` | `{"camera": 4, "found": ["person"], "time": "2026-12-05T08:57:12", "alerts_on": true}` | Once per incident, when a person or vehicle is first recognised. `found` holds only what alerts (`alert_on` in `notify/notify.json`). `alerts_on` is the panel's **iPhone alerts** switch. |
| `picture` | `{"ok": false, "why": "frozen", "seconds": 120}` | No live picture for 2 minutes. `why`: `"frozen"` (frozen or lost video, Dazzle error) or `"no_picture"` (the CS74Q off). Then `{"ok": true}` once it is back. |

About `picture`:
- "Live" means a frame differs from the one before. The automatic reconnect doesn't reset that time, so a Dazzle
  that freezes again after each reconnect still counts.
- Nothing is sent for an unplugged Dazzle (the laptop taken away), and the 2 minutes start again after the Mac
  sleeps.

CommandBridge uses all of this for the Echo ("Alexa, quoi de neuf caméras", "Personne détectée dans l'allée") and the
Telegram commands and alert buttons. All the voice and chat handling is in CommandBridge.

## Files

| Where | What | In git |
|---|---|---|
| `events/` | one folder per incident (video and pictures), the lists `incidents.csv`, `events.csv` and `false-alarms.csv`, and the log `watch.log` | no |
| `zones.json` | ignore zones | no |
| `notify/notify.json` | camera names, what alerts | no |
| `Models/` | the YOLO model | no |
| `~/.config/home-cameras/settings.json` | panel switches (paused cameras, alerts, home pause) | no |
| `~/.config/home-lamp/` | the lamp's key | no |

## More

- [docs/TECHNICAL.md](docs/TECHNICAL.md): how it works inside (driver, detection rules and their tests, and code).
- [windows/HANDOVER-windows.md](windows/HANDOVER-windows.md): the first version on Windows and the CS74Q's menu.
