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
- Optional: [PresenceBar](https://github.com/frichez/PresenceBar) (pause indoors while someone is home).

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
  one). At night, only on the driveway camera, a pair of headlights, or one headlight driving in.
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

With **Pause while someone is home** on (the default), CameraBar uses PresenceBar to know whether anyone's phone
is on the home Wi-Fi. PresenceBar tells CameraBar as soon as someone comes or leaves, so CameraBar doesn't keep
asking. While someone is home, the **living-room camera (1)** is paused. The outdoor cameras
keep watching.

- When the last person leaves, the living-room camera watches again even if it was paused by hand (for example
  by **Pause all** the evening before). A pause made while nobody is home holds until you resume it.
- If PresenceBar isn't running or can't tell, all cameras are watched.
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

- [docs/TECHNICAL.md](docs/TECHNICAL.md): how it works inside (driver, detection rules and their tests, code,
  and the API other apps use).
- [windows/HANDOVER-windows.md](windows/HANDOVER-windows.md): the first version on Windows and the CS74Q's menu.
