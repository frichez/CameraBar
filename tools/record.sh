#!/bin/zsh
# Record to an H.264 MP4: ./record.sh out.mp4 [seconds]
cd "${0:A:h}"
out=${1:-capture-$(date +%Y%m%d-%H%M%S).mp4}
secs=${2:-}
n=(); [[ -n $secs ]] && n=(-n $((secs*25)))
./dvc100 $n | ffmpeg -hide_banner -loglevel warning -y \
  -f rawvideo -pixel_format yuyv422 -video_size 720x576 -framerate 25 -i - \
  -vf "scale=768:576,format=yuv420p" -c:v h264_videotoolbox -b:v 4M "$out"
echo "saved $out"
