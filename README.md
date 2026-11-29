# CameraBar

CameraBar watches the four home cameras from the Mac's menu bar. When something moves, it films it. When the
moving thing is a **person or a vehicle**, it sends the picture to your phone through Telegram.

It works with an **ELRO CS74Q** quad camera box and a **Pinnacle Dazzle DVC100** USB video grabber, without
any Pinnacle software or driver to install.

## What you need

- The CS74Q's **MONITOR VIDEO** output (yellow) plugged into the Dazzle's yellow input, and the Dazzle plugged
  into the Mac. Keep the CS74Q on its **fixed quad view** (all 4 cameras on screen).
- [Homebrew](https://brew.sh) and `libusb`: `brew install libusb`.
- **For people detection** (recommended): Apple's YOLOv3 model. Download `YOLOv3FP16.mlmodel` (124 MB) from
  [developer.apple.com/machine-learning/models](https://developer.apple.com/machine-learning/models/) and put it in
  `Models/`. Without it CameraBar still works, but it mistakes more things for people.
- **For phone alerts:** a Telegram bot (see [Phone alerts](#phone-alerts)).
- Optional companions on the same Mac: [PresenceBar](https://github.com/frichez/PresenceBar) (pause indoors while
  someone is home) and CommandBridge (Telegram commands, Alexa).

## Start and stop

```bash
./build.sh --run
```

After that, open `build/CameraBar.app`. CameraBar doesn't start by itself at login. Quit it with **Quit** in its
panel. A running incident is finished properly first.

While CameraBar runs, the Mac doesn't go to sleep on its own. If the camera picture drops out, it reconnects by
itself.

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

- **People:** CameraBar looks for a person *where the motion is*. Something that only looks like a person
  elsewhere in the picture (an armchair, a coat) doesn't count.
- **Vehicles:** by day, a car where the motion is. At night, only on the driveway camera, a pair of headlights.
- **Not counted:** the car already parked in the driveway; cars passing on the street; insects, spiders or water
  drops on the lens at night; lamps switching on or off; birds, leaves, shadows and light changes. Pets aren't
  looked for.

**Limits to know:**

- The outdoor cameras' infrared lights don't work, so at night the garden and terrace are mostly black.
- A person very far away or in the dark may be missed.
- A car that stops on the street without coming in doesn't alert.

### Clean-up

Incidents where **nothing was recognised** are kept for one day, then moved to the Trash. Incidents with a
person or vehicle are kept until you delete them.

## Phone alerts

When a person or vehicle is seen, you get **one Telegram message per incident**, for example "Person: Driveway",
with the time and the picture. Alerts only come while CameraBar runs and the Mac is awake.

To set it up once:

1. In Telegram, talk to **@BotFather**, send `/newbot` and pick a name.
2. In a terminal, run `notify/telegram-setup.sh`. Paste the bot's token when asked (it isn't shown), then send
   your bot a message.
3. Test it: `notify/test.sh 30` sends a test alert in 30 seconds, which gives you time to lock your phone.

The camera names used in alerts are in `notify/notify.json` (`names`). Keep that file private: it holds the bot
token. To stop the alerts for good, remove the two `telegram_` lines from it. To stop them for a while, use the
**iPhone alerts** switch.

## Commands from Telegram

While **CommandBridge** runs, the same Telegram chat also takes commands. Tap the menu button next to the text
field to see them:

| Command | What it does |
|---|---|
| `/photo` | a picture of the 4 cameras now |
| `/photo 2` | camera 2 only, larger |
| `/status` | cameras, who is home, temperatures |
| `/pause 1`, `/resume 1` | pause or resume a camera (all of them without a number) |
| `/lamp on`, `/lamp off` | switch the lamp |
| `/home`, `/heat` | who is home, the heating |

Only your own chat is answered.

## While you're home

With **Pause while someone is home** on (the default), CameraBar asks PresenceBar every minute whether anyone's
phone is on the home Wi-Fi. While someone is home, the **living-room camera (1)** is paused. The outdoor cameras
keep watching.

- If PresenceBar isn't running or can't tell, all cameras are watched.
- PresenceBar checks every 5 minutes, so watching resumes up to 5 minutes after the last person leaves.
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

Motion inside an ignore zone never starts an incident. The driveway camera has one over the road, so passing cars
are ignored. The zones are in `zones.json`, as lists of `[x, y]` points in pixels of one camera's picture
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
| `events/` | one folder per incident (video and pictures), the lists `incidents.csv` and `events.csv`, and the log `watch.log` | no |
| `zones.json` | ignore zones | no |
| `notify/notify.json` | Telegram bot token, camera names | no |
| `Models/` | the YOLO model | no |
| `~/.config/home-cameras/settings.json` | panel switches (paused cameras, alerts, home pause) | no |
| `~/.config/home-lamp/` | the lamp's key | no |

## More

- [docs/TECHNICAL.md](docs/TECHNICAL.md): how it works inside (driver, detection rules and their tests, code,
  and the API other apps use).
- [windows/HANDOVER-windows.md](windows/HANDOVER-windows.md): the first version on Windows and the CS74Q's menu.
