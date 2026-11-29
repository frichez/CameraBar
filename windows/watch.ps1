# Start motion detection on the CS704Q cameras. Extra arguments are passed to motion_watch.py,
# e.g.  .\watch.ps1 --show          (live preview window)
#       .\watch.ps1 --cameras 1,4 --sensitivity 18
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Get-Process ffplay, vlc -ErrorAction SilentlyContinue | Stop-Process -Force   # they would block the Dazzle
$pass = @($args | ForEach-Object { if ($_ -is [array]) { $_ -join ',' } else { "$_" } })   # 1,4 -> "1,4"; @() keeps a single argument intact
& "$here\.venv\Scripts\python.exe" "$here\motion_watch.py" @pass
