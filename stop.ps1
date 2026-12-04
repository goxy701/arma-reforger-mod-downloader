# Stops the helper processes of this install: the watchdog and the addon mirror.
# Never touches ArmaReforgerServer (your game server) or any other PowerShell.
#
#   .\stop.ps1
#   .\stop.ps1 -Root <folder>    only helpers launched from that folder
#
# Closing the dashboard window stops the page and the engine loop; the watchdog and
# the mirror keep running hidden. This is how to stop them.
param([string]$Root)
$ErrorActionPreference = 'Stop'
$Root = if ($Root) { $Root } else { $PSScriptRoot }
$helpers = 'watchdog.ps1','sync-addons.ps1' | ForEach-Object {
  [IO.Path]::GetFullPath((Join-Path $Root $_))
}
$stopped = 0

$procs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue
foreach ($p in $procs) {
  if ($p.ProcessId -eq $PID -or !$p.CommandLine) { continue }
  $launch = [regex]::Match($p.CommandLine, '(?i)\s-(file|f|command|c|encodedcommand|ec|e)\s+(?:"([^"]+)"|(\S+))')
  if (!$launch.Success -or $launch.Groups[1].Value -notin 'file','f') { continue }
  $path = if ($launch.Groups[2].Success) { $launch.Groups[2].Value } else { $launch.Groups[3].Value }
  if ($path -notin $helpers) { continue }

  Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
  $stopped++
  Write-Host ("stopped {0} (pid {1})" -f [IO.Path]::GetFileNameWithoutExtension($path), $p.ProcessId) -ForegroundColor Green
}
if (-not $stopped) { Write-Host 'nothing to stop - the watchdog and the addon mirror are not running for this folder.' -ForegroundColor Yellow }
exit 0
