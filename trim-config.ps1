# Keep only unfinished mods in the engine config to stay within the 1 MB download-list response limit.
param([ValidatePattern('^[0-9a-fA-F]{16}$')][string]$RepairModId)
$ErrorActionPreference = 'Stop'
$Root = if ($env:RFMM_HOME) { $env:RFMM_HOME } else { $PSScriptRoot }
$Data = if ($env:RFMM_DATA) { $env:RFMM_DATA } else { Join-Path $PSScriptRoot 'data' }
. (Join-Path $PSScriptRoot 'state.ps1')
$cfgPath = Join-Path $Data 'batch1-serverconfig.json'
. (Join-Path $PSScriptRoot 'preset-manager.ps1')
$DsProfile = Join-Path $Root 'serverprofile'
$addons = Get-ClientAddons $DsProfile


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
    if ($directory.Name -notmatch '(?:^|_)([a-f0-9]{16})$') { continue }
    $id = $Matches[1]
    if (!$folders.ContainsKey($id)) { $folders[$id] = [Collections.Generic.List[IO.DirectoryInfo]]::new() }
    $folders[$id].Add($directory)
  }
  $defaultInstalled = @{}
  $defaultAddons = Get-DefaultAddons $DsProfile
  if ($defaultAddons -cne $addons) {
    foreach ($directory in (Get-AddonDirectories $defaultAddons)) {
      if ($directory.Name -match '(?:^|_)([a-f0-9]{16})$') {
        $id = $Matches[1]
        if (Test-QueuedAddonComplete $directory) { $defaultInstalled[$id] = $true }
      }
    }
  }

  $done = 0
  $left = [Collections.Generic.List[object]]::new()
  $seen = @{}
  foreach ($m in $j.game.mods) {
    $mid = Test-ModId $m.modId
    if (!$mid) { "skipping a queued entry with an invalid mod id: $($m.modId)"; continue }
    if ($mid -in $script:builtInAddonIds) { continue }
    if ($seen.ContainsKey($mid)) { continue }
    $seen[$mid] = $true
    if ($RepairModId -and $mid -ne $RepairModId) { $left.Add($m); continue }
    $complete = $defaultInstalled.ContainsKey($mid)
    if (!$complete) {
      foreach ($d in $folders[$mid]) {
        if (Test-QueuedAddonComplete $d) { $complete = $true; break }
      }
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
    $servers = (Read-Json (Join-Path $Data 'batch1-servers.json') $null -PreserveInvalid -Validate {
      param($state) $state.servers -is [array]
    }).servers
    $protected = (Get-ModProtection $servers).all
    $cleanup = !(Get-EngineProcesses)
    if ($cleanup) {
      try { Assert-ReforgerClientClosed } catch { $cleanup = $false }
    }
    for ($ancestor = [IO.DirectoryInfo]::new($addons); $cleanup -and $ancestor; $ancestor = $ancestor.Parent) {
      if ($ancestor.Exists -and ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        "kept partial files because the addons path contains a link: $($ancestor.FullName)"
        $cleanup = $false
      }
    }
    foreach ($m in $left) {
      if (!$cleanup) { break }
      $mid = Test-ModId $m.modId
      if ($RepairModId -and $mid -ne $RepairModId) { continue }
      # Manual repair only moves a proven truncated package to a backup.
      if ((!$RepairModId -and $protected.ContainsKey($mid)) -or $folders[$mid].Count -ne 1) { continue }
      $d = $folders[$mid][0]
      if ($d.Name -eq $mid -and !$RepairModId) { continue }
      if (-not (Test-Path -LiteralPath (Join-Path $d.FullName 'addon.gproj'))) { continue }
      $truncated = $false
      try {
        if (!(Test-PartialDeleteTree $d) -or (Test-LocalAddon $d) -or (Test-AddonComplete $d.FullName -Fresh)) { continue }
        $meta = Join-Path $d.FullName 'meta'
        if ([IO.File]::Exists($meta)) {
          $dataOnDisk = ([IO.File]::ReadAllText($meta) | ConvertFrom-Json).meta
          if (!$dataOnDisk -or @($dataOnDisk.versions).Count -gt 1) { continue }
        }
        $truncated = [bool](Get-TruncatedAddonPayload $d.FullName)
        if (!$truncated -and ([IO.File]::Exists($meta) -or $RepairModId -or [IO.Directory]::Exists((Join-Path $d.FullName 'temp')))) { continue }
      } catch { continue }
      # Allow one cleanup attempt per mod every 30 minutes.
      $last = $re.PSObject.Properties[$mid]
      if (!$RepairModId -and $last -and $last.Value) {
        $at = [datetime]::MinValue
        if ([datetime]::TryParse([string]$last.Value, [ref]$at) -and ($now - $at).TotalMinutes -lt 30) {
          "kept a partial (already re-downloaded less than 30 min ago): $($d.Name)"
          continue
        }
      }
      if ($truncated) {
        $backup = Join-Path $d.Parent.Parent.FullName 'incomplete-addons'
        try {
          $backupDir = [IO.Directory]::CreateDirectory($backup)
          if ($backupDir.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
          [IO.Directory]::Move($d.FullName, (Join-Path $backup "$($d.Name)-$([guid]::NewGuid().ToString('N'))"))
          "quarantined truncated package: $($d.Name)"
        } catch [IO.IOException], [UnauthorizedAccessException] { continue }
      } else {
        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
      }
      if (-not (Test-Path -LiteralPath $d.FullName)) {
        $re | Add-Member -NotePropertyName $mid -NotePropertyValue ($now.ToString('s')) -Force
        if (!$truncated) { "deleted unusable partial (the engine would have skipped it): $($d.Name)" }
      }
    }
  } finally { Unlock-WorkshopState $mutex }
  # Prune cleanup records older than a day.
  foreach ($p in @($re.PSObject.Properties)) {
    $at = [datetime]::MinValue
    if ([datetime]::TryParse([string]$p.Value, [ref]$at) -and ($now - $at).TotalDays -ge 1) { $re.PSObject.Properties.Remove($p.Name) }
  }
  Save-Json $re $reFile 4
  Remove-QueueVersionPins $j
  Save-Json $j $cfgPath
  "saved"
} finally { Unlock-Engine $ctl }
exit 0
