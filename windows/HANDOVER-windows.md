# Handover from the Windows session (2026-11-26)

Earlier work on a Windows 11 x64 machine, using the official Pinnacle driver v14.0.0.166.
The Python and PowerShell tooling from that session is under `windows/` (parts 2–4 of the handover).

## Hardware
- Dazzle DVC100: composite = yellow RCA (DirectShow name on Windows: "Dazzle DVC100 Video").
- ELRO CS704Q quad processor: MONITOR video out (yellow) → Dazzle. CH1–CH4 are DIN sockets
  that carry camera power, video and audio. SCART OUT is not needed.
- An Apple Wi-Fi base station sits on top of the CS704Q, a possible source of interference. Moving it away was suggested.
- The cameras had not been powered for years.

## Capture geometry (720x576 PAL, 25 fps, yuyv422)
- Quad tiles (x, y, w, h): 1=(10,9,346,278) 2=(364,9,346,278) 3=(10,293,346,278) 4=(364,293,346,278)
- Full-screen single camera: (8,6,704,564)
- Divider lines around x 356–364 and y 285–295 (used to detect quad view).

## Picture problems
- Fine horizontal stripes about every 8 lines, in both fields, coming from the CS704Q or the cable. Averaging frames over time plus mild denoising removes them.
- Washed out (luma average about 190), very low saturation (about 8–10/128), green/yellow cast.
- Each camera is only about 346x278 in quad view; a face is about 25x30 px.
- Camera 2 is blurry, probably condensation, and was slowly clearing.
- Sequence mode (switching between quad and full screen) causes false motion alarms, so keep the CS704Q on fixed quad view.

## CS704Q on-screen menu
Main: 1 System, 2 Camera, 3 Motion detect, 4 Display, 5 Reset default, 6 Time log, 7 Language.
Arrows to select, SET to enter, MENU to exit.
- System: date US, time wrong (01/01/04, backup battery probably dead), PIP CH1 in CH2,
  lost channel skip ON, ack beep OFF, alarm time 5, blind sensitivity 4, format PAL.
- Camera: title, title display, enable, picture quality DEFAULT/MANUAL
  (MANUAL: brightness/contrast/hue/saturation, all 128).
- Motion detect (cam 1): sensitivity 8, triggering speed 9, motion detection OFF, blind detection OFF.
- Display: font white, border white, blank channel blue, OSD OFF.
- Suggested, not done yet: MANUAL per camera with brightness 100–110, contrast 140–150, saturation 160–180.

## Built on Windows
1. `view-cameras.ps1`: ffplay viewer (deinterlace, destripe, hqdn3d, eq, lanczos, unsharp), `-Camera N`, `-Raw`.
2. `enhance.py`: burst still pipeline (temporal median, FFT destripe, NLM, white balance, CLAHE, gamma/saturation,
   3x lanczos + unsharp, optional Real-ESRGAN x4plus). Give the AI the lightly cleaned image (median + destripe only)
   and do the colour correction after the AI.
3. `motion_watch.py`: per-tile motion detection (running-average background, threshold 25, min area 1%,
   3 consecutive frames, 10 s cooldown, skips blown-out or flat tiles, scene-cut detection for view switches).
   For each event it saves raw, enhanced and AI images, a person close-up, compare.jpg and an mp4 clip, adds a row to
   `events/events.csv` and logs to `events/watch.log`. No face-restoration AI (it would invent faces).
4. `watch.ps1` launcher, `record-menu.cmd`.

## User preferences
- Package manager first (scoop on Windows; brew on the Mac).
- Free software only (Agent DVR rejected because it isn't free).
- Never commit or push without asking.
- Wants maximum enhancement, AI upscaling, a person close-up, a log file, and a live preview (`--show`).

## Open items
- Re-check camera 2 (moisture clearing?).
- Set CS704Q MANUAL picture settings and re-measure.
- Turn off CS704Q motion detection/beep on cameras 2–4.
- Clean up test folders (ask the user first).
- RTSP/SecuritySpy, audio, continuous recording: not started.
