#!/bin/zsh
# Live viewer for the ELRO CS74Q via the Dazzle DVC100, with the enhancement chain
# from the Windows session.
#   ./view.sh            enhanced quad view
#   ./view.sh -c 4       one camera tile, cropped and enlarged (1=TL 2=TR 3=BL 4=BR)
#   ./view.sh -r         raw, no enhancement (for comparison)
#   ./view.sh -C 1.25 -B -0.10 -S 1.8 -G 0.9   contrast / brightness / saturation / gamma
#   ./view.sh -- -i svideo                     arguments after -- go to dvc100
cd "${0:A:h}"
cam=0 raw=0 contrast=1.25 brightness=-0.10 saturation=1.8 gamma=0.9
while getopts "c:rC:B:S:G:h" o; do
  case $o in
    c) cam=$OPTARG ;;
    r) raw=1 ;;
    C) contrast=$OPTARG ;;
    B) brightness=$OPTARG ;;
    S) saturation=$OPTARG ;;
    G) gamma=$OPTARG ;;
    *) sed -n '2,8p' "$0"; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[[ $1 == -- ]] && shift

typeset -A tiles=(1 8:8 2 363:8 3 8:291 4 363:291)
f=(bwdif=0)
(( cam > 0 )) && f+=("crop=354:282:${tiles[$cam]}")
if (( ! raw )); then
  k="'0 1 0 0 2 0 0 1 0'"
  # braces matter: in zsh "$x:s..." / "$x:g..." are history modifiers
  f+=("convolution=${k}:${k}:${k}:${k}:0rdiv=0.25:1rdiv=0.25:2rdiv=0.25:3rdiv=0.25")   # smooth the 8-line stripes
  f+=(hqdn3d=4:3:6:4)
  f+=("eq=contrast=${contrast}:brightness=${brightness}:saturation=${saturation}:gamma=${gamma}")
fi
if (( cam > 0 )); then f+=(scale=1062:846:flags=lanczos); title="Camera $cam"
else f+=(scale=1080:864:flags=lanczos); title="Quad view"; fi
(( raw )) || f+=(unsharp=5:5:0.9)

pkill -x dvc100 2>/dev/null && sleep 0.5   # only one program can use the Dazzle at a time
./dvc100 "$@" | ffplay -hide_banner -loglevel error \
  -f rawvideo -pixel_format yuyv422 -video_size 720x576 -framerate 25 -fflags nobuffer -i - \
  -vf "${(j:,:)f}" -window_title "$title"
