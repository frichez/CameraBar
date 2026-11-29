@echo off
rem Record the CS704Q output (max 15 min) to menu_recording.mkv while showing a live preview.
set FF=%USERPROFILE%\scoop\shims\ffmpeg.exe
set FP=%USERPROFILE%\scoop\shims\ffplay.exe
"%FF%" -hide_banner -loglevel error -y -f dshow -video_size 720x576 -framerate 25 -crossbar_video_input_pin_number 2 -rtbufsize 64M -i "video=Dazzle DVC100 Video" -t 900 -map 0:v -c:v libx264 -preset veryfast -crf 16 "%~dp0menu_recording.mkv" -map 0:v -vf bwdif=0,scale=1080:864 -c:v rawvideo -pix_fmt yuv420p -f nut - | "%FP%" -hide_banner -loglevel error -window_title "Recording CS704Q menu" -fflags nobuffer -
