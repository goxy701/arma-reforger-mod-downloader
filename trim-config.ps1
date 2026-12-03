# Keep only unfinished mods in the engine config to stay within the 1 MB download-list response limit.
$ErrorActionPreference = 'Stop'
$Root = if ($env:RFMM_HOME) { $env:RFMM_HOME } else { $PSScriptRoot }
$Data = if ($env:RFMM_DATA) { $env:RFMM_DATA } else { Join-Path $PSScriptRoot 'data' }
. (Join-Path $PSScriptRoot 'state.ps1')
$cfgPath = Join-Path $Data 'batch1-serverconfig.json'
$addons = Get-ClientAddons (Join-Path $Root 'serverprofile')


$ctl = Lock-Engine
if (-not $ctl) {
  "another start/stop is in progress - config and partial folders left alone"
  exit 1
}
try {
  $eng = Get-OwnEngine $cfgPath
  if ($null -eq $eng) {
    "cannot read the process list right now - config and partial folders left alone"
    exit 1
  }
  if (@($eng).Count) {
    "engine is running - config and partial folders left alone"
    exit 1
  }
  Initialize-EngineAddonsDirectory $addons
  $j = Read-EngineConfig $cfgPath

  $folders = @{}
  foreach ($directory in Get-ChildItem -LiteralPath $addons -Directory -Force) {
    if ($directory.Name -notmatch '_([a-f0-9]{16})$') { continue }
    $id = $Matches[1]
    if (!$folders.ContainsKey($id)) { $folders[$id] = [Collections.Generic.List[IO.DirectoryInfo]]::new() }
    $folders[$id].Add($directory)
  }

  $done = 0
  $left = [Collections.Generic.List[object]]::new()
  foreach ($m in $j.game.mods) {
    $mid = Test-ModId $m.modId
    if (!$mid) { "skipping a queued entry with an invalid mod id: $($m.modId)"; continue }
    $complete = $false
    foreach ($d in $folders[$mid]) {
      if ([IO.Directory]::Exists((Join-Path $d.FullName 'temp'))) { continue }
      if ($m.version -and (Get-InstalledVersion $d.FullName) -ne $m.version) { continue }
      if (Test-AddonComplete $d.FullName $d.LastWriteTime) { $complete = $true; break }
    }
    if ($complete) { $done++ } else { $left.Add($m) }
  }
  "assembled on disk: $done"
  "config: $(@($j.game.mods).Count) -> remaining: $($left.Count)"

  # Remove incomplete addons only when their markers cause the engine to skip them. Hold the engine lock through cleanup and the config write.
  $j.game.mods = $left.ToArray()
  $reFile = Join-Path $Data 'redownload.json'
  $re = Read-Json $reFile ([pscustomobject]@{})
  $now = Get-Date
  $mutex = Lock-WorkshopState $Data
  try {
    $servers = (Read-Json (Join-Path $Data 'batch1-servers.json') $null).servers
    $protected = Get-LockedServerModIds $servers
    $cleanup = !(Get-EngineProcesses)
    if ($cleanup) {
      try { Assert-ReforgerClientClosed } catch { $cleanup = $false }
    }
    for ($ancestor = [IO.DirectoryInfo]::new($addons); $cleanup -and $ancestor; $ancestor = $ancestor.Parent) {
      if ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) { $cleanup = $false }
    }
    foreach ($m in $left) {
      if (!$cleanup) { break }
      $mid = Test-ModId $m.modId
      if ($protected.ContainsKey($mid) -or $m.version -or $folders[$mid].Count -ne 1) { continue }
      $d = $folders[$mid][0]
      if (-not (Test-Path -LiteralPath (Join-Path $d.FullName 'addon.gproj'))) { continue }
      try {
        if (!(Test-PartialDeleteTree $d) -or (Test-AddonComplete $d.FullName $d.LastWriteTime -Fresh)) { continue }
        $meta = Join-Path $d.FullName 'meta'
        if ([IO.File]::Exists($meta)) {
          $dataOnDisk = [IO.File]::ReadAllText($meta) | ConvertFrom-Json
          if (!$dataOnDisk.meta -or @($dataOnDisk.meta.versions).Count -gt 1) { continue }
        }
      } catch { continue }
      # Allow one cleanup attempt per mod every 30 minutes.
      $last = $re.PSObject.Properties[$mid]
      if ($last -and $last.Value) {
        $at = [datetime]::MinValue
        if ([datetime]::TryParse([string]$last.Value, [ref]$at) -and ($now - $at).TotalMinutes -lt 30) {
          "kept a partial (already re-downloaded less than 30 min ago): $($d.Name)"
          continue
        }
      }
      Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
      if (-not (Test-Path -LiteralPath $d.FullName)) {
        $re | Add-Member -NotePropertyName $mid -NotePropertyValue ($now.ToString('s')) -Force
        "deleted unusable partial (the engine would have skipped it): $($d.Name)"
      }
    }
  } finally { Unlock-WorkshopState $mutex }
  # Prune cleanup records older than a day.
  foreach ($p in @($re.PSObject.Properties)) {
    $at = [datetime]::MinValue
    if ([datetime]::TryParse([string]$p.Value, [ref]$at) -and ($now - $at).TotalDays -ge 1) { $re.PSObject.Properties.Remove($p.Name) }
  }
  Save-Json $re $reFile 4
  Save-Json $j $cfgPath
  "saved"
} finally { $ctl.ReleaseMutex() }
exit 0
