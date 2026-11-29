# Live viewer for Elro CS704Q via Pinnacle Dazzle DVC100, with image enhancement.
# Usage:  .\view-cameras.ps1            -> enhanced quad view
#         .\view-cameras.ps1 -Camera 4  -> one tile cropped and enlarged (1=TL, 2=TR, 3=BL, 4=BR)
#         .\view-cameras.ps1 -Raw       -> no enhancement (for comparison)
param(
    [ValidateRange(0,4)][int]$Camera = 0,
    [switch]$Raw,
    [double]$Contrast = 1.25,
    [double]$Brightness = -0.10,
    [double]$Saturation = 1.8,
    [double]$Gamma = 0.9
)
$device = 'video=Dazzle DVC100 Video'   # DirectShow name (no "Device" suffix)
$tiles = @{ 1 = '8:8'; 2 = '363:8'; 3 = '8:291'; 4 = '363:291' }
$f = @('bwdif=0')
if ($Camera -gt 0) { $f += "crop=354:282:$($tiles[$Camera])" }
if (-not $Raw) {
    $f += "convolution='0 1 0 0 2 0 0 1 0':'0 1 0 0 2 0 0 1 0':'0 1 0 0 2 0 0 1 0':'0 1 0 0 2 0 0 1 0':0rdiv=0.25:1rdiv=0.25:2rdiv=0.25:3rdiv=0.25"
    $f += 'hqdn3d=4:3:6:4'
    $f += "eq=contrast=$($Contrast):brightness=$($Brightness):saturation=$($Saturation):gamma=$($Gamma)"
}
if ($Camera -gt 0) { $f += 'scale=1062:846:flags=lanczos' } else { $f += 'scale=1080:864:flags=lanczos' }
if (-not $Raw) { $f += 'unsharp=5:5:0.9' }
$title = if ($Camera -gt 0) { "Camera $Camera" } else { 'Quad view' }
& "$env:USERPROFILE\scoop\shims\ffplay.exe" -hide_banner -loglevel error `
    -f dshow -video_size 720x576 -framerate 25 -crossbar_video_input_pin_number 2 `
    -rtbufsize 64M -fflags nobuffer -i $device `
    -vf ($f -join ',') -window_title $title
