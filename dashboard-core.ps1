# Dashboard functions. Dot-sourced by download-web.ps1; no top-level side effects.
function Get-Cfg {
  if (!$ReadOnly) { return Read-EngineConfig $Cfg }
  $file = [IO.FileInfo]::new($Cfg)
  $now = [datetime]::UtcNow
  $stamp = if ($file.Exists) { "$($file.FullName)|$($file.LastWriteTimeUtc.Ticks)|$($file.Length)" }
  if ($stamp -and $stamp -ceq $script:statusConfigStamp -and $now -lt $script:statusConfigUntil) {
    return $script:statusConfig
  }
  $config = Read-EngineConfig $Cfg
  $script:statusConfig = $config
  $script:statusConfigStamp = $stamp
  # An overwrite can preserve length and timestamp on filesystems with coarse timestamps.
  $script:statusConfigUntil = $now.AddSeconds(2)
  $config
}
function Get-QueueRevision {
  $path = Join-Path $Data 'queue-revision.txt'
  try { $stream = [IO.File]::Open($path, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)) }
  catch [IO.FileNotFoundException] { return }
  try {
    $reader = [IO.StreamReader]::new($stream)
    try { $reader.ReadToEnd() } finally { $reader.Dispose() }
  } finally { $stream.Dispose() }
}
function Reset-QueueRevision {
  # Background checks started before a queue edit cannot undo that edit.
  Save-AtomicText (Join-Path $Data 'queue-revision.txt') ([guid]::NewGuid().ToString('N'))
  Remove-Item -LiteralPath (Join-Path $Data 'queue-blocked.flag') -Force -ErrorAction SilentlyContinue
}
function Remove-LegacyModUpdates {
  $batchPath = Join-Path $Data 'mod-update-batch.json'
  $batch = Read-Json $batchPath $null
  if (!$batch -or $batch.retired) { return }
  $ctl = Lock-Engine
  if (!$ctl) { throw 'Could not finish removing old mod updates. Reopen the downloader.' }
  try {
    $batch = Read-Json $batchPath $null
    if (!$batch -or $batch.retired) { return }
    $targets = @{}
    foreach ($update in $batch.updates) {
      $id = Test-ModId $update.modId
      if ($id -and $update.version) { $targets[$id] = $update.version }
    }
    $isUpdate = { param($mod) $mod.modId -and $mod.version -and $targets[$mod.modId] -eq $mod.version }
    if ((Get-Cfg).game.mods | Where-Object { & $isUpdate $_ } | Select-Object -First 1) {
      $engine = Get-DS -Fresh
      if ($null -eq $engine) { throw 'Cannot check whether the downloader is running. Reopen the downloader.' }
      if (@($engine).Count) { Stop-DS | Out-Null }
      Update-Cfg {
        param($cfg)
        $cfg.game.mods = @($cfg.game.mods | Where-Object { -not (& $isUpdate $_) })
      } $Cfg | Out-Null
      Reset-QueueRevision
    }
    # Keep the old IDs so Cancel Downloads can still protect their local packages.
    $batch | Add-Member -NotePropertyName retired -NotePropertyValue $true -Force
    Save-Json $batch $batchPath
  } finally { Unlock-Engine $ctl }
}
function Get-SkippedNames {
  # written by watchdog.ps1 when the Workshop refuses a mod three times in a row
  $p = Join-Path $Data 'skipped.json'
  $written = [IO.File]::GetLastWriteTimeUtc($p)
  if ($script:skippedAt -eq $written) { return $script:skipped }
  # Read-Json supplies defaults after moving malformed state aside.
  $script:skipped = @()
  if (Test-Path $p) {
    $data = Read-Json $p @()
    if ($null -ne $data) { $script:skipped = @($data) }
  }
  $script:skippedAt = $written
  $script:skipped
}
function Get-DS([switch]$Fresh) {
  # Use -Fresh before editing the engine config. An empty array means no match. $null means the ownership query failed.
  if (-not (Get-EngineProcesses)) { return ,@() }
  if (-not $Fresh -and $script:dsAt -and ((Get-Date) - $script:dsAt).TotalSeconds -lt 2) {
    if ($null -eq $script:dsCache) { return $null }
    return ,$script:dsCache
  }
  $found = Get-OwnEngine $Cfg
  $script:dsCache = $found
  $script:dsAt = Get-Date
  if ($null -eq $found) { return $null }
  ,$found
}
function Get-Log {
  # Cache the newest console.log path for three seconds.
  if ($script:logCacheAt -and ((Get-Date) - $script:logCacheAt).TotalSeconds -lt 3) { return $script:logCache }
  $script:logCache = Get-ChildItem -LiteralPath (Join-Path $DsProfile 'logs') -Recurse -Filter console.log -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
  $script:logCacheAt = Get-Date
  $script:logCache
}
function Test-LastEngineCompileFailure {
  $log = Get-Log
  if (!$log) { return $false }
  $file = [IO.FileInfo]::new($log.FullName)
  if (!$file.Exists) { return $false }
  $stamp = "$($file.FullName)|$($file.LastWriteTimeUtc.Ticks)|$($file.Length)"
  if ($stamp -ne $script:compileLogStamp) {
    try {
      $script:compileFailed = Select-String -LiteralPath $file.FullName -Pattern '\bSCRIPT\s+\(E\):\s*Can''t compile "[^"]+" script module!' -Quiet -ErrorAction Stop
      $script:compileLogStamp = $stamp
    } catch { return $false }
  }
  $script:compileFailed
}
function Get-AddonsBytes {
  # Report the measured size of the game addons folder.
  if (((Get-Date) - $script:clBytesAt).TotalSeconds -lt 15) { return $script:clBytes }
  $sum = [double]0
  $root = [IO.DirectoryInfo]::new((Get-ClientAddons $DsProfile))
  if ($root.Exists) {
    try { foreach ($f in $root.EnumerateFiles('*', [IO.SearchOption]::AllDirectories)) { $sum += $f.Length } } catch { }
  }
  $script:clBytes = $sum; $script:clBytesAt = Get-Date
  $sum
}
function Get-ClientIds {
  # Count an addon only when every file matches its metadata. Test-AddonComplete caches the result.
  if (((Get-Date) - $script:clCacheAt).TotalSeconds -lt 10) { return $script:clCache }
  $ids = [Collections.Generic.List[string]]::new()
  foreach ($d in (Get-AddonDirectories (Get-ClientAddons $DsProfile))) {
    $m = [regex]::Match($d.Name, '(?i)(?:^|_)([0-9a-f]{16})\z')
    if (-not $m.Success) { continue }
    if (Test-AddonComplete $d.FullName) { $ids.Add($m.Groups[1].Value.ToUpperInvariant()) }
  }
  $script:clCache = $ids.ToArray(); $script:clCacheAt = Get-Date
  $script:clCache
}
function Get-DirMap {
  # Recheck older totals periodically because the engine can append without changing the directory time.
  $root = [IO.DirectoryInfo]::new($Addons)
  $rootWrite = $root.LastWriteTimeUtc
  if ($rootWrite -eq $script:dirCacheRootWrite -and ((Get-Date) - $script:dirCacheAt).TotalSeconds -lt 3) { return $script:dirCache }
  $script:dirCacheRootWrite = $rootWrite
  $map = @{}
  if (-not $script:dirFolderCache) { $script:dirFolderCache = @{} }
  if ($root.Exists) {
    $now = Get-Date
    $cutoff = $now.AddMinutes(-2)
    $seen = @{}
    try {
      foreach ($d in $root.EnumerateDirectories()) {
        $m = [regex]::Match($d.Name, '(?i)(?:^|_)([0-9a-f]{16})\z')
        if (-not $m.Success) { continue }
        $g = $m.Groups[1].Value.ToUpperInvariant()
        $seen[$d.Name] = $true
        $other = $map[$g]
        if ($other -and (Test-AddonComplete $other.path) -and
            !(Test-AddonComplete $d.FullName)) { continue }
        $dirTime = $d.LastWriteTimeUtc.Ticks
        $cached = $script:dirFolderCache[$d.Name]
        # A recently written folder may be appended to without its directory time
        # changing, so it is always re-read; older folders only when they changed.
        if ($cached -and $d.LastWriteTime -le $cutoff -and $cached.dirTime -eq $dirTime -and $now -lt $cached.expires) {
          $map[$g] = @{ name = $cached.name; bytes = [double]$cached.bytes
                        assembled = [bool]$cached.assembled; mtime = $cached.mtime
                        path = $d.FullName }
          continue
        }
        $bytes = [double]0; $newest = [datetime]::MinValue; $assembled = 0
        try {
          foreach ($f in $d.EnumerateFiles('*', [IO.SearchOption]::AllDirectories)) {
            $bytes += $f.Length
            if ($f.LastWriteTime -gt $newest) { $newest = $f.LastWriteTime }
            if ($f.Name -in 'addon.gproj','meta','resourceDatabase.rdb') { $assembled++ }
          }
        } catch { }   # an unreadable folder must not take the dashboard down
        $name = $d.Name -replace '_[0-9A-F]{16}$', ''
        $map[$g] = @{ name = $name; bytes = $bytes; assembled = ($assembled -eq 3)
                      mtime = $newest; path = $d.FullName }
        $script:dirFolderCache[$d.Name] = @{ name = $name; bytes = $bytes; assembled = ($assembled -eq 3)
                                             mtime = $newest; dirTime = $dirTime; expires = $now.AddMinutes(1) }
      }
    } catch { }
    foreach ($name in @($script:dirFolderCache.Keys)) {
      if (-not $seen.ContainsKey($name)) { $script:dirFolderCache.Remove($name) }
    }
  }
  $script:dirCache = $map; $script:dirCacheAt = Get-Date
  $map
}
function Get-TransferSnapshot($Log, [datetime]$Now, [datetime]$StartedAt) {
  $result = @{ mods = @{}; current = $null; speedB = 0; speedAge = 999; registered = $false }
  if (!$Log) { return $result }
  $file = [IO.FileInfo]::new($Log.FullName)
  if (!$file.Exists -or $file.LastWriteTimeUtc -lt $StartedAt.ToUniversalTime()) { return $result }
  $run = "$($file.FullName)|$($StartedAt.Ticks)"
  if ($script:transferLogRun -ne $run -or $file.Length -lt $script:transferOffset -or
      ($file.Length -eq $script:transferOffset -and $file.LastWriteTimeUtc -ne $script:transferWritten)) {
    $script:transferLogRun = $run
    $script:transferOffset = [long]0
    $script:transferCheckpoint = $null
    $script:transferLogMetrics = @{ mods = @{}; candidates = @{}; current = $null; speedAt = $null; speedB = 0 }
  }
  $cached = $script:transferLogMetrics
  if ($file.Length -gt $script:transferOffset) {
    $stream = $null
    try {
      $stream = [IO.File]::Open($file.FullName, 'Open', 'Read', [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
      $reader = [IO.BinaryReader]::new($stream)
      if ($script:transferCheckpoint) {
        $count = $script:transferCheckpointSize
        $stream.Position = $script:transferOffset - $count
        if ([Convert]::ToBase64String($reader.ReadBytes($count)) -cne $script:transferCheckpoint) {
          $script:transferOffset = [long]0
          $cached = $script:transferLogMetrics = @{ mods = @{}; candidates = @{}; current = $null; speedAt = $null; speedB = 0 }
        }
      }
      # Keep partial UTF-8 lines for the next poll, including split multibyte names.
      while ($script:transferOffset -lt $file.Length) {
        $stream.Position = $script:transferOffset
        $bytes = $reader.ReadBytes([int][Math]::Min([long]262144, $file.Length - $stream.Position))
        $end = [Array]::LastIndexOf($bytes, [byte]10)
        if ($end -lt 0) {
          if ($bytes.Length -lt 262144) { break }
          # A single engine diagnostic can exceed a whole buffer. Skip to its newline.
          while ($stream.Position -lt $file.Length) {
            if ($stream.ReadByte() -eq 10) { $script:transferOffset = $stream.Position; break }
          }
          if ($stream.Position -ge $file.Length) { break }
          continue
        }
        foreach ($line in ([Text.Encoding]::UTF8.GetString($bytes, 0, $end + 1) -split '\r?\n')) {
          if (!$line.Contains('BACKEND')) { continue }
          $entry = [regex]::Match($line, '^\s*(\d{2}:\d{2}:\d{2}(?:\.\d+)?)\s+BACKEND(?:\s*\([A-Z]+\))?\s*:\s*(.+)$')
          if (!$entry.Success) { continue }
          $elapsed = [timespan]::Zero
          if (![timespan]::TryParse($entry.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture, [ref]$elapsed)) { continue }
          $at = $Now.Date.Add($elapsed)
          if ($at -gt $Now.AddSeconds(2)) { $at = $at.AddDays(-1) }
          if ($at -lt $StartedAt) { continue }
          $body = $entry.Groups[2].Value
          if ($body.StartsWith('Server registered')) {
            if ($cached.current) { $cached.current.until = $at.AddSeconds(15) }
            $cached.current = $null
            $cached.mods.Clear()
            $cached.speedAt = $null
            $cached.registered = $true
            continue
          }
          $start = [regex]::Match($body, '^Addon Download started ([a-fA-F0-9]{16}) - (.+)$')
          if ($start.Success -and (!$cached.current -or $at -ge $cached.current.at)) {
            if ($cached.current.id -eq $start.Groups[1].Value) { continue }
            if ($cached.current) { $cached.current.until = $at.AddSeconds(15) }
            $cached.speedAt = $null
            $cached.mods.Remove($start.Groups[2].Value.Trim())
            $cached.current = @{ id = $start.Groups[1].Value.ToUpperInvariant(); name = $start.Groups[2].Value.Trim(); at = $at; until = $null }
            $cached.candidates[$cached.current.id] = $cached.current
          }
          $progress = [regex]::Match($body, '^(.+?):\s*\[[^\]]*\]\s*\d+%\s*(\d+(?:\.\d+)?)/(\d+(?:\.\d+)?) MB')
          if ($progress.Success) {
            $name = $progress.Groups[1].Value.Trim()
            $total = [double]$progress.Groups[3].Value * 1MB
            $done = [Math]::Min($total, [double]$progress.Groups[2].Value * 1MB)
            $cached.mods[$name] = @{ name = $name; b = $done; expB = $total; at = $at }
          }
          $speed = [regex]::Match($body, '^Download speed ([0-9.]+) KB/s')
          if ($speed.Success) {
            $cached.speedAt = $at
            $cached.speedB = [Math]::Round([double]$speed.Groups[1].Value * 1KB)
          }
        }
        $script:transferOffset += $end + 1
      }
      $script:transferCheckpointSize = [int][Math]::Min([long]64, $script:transferOffset)
      $stream.Position = $script:transferOffset - $script:transferCheckpointSize
      $script:transferCheckpoint = [Convert]::ToBase64String($reader.ReadBytes($script:transferCheckpointSize))
      $script:transferWritten = $file.LastWriteTimeUtc
    } catch [IO.IOException] {
      # Retry when the engine has finished rotating or opening the log.
    } finally {
      if ($stream) { $stream.Dispose() }
    }
  }
  $result.mods = $script:transferLogMetrics.mods
  $result.current = $script:transferLogMetrics.current
  $result.registered = [bool]$script:transferLogMetrics.registered
  if ($script:transferLogMetrics.speedAt) {
    $age = [Math]::Max(0.0, ($Now - $script:transferLogMetrics.speedAt).TotalSeconds)
    if ($age -le 30) {
      $result.speedAge = [Math]::Round($age)
      $result.speedB = $script:transferLogMetrics.speedB
    }
  }
  $result
}
function Get-TransferCacheBytes($Directory) {
  if (!$Directory) { return $null }
  $temp = [IO.DirectoryInfo]::new([IO.Path]::Combine($Directory, 'temp'))
  if (!$temp.Exists) { return $null }
  $bytes = [double]0
  try {
    foreach ($chunk in $temp.EnumerateFiles('*', [IO.SearchOption]::AllDirectories)) { $bytes += $chunk.Length }
    $bytes
  } catch [IO.IOException] { } catch [UnauthorizedAccessException] { }
}
function Get-TransferOutputProgress([string]$Directory, [datetime]$StartedAt) {
  if (!$Directory) { return $null }
  $meta = [IO.FileInfo]::new((Join-Path $Directory 'meta'))
  if (!$meta.Exists -or $meta.Length -gt 4MB -or $meta.LastWriteTimeUtc -lt $StartedAt.ToUniversalTime().AddSeconds(-2)) {
    return $null
  }
  $key = "$Directory|$($StartedAt.Ticks)|$($meta.LastWriteTimeUtc.Ticks)|$($meta.Length)"
  $progress = $script:transferOutputProgress
  if (!$progress -or $progress.key -ne $key) {
    $files = @{}
    $total = [double]0
    try {
      foreach ($entry in (Get-AddonPackageFiles $Directory)) {
        $path = Get-AddonPayloadPath $Directory $entry.name
        $size = [long]0
        if (!$path -or ![long]::TryParse([string]$entry.size, [ref]$size) -or $size -lt 0 -or $files.ContainsKey($path)) { return $null }
        $files[$path] = $size
        $total += $size
      }
    } catch { return $null }
    if (!$total) { return $null }
    $progress = @{ key = $key; files = $files; total = $total; observedPartial = @{} }
    $script:transferOutputProgress = $progress
  }
  $written = [double]0
  $recent = $StartedAt.ToUniversalTime().AddSeconds(-2)
  foreach ($path in $progress.files.Keys) {
    $file = [IO.FileInfo]::new($path)
    try {
      if (!$file.Exists -or $file.LastWriteTimeUtc -lt $recent) { continue }
      $size = $file.Length
      $expected = $progress.files[$path]
      if ($size -gt 0 -and $size -lt $expected) { $progress.observedPartial[$path] = $true }
      # An output file that appears at full size can have been preallocated.
      if ($size -lt $expected -or $progress.observedPartial[$path]) { $written += [Math]::Min($size, $expected) }
    } catch [IO.IOException] { continue }
  }
  @{ b = $written; total = $progress.total }
}
function Read-StatusInventory {
  $scannedAt = Get-Date
  $dirs = Get-DirMap
  $client = [string[]]@(Get-ClientIds | Where-Object { $_ })
  $installed = @{}
  $versions = @{}
  $libraryOnly = @{}
  $recent = [Collections.Generic.List[object]]::new()
  $listed = @{}
  foreach ($entry in $dirs.GetEnumerator()) {
    $dir = $entry.Value
    $complete = Test-AddonComplete $dir.path
    if ($complete) {
      $installed[$entry.Key] = $true
      $versions[$entry.Key] = Get-InstalledVersion $dir.path
      $recent.Add(@{ id = $entry.Key; name = $dir.name; b = [double]$dir.bytes; version = $versions[$entry.Key]; mtime = $dir.mtime })
      $listed[$entry.Key] = $true
    }
  }
  $default = Get-DefaultAddons $DsProfile
  # Another folder for the same mod can still contain a complete copy.
  foreach ($path in @($Addons, $default) | Select-Object -Unique) {
    foreach ($folder in (Get-AddonDirectories $path)) {
      if ($folder.Name -notmatch '(?:^|_)([0-9a-f]{16})$') { continue }
      $id = $Matches[1].ToUpperInvariant()
      if ($libraryOnly.ContainsKey($id) -or $listed.ContainsKey($id)) { continue }
      $mtime = if ($dirs[$id].path -ceq $folder.FullName) { $dirs[$id].mtime } else { $folder.LastWriteTime }
      $complete = Test-AddonComplete $folder.FullName
      if ($complete) {
        $version = Get-InstalledVersion $folder.FullName
        try { $files = @(Get-AddonPackageFiles $folder.FullName) } catch { continue }
      } else {
        $alternate = Find-CompleteAlternateAddon $folder.FullName
        if (!$alternate) { continue }
        $version = [string]$alternate.version
        $files = @($alternate.package.files)
      }
      $libraryOnly[$id] = @{ id = $id; name = ($folder.Name -replace '_[0-9a-f]{16}$', ''); version = $version
                            b = [double]($files | Measure-Object size -Sum).Sum; mtime = $mtime; libraryOnly = $true }
    }
  }
  $recent.AddRange([object[]]@($libraryOnly.Values))
  $recent = @($recent | Sort-Object { $_.mtime } -Descending)
  @{ dirs = $dirs; client = $client; installed = $installed; versions = $versions; libraryOnly = $libraryOnly
     recent = $recent; recentRev = (Get-RecentRevision $recent); bytes = (Get-AddonsBytes); scannedAt = $scannedAt }
}
function Get-StatusInventory {
  if (!$script:backgroundInventory) { return Read-StatusInventory }
  if ($script:inventoryTask -and $script:inventoryTask.IsCompleted) {
    try {
      $next = $script:inventoryShell.EndInvoke($script:inventoryTask)
      if ($next.Count -eq 1 -and $next[0].dirs -is [hashtable]) { $script:inventory = $next[0] }
    }
    catch {
      # Keep the last inventory snapshot after a failed scan and rebuild the runspace on the next attempt.
      if (!$script:inventoryError) {
        Write-Host ("library scan failed: " + $_.Exception.Message) -ForegroundColor Yellow
        $script:inventoryError = $true
      }
      try { $script:inventoryShell.Dispose() } catch { }
      $script:inventoryShell = $null
    }
    finally { $script:inventoryTask = $null; $script:inventoryAt = Get-Date }
  }
  $every = if ($script:inventoryEvery) { [double]$script:inventoryEvery } else { 3 }
  $rootWrite = [IO.Directory]::GetLastWriteTimeUtc($Addons)
  if (!$script:inventoryTask -and ($rootWrite -ne $script:inventoryRootWrite -or !$script:inventoryAt -or
      ((Get-Date) - $script:inventoryAt).TotalSeconds -ge $every)) {
    if (!$script:inventoryShell) {
      $script:inventoryShell = [PowerShell]::Create()
      $null = $script:inventoryShell.AddScript({
        param($Code, $ProfileRoot, $EngineAddons)
        $script:DsProfile = $ProfileRoot
        $script:Addons = $EngineAddons
        $script:exactCache = @{}
        $script:dirCacheAt = $script:clCacheAt = $script:clBytesAt = [datetime]::MinValue
        . (Join-Path $Code 'state.ps1')
        . (Join-Path $Code 'dashboard-core.ps1')
      }, $false).AddArgument($PSScriptRoot).AddArgument($DsProfile).AddArgument($Addons)
      $null = $script:inventoryShell.Invoke()
      $script:inventoryShell.Commands.Clear()
      $null = $script:inventoryShell.AddCommand('Read-StatusInventory')
    }
    $script:inventoryRootWrite = $rootWrite
    $script:inventoryTask = $script:inventoryShell.BeginInvoke()
  }
  if ($script:inventory) { return $script:inventory }
  @{ dirs = @{}; client = @(); installed = @{}; versions = @{}; recent = @(); bytes = 0; pending = $true }
}
function Update-StatusCompletions($Inventory, [datetime]$Now, [bool]$Running) {
  if (!$script:fastCompleted) { $script:fastCompleted = @{} }
  foreach ($id in @($script:fastCompleted.Keys)) {
    if ($Inventory.scannedAt -ge $script:fastCompleted[$id].at) { $script:fastCompleted.Remove($id) }
  }
  $candidates = $script:transferLogMetrics.candidates
  if (!$candidates.Count) { return }
  foreach ($id in @($candidates.Keys)) {
    $candidate = $candidates[$id]
    if (!$Running -and !$candidate.until) { $candidate.until = $Now.AddSeconds(15) }
    if ($candidate.until -and $Now -gt $candidate.until) {
      $candidates.Remove($id)
      continue
    }
    $folder = $Inventory.dirs[$id].path
    try {
      if (!$folder -or ![IO.Directory]::Exists($folder)) {
        if (![IO.Directory]::Exists($Addons)) { continue }
        $folder = Get-AddonDirectories $Addons "*_$id" | Select-Object -First 1 -ExpandProperty FullName
      }
      # The engine may fill files to their final length before it finishes unpacking.
      if (!$folder -or [IO.Directory]::Exists((Join-Path $folder 'temp')) -or !(Test-AddonComplete $folder -Fresh)) { continue }
      $version = Get-InstalledVersion $folder
      $bytes = [double]0
      foreach ($file in [IO.DirectoryInfo]::new($folder).EnumerateFiles('*', [IO.SearchOption]::AllDirectories)) { $bytes += $file.Length }
      $script:fastCompleted[$id] = @{ id = $id; name = $candidate.name; b = $bytes; version = $version; at = $Now }
      $candidates.Remove($id)
    } catch [IO.IOException] {
      # The engine can rename files during the check. The next poll can try again.
    } catch [UnauthorizedAccessException] {
      # Unreadable files cannot be confirmed as installed.
    }
  }
}
function Get-RecentDownloads($Inventory) {
  $pending = $script:transferLogMetrics.candidates
  if ($script:fastCompleted.Count) {
    foreach ($entry in ($script:fastCompleted.Values | Sort-Object at -Descending)) {
      @{ id = $entry.id; name = $entry.name; b = $entry.b; version = $entry.version }
    }
  }
  foreach ($entry in $Inventory.recent) {
    $transfer = if ($pending) { $pending[$entry.id] }
    if ($transfer -and !$entry.libraryOnly) { continue }
    if (!$script:fastCompleted -or !$script:fastCompleted.ContainsKey($entry.id)) { $entry }
  }
}
function Get-RecentRevision($Recent) {
  if (!$Recent.Count) { return '0|' }
  $rows = @(foreach ($entry in $Recent) { ,@($entry.id, $entry.name, $entry.b, $entry.version) })
  $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $rows -Compress))
  $hash = [Security.Cryptography.SHA256]::Create()
  try { [BitConverter]::ToString($hash.ComputeHash($bytes)).Replace('-', '') }
  finally { $hash.Dispose() }
}
function Resolve-TransferBytes($Reported, $Cached, [double]$Expected) {
  # Report the greater of the engine's progress and the bytes measured in the mod's download cache.
  $b = $null
  $fromCache = $false
  if ($null -ne $Reported) { $b = [double]$Reported }
  if ($null -ne $Cached) {
    if ($null -eq $b -or [double]$Cached -gt $b) { $b = [double]$Cached; $fromCache = $true }
  }
  if ($null -eq $b) { return $null }
  if ($Expected -gt 0 -and $b -gt $Expected) { $b = $Expected }
  $pct = $null
  if ($Expected -gt 0) { $pct = [Math]::Round(100 * $b / $Expected, 1) }
  @{ b = $b; pct = $pct; fromCache = $fromCache }
}

function Sync-SizeMapFromDisk {
  # Reload the size map when it changes. Both workers use it.
  if (-not $Sizes) { return }
  $file = [IO.FileInfo]::new($Sizes)
  if (-not $file.Exists) { return }
  $stamp = "$($file.LastWriteTimeUtc.Ticks)|$($file.Length)"
  if ($script:sizeFileStamp -eq $stamp) { return }
  Set-WorkshopSizeCache (Read-WorkshopSizes)
  $script:sizeFileStamp = $stamp
}
function Read-WorkshopSizes {
  Read-Json $Sizes ('{"totalBytes":0,"mods":{}}' | ConvertFrom-Json)
}
function Set-WorkshopSizeCache($Document) {
  $map = @{}
  foreach ($entry in $Document.mods.PSObject.Properties) { $map[$entry.Name] = $entry.Value }
  $script:sizeMap = $map
  $script:TotalBytes = [double]$Document.totalBytes
}
function Set-WorkshopSize($Document, [string]$Id, [string]$Name, [double]$Bytes, [bool]$Exact) {
  $entry = [pscustomobject]@{ name = $Name; bytes = $Bytes; exact = $Exact }
  $Document.mods | Add-Member -MemberType NoteProperty -Name $Id -Value $entry -Force
  $script:sizeMap[$Id] = $entry
}
function Save-WorkshopSizes($Document) {
  $Document.totalBytes = [double]($Document.mods.PSObject.Properties | ForEach-Object { [double]$_.Value.bytes } | Measure-Object -Sum).Sum
  Save-Json $Document $Sizes 4
  Set-WorkshopSizeCache $Document
}
function Merge-NewWorkshopSizes($Mods) {
  $mutex = Lock-WorkshopState $Data
  try {
    $document = Read-WorkshopSizes
    foreach ($mod in $Mods) {
      $existing = $document.mods.PSObject.Properties[$mod.id]
      if (!$existing -or (!$existing.Value.bytes -and $mod.size -gt 0)) {
        Set-WorkshopSize $document $mod.id $mod.name $mod.size $mod.sizeKnown
      }
    }
    Save-WorkshopSizes $document
  } finally { Unlock-WorkshopState $mutex }
}
function Read-TrackedServers {
  (Read-Json $ServersPath ([pscustomobject]@{ servers = @() }) -PreserveInvalid -Validate {
    param($state) $state.servers -is [array]
  }).servers
}
function Get-DownloadLocation {
  $saved = Read-Json $DownloadFolderFile $null
  $next = if ($saved.root) { [IO.Path]::Combine([string]$saved.root,'addons') } else { Get-DefaultAddons $DsProfile }
  $steamRoot = Split-Path -Parent $next
  if ($IsLinux) { $steamRoot = 'Z:' + $steamRoot.Replace('/','\') }
  if ($steamRoot.EndsWith('\')) { $steamRoot += '.' }
  @{ current = $Addons; next = $next; custom = [bool]$saved.root
     steamOption = if ($saved.root) { '-addonDownloadDir "' + $steamRoot + '"' } else { '' } }
}
function Set-DownloadLocation([string]$Folder) {
  if (!$Folder -or $Folder -match '["\x00-\x1f]' -or
      ($IsLinux -and (!$Folder.StartsWith('/') -or $Folder.Contains('\'))) -or
      (!$IsLinux -and $Folder -notmatch '^(?:[A-Za-z]:[\\/]|\\\\[^?.\\][^\\]*\\[^\\]+(?:\\|$))')) {
    throw 'Choose an existing folder with a supported absolute path.'
  }
  $downloadRoot = Get-NormalizedFilePath $Folder
  if (![IO.Directory]::Exists($downloadRoot)) { throw 'The selected folder is unavailable.' }
  $leaf = Split-Path -Leaf $downloadRoot
  if ($leaf -ceq 'addons' -or (!$IsLinux -and $leaf -eq 'addons')) {
    $downloadRoot = Split-Path -Parent $downloadRoot
  }
  $addons = [IO.Path]::Combine($downloadRoot,'addons')
  $comparison = if ($IsLinux) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
  $managed = @($DsProfile, $Data, (Join-Path $Root 'armar-server'), (Join-Path $Root 'steamcmd'))
  if (!$IsLinux) {
    $local = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Reforger Mod Downloader'
    $managed += @((Join-Path $local 'app'), (Join-Path $local 'webview'))
  }
  $separator = [IO.Path]::DirectorySeparatorChar
  foreach ($path in $managed) {
    $path = (Get-NormalizedFilePath $path).TrimEnd($separator)
    if ($addons.Equals($path,$comparison) -or $addons.StartsWith($path+$separator,$comparison) -or
        $path.StartsWith($addons+$separator,$comparison)) { throw 'Choose a folder outside the downloader data and engine folders.' }
  }
  for ($entry = [IO.DirectoryInfo]::new($addons); $entry; $entry = $entry.Parent) {
    $item = Get-Item -LiteralPath $entry.FullName -Force -ErrorAction SilentlyContinue
    if ($item -and (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
      throw "Choose a regular folder. The path is linked or is not a directory: $($entry.FullName)"
    }
  }
  [void][IO.Directory]::CreateDirectory($addons)
  $probe = Join-Path $addons ('.rfmm-' + [guid]::NewGuid().ToString('N') + '.tmp')
  $stream = [IO.FileStream]::new($probe,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::DeleteOnClose)
  $stream.Dispose()
  if ($addons.Equals((Get-DefaultAddons $DsProfile),$comparison)) { $downloadRoot = '' }
  Save-Json @{ root = $downloadRoot } $DownloadFolderFile
}
function Save-TrackedServers($ServerRows) {
  Save-Json @{ servers = @($ServerRows) } $ServersPath 6
  $script:serverList = @($ServerRows)
}

function Get-Status {
  Sync-SizeMapFromDisk
  $engines = Get-DS
  $engine = $engines | Select-Object -First 1
  $runningNow = [bool]$engine
  $now = Get-Date
  $transfer = @{ mods = @{}; current = $null; speedB = 0; speedAge = 999 }
  if ($runningNow) {
    # Reading StartTime can fail after an engine exits.
    $startedAt = $null
    try { $startedAt = $engine.StartTime } catch { }
    if ($startedAt) { $transfer = Get-TransferSnapshot (Get-Log) $now $startedAt }
  }
  $inventory = Get-StatusInventory
  $dirs = $inventory.dirs
  $queued = @((Get-Cfg).game.mods)
  Update-StatusCompletions $inventory $now $runningNow
  $pending = $script:transferLogMetrics.candidates
  $clIds = $inventory.client
  $installedIds = @($inventory.installed.Keys)
  if ($inventory.libraryOnly.Count) { $installedIds += @($inventory.libraryOnly.Keys) }
  $hidePending = $false
  foreach ($id in $pending.Keys) {
    if ($id -in $installedIds -or $id -in $clIds) { $hidePending = $true; break }
  }
  if ($hidePending) {
    $clIds = @($clIds | Where-Object { !$pending.ContainsKey($_) })
    $installedIds = @($installedIds | Where-Object { !$pending.ContainsKey($_) })
  }
  if ($script:fastCompleted.Count) {
    $installedIds += @($script:fastCompleted.Keys | Where-Object { $_ -notin $installedIds })
  }
  $installedSet = @{}
  foreach ($i in $installedIds + @($clIds)) { if ($i) { $installedSet[$i] = $true } }
  # Keep batch progress steady when the engine removes temporary files during assembly.
  $qrev = [string](Get-QueueRevision)
  if ($null -eq $script:modHigh -or $null -eq $script:modSizes -or $script:batchRev -ne $qrev) {
    $script:batchRev = $qrev
    $script:modHigh = @{}
    $script:modSizes = @{}
  }
  $batchBytes = [double]0
  $doneBytes = [double]0
  $doneCount = 0
  $unknownSizes = 0
  $estimatedSizes = 0
  $active = @{}
  $credited = @{}
  $queueRows = @{}
  $currentExpected = [double]0
  $currentComplete = $currentQueued = $false
  $queueList = @(foreach ($mod in $queued) {
    $id = Test-ModId $mod.modId
    if (!$id) { continue }
    $dir = $dirs[$id]
    $report = if ($mod.name) { $transfer.mods[[string]$mod.name] }
    if (!$report -and $dir.name) { $report = $transfer.mods[$dir.name] }
    if ($transfer.current.id -eq $id) {
      $report = $transfer.mods[$transfer.current.name]
      if ($report -and $report.at -lt $transfer.current.at) { $report = $null }
    }
    $knownSize = [double]$script:modSizes[$id]
    if ($report -and $report.expB -gt 0) {
      if ($knownSize -gt 0 -and $knownSize -ne $report.expB) { $script:modHigh.Remove($id) }
      $knownSize = $script:modSizes[$id] = $report.expB
    }
    $expected = if ($knownSize -gt 0) { $knownSize } elseif ($mod.size) { [double]$mod.size } else { [double]$sizeMap[$id].bytes }
    $finished = if ($script:fastCompleted) { $script:fastCompleted[$id] }
    $complete = (!$pending -or !$pending.ContainsKey($id)) -and $installedSet.ContainsKey($id)
    if ($transfer.current.id -eq $id) {
      $currentQueued = $true
      $currentExpected = $expected
      $currentComplete = $complete
    }
    if ($complete) {
      $doneCount++
      if ($finished -and !$knownSize) { $expected = [double]$finished.b }
      elseif ($dir -and !$knownSize) { $expected = [double]$dir.bytes }
      $doneBytes += $expected
    } else {
      $credited[$id] = [double]0
      if ($expected -le 0) { $unknownSizes++ }
      elseif (!$knownSize) { $estimatedSizes++ }
      if ($report) {
        $credited[$id] = [double]$report.b
        if (!$transfer.current -and ($now - $report.at).TotalSeconds -le 35) {
          $active[$report.name] = @{ id = $id; name = $report.name; b = $report.b; reportedB = $report.b; expB = $report.expB
            age = [Math]::Max(0, ($now - $report.at).TotalSeconds)
            pct = if ($report.expB) { [Math]::Round(100 * $report.b / $report.expB, 1) } else { 0 } }
        }
      }
      $row = @{ id = $id; name = $mod.name; expB = $expected; estimated = !$knownSize }
      $queueRows[$id] = $row
      $row
    }
    $batchBytes += $expected
  })
  # Steam can fetch dependencies which are absent from the configured mod list.
  if (!$transfer.current -and $transfer.mods.Count) {
    foreach ($entry in $dirs.GetEnumerator()) {
      $report = $transfer.mods[[string]$entry.Value.name]
      if ($report -and !$active.ContainsKey($report.name) -and
          ($now - $report.at).TotalSeconds -le 35 -and !$inventory.installed.ContainsKey($entry.Key)) {
        $active[$report.name] = @{ id = $entry.Key; name = $report.name; b = $report.b; reportedB = $report.b; expB = $report.expB
          age = [Math]::Max(0, ($now - $report.at).TotalSeconds)
          pct = if ($report.expB) { [Math]::Round(100 * $report.b / $report.expB, 1) } else { 0 } }
      }
    }
  }
  if ($transfer.current) {
    $id = $transfer.current.id
    $name = $transfer.current.name
    $dir = $dirs[$id]
    if (!$currentComplete -and ($currentQueued -or $id -notin $installedIds)) {
      $latest = $transfer.mods[$name]
      $expected = if ($latest -and $latest.expB -gt 0) { $latest.expB }
        elseif ($currentExpected -gt 0) { $currentExpected } else { [double]$sizeMap[$id].bytes }
      $row = @{ id = $id; name = $name; expB = $expected }
      if ($latest) {
        $row.b = $row.reportedB = $latest.b
        if ($expected -gt 0) { $row.pct = [Math]::Round(100 * $latest.b / $expected, 1) }
      }
      $path = $dir.path
      if (!$path) {
        # A mod can start before the background library scan reaches its folder.
        $path = Get-AddonDirectories $Addons "*_$id" | Select-Object -First 1 -ExpandProperty FullName
      }
      $row.cachedB = Get-TransferCacheBytes $path
      $last = if ($latest) { $latest.at } else { $transfer.current.at }
      $row.age = [Math]::Max(0.0, [Math]::Floor(($now - $last).TotalSeconds))
      # Use cache bytes when they exceed the engine's latest report.
      $output = Get-TransferOutputProgress $path $transfer.current.at
      $outputBytes = $null
      if ($output -and $output.total -gt 0) {
        if ($expected -le 0) {
          $expected = $output.total
          $row.expB = $expected
          if ($currentQueued) {
            $batchBytes += $expected
            $queueRows[$id].expB = $expected
            $unknownSizes--
            $estimatedSizes++
          }
        }
        $outputBytes = $expected * ($output.b / $output.total)
      }
      $localBytes = $row.cachedB
      if ($null -ne $outputBytes -and ($null -eq $localBytes -or $outputBytes -gt $localBytes)) {
        $localBytes = $outputBytes
      }
      if ($script:cacheTransferId -ne $id -or $script:cacheTransferRun -ne $script:transferLogRun) {
        $script:cacheGrowthAt = $null
      } elseif ($localBytes -gt $script:lastCacheBytes) { $script:cacheGrowthAt = $now }
      $script:cacheTransferId = $id
      $script:cacheTransferRun = $script:transferLogRun
      $script:lastCacheBytes = $localBytes
      if ($script:cacheGrowthAt) { $row.age = [Math]::Min($row.age, ($now - $script:cacheGrowthAt).TotalSeconds) }
      $bytes = Resolve-TransferBytes $(if ($latest) { $latest.b } else { $null }) $localBytes $expected
      if ($bytes) { $row.b = $bytes.b; $row.pct = $bytes.pct; $row.fromCache = $bytes.fromCache }
      $active[$name] = $row
    }
  }
  # Show queued mods with filesystem activity before the engine logs the start of a download.
  if ($runningNow -and !$transfer.current -and !$active.Count -and !$transfer.registered) {
    foreach ($mod in $queued) {
      $id = Test-ModId $mod.modId
      if (!$id -or $inventory.installed.ContainsKey($id)) { continue }
      $dir = $dirs[$id]
      if (!$dir -or ($now - $dir.mtime).TotalSeconds -gt 120) { continue }
      $expected = if ($mod.size) { [double]$mod.size } elseif ($sizeMap[$id]) { [double]$sizeMap[$id].bytes } else { [double]0 }
      $cached = Get-TransferCacheBytes $dir.path
      $bytes = Resolve-TransferBytes $null $cached $expected
      $row = @{ id = $id; name = $mod.name; expB = $expected
                age = [Math]::Max(0.0, [Math]::Floor(($now - $dir.mtime).TotalSeconds)); cachedB = $cached }
      if ($bytes) { $row.b = $bytes.b; $row.pct = $bytes.pct; $row.fromCache = $bytes.fromCache }
      $active[$mod.name] = $row
    }
  }
  if (!$active.Count) { $transfer.speedB = 0 }
  foreach ($row in $active.Values) {
    $id = [string]$row.id
    if (!$id) { continue }
    if ($row.b -gt $script:modHigh[$id]) { $script:modHigh[$id] = [double]$row.b }
    if ($script:modHigh[$id] -gt 0) {
      $row.b = if ($row.expB -gt 0) { [Math]::Min([double]$row.expB, $script:modHigh[$id]) }
        else { $script:modHigh[$id] }
      if ($row.expB -gt 0) { $row.pct = [Math]::Round(100.0 * $row.b / $row.expB, 1) }
    }
    if ($credited.ContainsKey($id) -and $row.b -gt $credited[$id]) { $credited[$id] = [double]$row.b }
  }
  foreach ($row in $queueList) {
    $id = $row.id
    $progress = [Math]::Max([double]$credited[$id], [double]$script:modHigh[$id])
    if ($row.expB -gt 0) { $progress = [Math]::Min($progress, [double]$row.expB) }
    if ($progress -gt 0) { $script:modHigh[$id] = $progress }
    $doneBytes += $progress
  }
  if (!$queueList.Count) {
    $batchBytes = $doneBytes = $doneCount = $unknownSizes = $estimatedSizes = 0
    $queued = @()
    $script:modHigh.Clear()
    $script:modSizes.Clear()
  }
  $pctRaw = if ($batchBytes -gt 0 -and !$unknownSizes) { [Math]::Min(100.0, 100 * $doneBytes / $batchBytes) } else { 0 }
  $verify = $null
  $vf = [IO.FileInfo]::new((Join-Path $Data 'verify.json'))
  if ($vf.Exists) {
    $vstamp = "$($vf.LastWriteTimeUtc.Ticks)|$($vf.Length)"
    if ($script:verifyStamp -ne $vstamp) { $script:verifyFile = Read-Json $vf.FullName $null; $script:verifyStamp = $vstamp }
    $verify = $script:verifyFile
  }
  # The page fetches /completed when the inventory revision changes.
  $recentRev = if ($script:fastCompleted.Count -or $hidePending -or !$inventory.recentRev) {
    Get-RecentRevision @(Get-RecentDownloads $inventory)
  } else { $inventory.recentRev }
  $blocked = if ($queueList.Count) { Read-SharedStateText (Join-Path $Data 'queue-blocked.flag') }
  @{ running = $runningNow; paused = (Test-Path -LiteralPath (Join-Path $Data 'paused.flag'))
     speedB = $transfer.speedB; speedAge = $transfer.speedAge
     doneB = $doneBytes; totalB = $batchBytes; unknownSizes = $unknownSizes; estimatedSizes = $estimatedSizes
     pct = [int][Math]::Floor($pctRaw)
     pctF = [Math]::Round($pctRaw, 2)
     doneCount = $doneCount; totalMods = $queued.Count
     addonsB = $inventory.bytes; inventoryPending = [bool]$inventory.pending
     active = @($active.Values); cl = $clIds; installedIds = $installedIds; failed = @(Get-SkippedNames)
     installedVersions = $inventory.versions; engineRegistered = [bool]$transfer.registered
     queueBlocked = $null -ne $blocked; workshopRetry = $blocked -eq 'workshop-retry'
     engineCompileFailed = !$runningNow -and (Test-LastEngineCompileFailure)
     engineInstalled = [IO.File]::Exists((Get-CurrentEngineExecutable))
     queue = @($queueList); queueRevision = $qrev; recentRev = $recentRev; tok = $token; verify = $verify }
}
function Start-DS {
  $ctl = Lock-Engine
  if (-not $ctl) { return 'another start/stop is in progress - try again' }
  try {
    if (!@((Get-Cfg).game.mods).Count) { return 'nothing to download - the queue is empty' }
    if (![IO.File]::Exists((Get-CurrentEngineExecutable))) {
      if ($Desktop) { throw 'Choose Install engine in Downloads to start the queue.' }
      throw 'Run setup to install the download engine before starting downloads.'
    }
    $mine = Get-DS -Fresh
    if ($null -eq $mine) { return 'cannot read the process list right now - press Start again' }
    if (@($mine).Count) { return 'already running' }
    # Refuse to share a profile with a server the downloader does not own.
    if (Get-EngineProcesses) {
      return 'another ArmaReforgerServer is already running - close it, then press Start'
    }
    # Trim completed mods before start to stay below the engine's 1 MB download-list limit.
    $trim = & (Join-Path $PSScriptRoot 'trim-config.ps1')
    if ($LASTEXITCODE -ne 0) { throw "Could not prepare the download queue: $($trim -join ' ')" }
    Remove-Item -LiteralPath (Join-Path $Data 'queue-blocked.flag') -Force -ErrorAction SilentlyContinue
    # Start the engine only when mods remain after trimming.
    $left = @((Get-Cfg).game.mods).Count
    if ($left -eq 0) { return 'nothing to download - the queue is empty' }
    Start-DownloadEngine
    Remove-Item (Join-Path $Data 'paused.flag') -Force -ErrorAction SilentlyContinue
    # Return without waiting for startup. The watchdog handles early exits.
    'Downloads started.'
  } finally { Unlock-Engine $ctl }
}
function Stop-DS {
  $ctl = Lock-Engine
  if (-not $ctl) { throw 'another start/stop is in progress - try again' }
  try {
    New-Item -ItemType File -Force (Join-Path $Data 'paused.flag') | Out-Null
    # Verify that the engine stopped before the caller edits its config.
    $p = Get-DS -Fresh
    if ($null -eq $p) { throw 'cannot read the process list right now - nothing was changed, try again in a moment' }
    if (-not $p) { return 'not running' }
    $p | Stop-Process -Force
    # Wait for the old engine to exit before allowing a restart.
    foreach ($i in 1..20) {
      $remaining = Get-DS -Fresh
      if ($null -ne $remaining -and !@($remaining).Count) { return 'Downloads paused.' }
      Start-Sleep -Milliseconds 500
    }
    throw 'could not confirm the downloader stopped'
  } finally { Unlock-Engine $ctl }
}
function Invoke-Verify {
  # Verify only mods tracked in the Workshop size map.
  $script:exactCache = @{}
  $script:dirCacheAt = $script:clCacheAt = [datetime]::MinValue
  $inventory = Read-StatusInventory
  $mods = Get-Queued $Cfg
  $queued = @{}
  foreach ($mod in $mods) {
    $id = Test-ModId $mod.modId
    if ($id) { $queued[$id] = $mod }
  }
  $engine = Get-DS -Fresh | Select-Object -First 1
  if ($engine -and $engine.StartTime) {
    $now = Get-Date
    $null = Get-TransferSnapshot (Get-Log) $now $engine.StartTime
    Update-StatusCompletions $inventory $now $true
  }
  $installed = @{}
  foreach ($entry in (Get-RecentDownloads $inventory)) { $installed[$entry.id] = $true }
  $ok = 0; $partial = 0; $suspects = @()
  foreach ($id in $sizeMap.Keys) {
    $sm = $sizeMap[$id]; $exp = [double]$sm.bytes
    $d = $inventory.dirs[$id]
    if ($installed.ContainsKey($id)) {
      $ok++
      continue
    }
    if (!$d -or (Test-LocalAddon ([IO.DirectoryInfo]::new($d.path)))) { continue }
    $truncated = if (!$engine) { Get-TruncatedAddonPayload $d.path }
    if ($queued.ContainsKey($id) -and !$truncated) { continue }
    $partial++
    $suspects += @{ id = $id; name = $d.name; expB = $exp; actB = [double]$d.bytes; truncated = $truncated }
  }
  $script:verify = @{ id = [guid]::NewGuid().ToString('N'); at = (Get-Date -f 'HH:mm:ss'); ok = $ok; partial = $partial
                      suspects = $suspects }
  # the status reply may come from another worker process: keep the result on disk
  Save-Json $script:verify (Join-Path $Data 'verify.json') 5
  "verify: $ok complete, $partial partial"
}
function Invoke-RequeuePartialMod([string]$Id, [switch]$Repair) {
  $Id = Test-ModId $Id
  if (!$Id -or !$sizeMap.ContainsKey($Id)) { throw 'Unknown mod ID.' }
  $script:exactCache = @{}
  $script:dirCacheAt = $script:clCacheAt = [datetime]::MinValue
  $inventory = Read-StatusInventory
  $dir = $inventory.dirs[$Id]
  if (!$dir -or (Test-LocalAddon ([IO.DirectoryInfo]::new($dir.path))) -or (!$Repair -and $Id -in $inventory.recent.id)) {
    throw 'This mod no longer has an incomplete download.'
  }
  if ($Repair) {
    $ctl = Lock-Engine
    if (!$ctl) { throw 'The downloader is busy. Try again.' }
    try {
      $engine = Get-DS -Fresh
      if ($null -eq $engine -or @($engine).Count -or (Get-EngineProcesses)) {
        throw 'Pause downloads and close any running dedicated server before repairing this package.'
      }
      Assert-ReforgerClientClosed
      $entry = (Get-Cfg).game.mods | Where-Object modId -eq $Id | Select-Object -First 1
      $have = Get-HaveIds -Fresh
      if ($have.ContainsKey($Id) -or !(Get-TruncatedAddonPayload $dir.path)) { throw 'This package is no longer eligible for repair.' }
      New-Item -ItemType File -Force (Join-Path $Data 'paused.flag') | Out-Null
      if (!$entry) { Add-QueuedMods @([pscustomobject]@{ modId = $Id; name = $dir.name }) -KeepPaused | Out-Null }
      $trim = & (Join-Path $PSScriptRoot 'trim-config.ps1') -RepairModId $Id
      if ($LASTEXITCODE -ne 0 -or !($trim -match '^quarantined truncated package:')) {
        throw 'The incomplete package could not be backed up. Its queue entry is still available.'
      }
      Remove-Item -LiteralPath (Join-Path $Data 'queue-blocked.flag') -Force -ErrorAction SilentlyContinue
      Invoke-Verify | Out-Null
      return 'Incomplete package backed up. Select Start to download a fresh copy.'
    } finally { Unlock-Engine $ctl }
  }
  $queued = Add-QueuedMods @([pscustomobject]@{ modId = $Id; name = $dir.name })
  Invoke-Verify | Out-Null
  if (!$queued.count) { return "'$($dir.name)' is already queued." }
  "Queued '$($dir.name)'$($queued.note)."
}
function Get-IssueReport {
  # Export only counts, version numbers, and fixed labels. Log lines are used only as pattern inputs.
  $queue = Get-Queued $Cfg
  $inventory = Get-StatusInventory
  $verify = Read-Json (Join-Path $Data 'verify.json') $null
  $engine = Get-DS
  $queueState = if ($null -eq $queue) { 'unreadable' }
    elseif ((Read-SharedStateText (Join-Path $Data 'queue-blocked.flag')) -eq 'workshop-retry') { 'paused after Workshop lookup failures' }
    elseif (Test-Path -LiteralPath (Join-Path $Data 'queue-blocked.flag')) { 'blocked on verification' }
    elseif (Test-Path -LiteralPath (Join-Path $Data 'paused.flag')) { 'paused' }
    elseif ($engine) { 'running' } else { 'idle' }
  $platform = if ($IsLinux) { 'Linux' } else { 'Windows' }
  $version = if ($UserAgent -match '/(\d+\.\d+\.\d+)$') { $Matches[1] } else { 'development' }
  $lines = @(
    '### What happened?', '', '### Steps to reproduce', '', '### What did you expect?', '',
    '### Downloader diagnostics', '', '~~~text',
    "App $version | $platform $([Environment]::OSVersion.Version) | PowerShell $($PSVersionTable.PSVersion)",
    "Engine installed: $([IO.File]::Exists((Get-CurrentEngineExecutable))); process running: $([bool]$engine)",
    "Queue: $queueState; entries: $($queue.Count)",
    "Addons: directory available $([IO.Directory]::Exists($Addons)); custom location $([bool]$env:RFMM_DOWNLOAD_ROOT)",
    "Library: validated mods $($inventory.recent.Count); scan pending $([bool]$inventory.pending); tracked servers $($serverList.Count)"
  )
  if ($verify) { $lines += "Last Verify: $([int]$verify.ok) complete, $([int]$verify.partial) partial" }
  $checks = [ordered]@{
    'Engine' = @{
      path = (Get-Log).FullName
      patterns = [ordered]@{
        'Workshop downloads started' = '\bAddon Download started\b'
        'Workshop downloads refused or failed' = 'Failed to fetch addon details|Workshop.*(?:failed|denied|refused|timed out)'
        'Engine registration' = '\bServer registered\b'
        'Engine initialization or config errors' = 'Unable to initialize the game|JSON is Invalid|Error loading.*config'
        'Script compiler errors' = '\bSCRIPT\s+\(E\)'
        'Undefined script functions' = '\bSCRIPT\s+\(E\):.*\bUndefined function\b'
        'Missing packages or resources' = 'Addon loading failed|RESOURCES \(E\): Failed to load'
        'Disk or network errors' = 'No space left|disk full|access denied|connection (?:timed out|refused)'
      }
    }
    'Watchdog' = @{
      path = (Join-Path $Data 'watchdog.log')
      patterns = [ordered]@{
        'Retries or stalls' = 'restarted downloader|downloader inactive'
        'Engine stopped with unverified queue' = 'queued mods failed verification'
        'Workshop skips' = 'skipped after 3 Workshop errors'
        'Workshop retries paused' = 'paused after repeated Workshop lookup failures'
        'Queue, recovery, or process query errors' = 'could not |failed:|cannot read'
      }
    }
    'App' = @{
      path = (Join-Path $Data 'actions.log')
      patterns = [ordered]@{
        'Download commands' = '\s/(?:start|pause|resume-all|verify|clear-queue|cancel-downloads|queue-server|remove-queued-mod|requeue-partial-mod)(?:\s|\?)'
        'Server and Workshop commands' = '\s/(?:add-server|refresh-servers?|add-mod|join-server)(?:\s|\?)'
        'Preset commands' = '\s/(?:make-preset|edit-preset)(?:\s|\?)'
        'Update and settings commands' = '\s/(?:check-app-update|save-download-folder|uninstall-app(?:-and-engine)?)(?:\s|\?)'
        'Queue, settings, directory, or preset request errors' = '\srequest failed\s'
      }
    }
  }
  foreach ($section in $checks.Keys) {
    $source = $checks[$section]
    $recent = @(if ($source.path) { Get-Content -LiteralPath $source.path -Tail 1200 -Encoding UTF8 -ErrorAction SilentlyContinue })
    if (!$recent.Count) { $lines += "${section}: no recent log data"; continue }
    $lines += "${section} events in last $($recent.Count) log lines"
    $lastEvents = @{}
    foreach ($label in $source.patterns.Keys) {
      $hits = @(0..($recent.Count - 1) | Where-Object { $recent[$_] -match $source.patterns[$label] })
      $lines += "  ${label}: $($hits.Count)"
      if ($hits.Count) { $lastEvents[$label] = $hits[-1] }
    }
    if ($lastEvents.Count) {
      $orderedEvents = $lastEvents.GetEnumerator() | Sort-Object Value | ForEach-Object Key
      $lines += '  Last occurrence of each observed category: ' + ($orderedEvents -join ' -> ')
    }
  }
  ($lines + '~~~') -join [Environment]::NewLine
}
function Get-HaveIds([switch]$Fresh) {
  if (!$Fresh -and ((Get-Date) - $script:haveAt).TotalSeconds -lt 3) { return $script:haveCache }
  $have = @{}
  foreach ($path in @((Get-ClientAddons $DsProfile), (Get-DefaultAddons $DsProfile)) | Select-Object -Unique) {
    foreach ($d in (Get-AddonDirectories $path)) {
      if ($d.Name -notmatch '(?:^|_)([0-9a-f]{16})$') { continue }
      $id = $Matches[1].ToUpperInvariant()
      if (!$have.ContainsKey($id) -and (Test-QueuedAddonComplete $d -Fresh:$Fresh)) { $have[$id] = $true }
    }
  }
  $script:haveCache = $have; $script:haveAt = Get-Date
  $have
}
function Get-UiHaveIds {
  $inv = Get-StatusInventory
  if ($inv.pending) { $inv = Read-StatusInventory }
  $have = @{}
  foreach ($entry in (Get-RecentDownloads $inv)) { $have[$entry.id] = $true }
  $have
}

function ConvertTo-ServerQueueMod($Mod) {
  $entry = [pscustomobject]@{ modId = $Mod.id; name = $Mod.name }
  $size = if ($Mod.size) { $Mod.size } else { $Mod.e }
  if ($size -gt 0) { $entry | Add-Member -NotePropertyName size -NotePropertyValue ([double]$size) }
  $entry
}

function Get-ServerModsToQueue($Mods, [switch]$Fresh) {
  $have = Get-HaveIds -Fresh:$Fresh
  foreach ($mod in $Mods) {
    if ((Test-ModId $mod.id) -and $mod.id -notin $script:builtInAddonIds -and !$have.ContainsKey($mod.id)) { $mod }
  }
}

function Invoke-QueueServer([string]$Id) {
  $srv = @($serverList | Where-Object { $_.id -eq $Id })[0]
  if (-not $srv) { throw 'unknown server id' }
  $name = if ($srv.PSObject.Properties['key'] -and $srv.key) { [string]$srv.key } else { ([string]$srv.name -split '\|')[0].Trim() }
  $ctl = Lock-Engine
  if (!$ctl) { throw 'The downloader is busy. Try reordering the queue again.' }
  try {
    $firstIds = @{}
    $first = @(foreach ($mod in (Get-ServerModsToQueue $srv.mods -Fresh)) {
      $id = Test-ModId $mod.id
      if (!$id -or $firstIds.ContainsKey($id)) { continue }
      $firstIds[$id] = $true
      ConvertTo-ServerQueueMod $mod
    })
    if (!$first.Count) { return "nothing to do - all $($srv.mods.Count) mods of '$name' are already installed" }
    $engine = Get-DS -Fresh
    if ($null -eq $engine) { throw 'Cannot check whether the downloader is running. Try again.' }
    $paused = !@($engine).Count -and (Get-Cfg).game.mods.Count -and (Test-Path -LiteralPath (Join-Path $Data 'paused.flag'))
    Stop-DS | Out-Null
    $restCount = Update-Cfg {
      param($cfg)
      $existing = @{}
      foreach ($mod in $cfg.game.mods) { $existing[$mod.modId] = $mod }
      $priority = @($first | ForEach-Object {
        $queued = $existing[$_.modId]
        if ($queued) { $queued } else { $_ }
      })
      $rest = @($cfg.game.mods | Where-Object { !$_.modId -or !$firstIds.ContainsKey($_.modId) })
      $cfg.game.mods = @($priority + $rest)
      $cfg | Add-Member -NotePropertyName rfmmPriority -NotePropertyValue @($priority.modId) -Force
      $rest.Count
    } $Cfg
    # Background refreshes and update checks must not apply an older queue snapshot.
    Reset-QueueRevision
    $note = if ($paused) { ' (downloads remain paused)' } else { Get-StartNote }
    "Prioritized $($first.Count) mods from '$name'. $restCount other mods will wait$note."
  } finally { Unlock-Engine $ctl }
}
function Invoke-StartQueue {
  $script:dirCacheAt = (Get-Date).AddMinutes(-10)
  $script:haveAt = (Get-Date).AddMinutes(-10)
  Start-DS
}
function Invoke-PauseQueue {
  $ctl = Lock-Engine
  if (!$ctl) { throw 'The downloader is busy. Try pausing again.' }
  try {
    $message = Stop-DS
    Reset-QueueRevision
    $message
  } finally { Unlock-Engine $ctl }
}
function Invoke-MakePreset([string]$Id) {
  $out = & (Join-Path $PSScriptRoot 'make-preset.ps1') -ServerId $Id -Summary
  Clear-PresetChangedMarker $Id
  ($out | Out-String).Trim()
}
function Start-PresetJob([string]$Id) {
  if ($script:presetJob) {
    if ($script:presetJob.job.State -in 'Running','NotStarted') { throw 'A preset is already being saved.' }
    $null = Complete-PresetJob $script:presetJob.id
  }
  $server = $serverList | Where-Object id -eq $Id | Select-Object -First 1
  if (!$server) { throw 'Server not found.' }
  $jobId = 'preset-' + [guid]::NewGuid().ToString('N')
  $job = Start-Job -ArgumentList (Join-Path $PSScriptRoot 'make-preset.ps1'),$Id,$Data -ScriptBlock {
    param($path,$id,$dataDir)
    $env:RFMM_DATA = $dataDir
    & $path -ServerId $id -Summary
  }
  $script:presetJob = @{ id = $jobId; job = $job; serverId = $Id; modIds = ($server.mods.id -join ',') }
  @{ job = $jobId; msg = 'Saving preset...' }
}
function Complete-PresetJob([string]$Id) {
  $entry = $script:presetJob
  if (!$entry -or $entry.id -ne $Id) { return @{ state = 'failed'; error = 'Preset job not found.' } }
  if ($entry.job.State -in 'Running','NotStarted') { return @{ state = 'running' } }
  try {
    if ($entry.job.State -ne 'Completed') {
      $reason = $entry.job.ChildJobs[0].JobStateInfo.Reason
      return @{ state = 'failed'; error = if ($reason) { $reason.Message } else { 'Could not save the preset.' } }
    }
    $message = (Receive-Job $entry.job -ErrorAction Stop | Out-String).Trim()
    $server = $serverList | Where-Object id -eq $entry.serverId | Select-Object -First 1
    if ($server -and ($server.mods.id -join ',') -eq $entry.modIds) { Clear-PresetChangedMarker $entry.serverId }
    @{ state = 'done'; msg = $message }
  } catch { @{ state = 'failed'; error = $_.Exception.Message } }
  finally { Remove-Job $entry.job -Force; $script:presetJob = $null }
}
function Clear-PresetChangedMarker([string]$Id) {
  $mutex = Lock-WorkshopState $Data
  try {
    $current = @(Read-TrackedServers)
    $server = $current | Where-Object id -eq $Id | Select-Object -First 1
    if ($server -and $server.changed) {
      $server.changed = $null
      Save-TrackedServers $current
    }
  } finally { Unlock-WorkshopState $mutex }
}
function Get-DirectoryResponse([string]$Resource, [int]$Ttl = 30, [switch]$Refresh, [switch]$AllowMissing, [int]$TimeoutSec = 10) {
  $now = [DateTime]::UtcNow
  $entry = $script:directoryCache[$Resource]
  if (!$Refresh -and $entry -and $entry.expires -gt $now) { return $entry.response }
  $response = Invoke-WorkshopApi -Uri "$ApiBase/$Resource" -Headers $ApiH -TimeoutSec $TimeoutSec -AllowMissing:$AllowMissing
  if ($response.error -or ($response.status -and $response.status -ne 'success')) { throw 'The directory could not complete this request.' }
  if (!$entry -and $script:directoryCache.Count -ge 64) {
    $oldest = $script:directoryCache.GetEnumerator() | Sort-Object { $_.Value.expires } | Select-Object -First 1
    $null = $script:directoryCache.Remove($oldest.Key)
  }
  $script:directoryCache[$Resource] = @{ expires = [DateTime]::UtcNow.AddSeconds($Ttl); response = $response }
  $response
}
function Get-DirectoryPage($Query) {
  $page = 0
  if ([int]::TryParse($Query['page'], [ref]$page)) { return [Math]::Max(1, [Math]::Min(100000, $page)) }
  1
}
function Search-Mods($Query) {
  $search = ([string]$Query['q']).Trim()
  $refresh = $Query['refresh'] -eq '1'
  $empty = @{ total = 0; page = 1; pages = 0; mods = @() }
  $id = Test-ModId $search
  if ($id) {
    $m = (Get-DirectoryResponse "mods/$id" 90 -Refresh:$refresh -AllowMissing).mod
    if ($m.id -eq $id -and !$m.private) {
      return @{ total = 1; page = 1; pages = 1; mods = @((Get-WorkshopPreview $m)) }
    }
    return $empty
  }
  $page = Get-DirectoryPage $Query
  $sort = [string]$Query['sort']
  if ($sort -notin 'popularity','most-rated','newest','created','recently-updated','highest-rated','subscribers','version_size','largest','name') { $sort = 'popularity' }
  $resource = "mods?page=$page&sort=$sort"
  if ($search) { $resource += "&search=$([uri]::EscapeDataString($search.Substring(0, [Math]::Min($search.Length, 120))))" }
  foreach ($tag in @(([string]$Query['tags'] -split ',') | Select-Object -First 5)) {
    if ($tag -match '^[A-Z0-9_ -]{1,32}$') { $resource += "&tags=$([uri]::EscapeDataString($tag.ToUpperInvariant()))" }
  }
  $r = Get-DirectoryResponse $resource 90 -Refresh:$refresh -AllowMissing
  if (!$r) { return $empty }
  if ($r.data -isnot [array]) { throw 'Workshop returned an unexpected search response. Try again.' }
  @{ total = [int]$r.meta.totalMods; page = if ($r.meta.currentPage) { [int]$r.meta.currentPage } else { $page }
     pages = [int]$r.meta.totalPages
     mods = @($r.data | Where-Object { (Test-ModId $_.id) -and !$_.private } | ForEach-Object { Get-WorkshopPreview $_ }) }
}
function Get-WorkshopPreview($Mod) {
  @{
    id = Test-ModId $Mod.id; name = [string]$Mod.name; author = [string]$Mod.author
    summary = [string]$Mod.summary; size = [double]$Mod.size; version = [string]$Mod.version
    gameVersion = [string]$Mod.gameVersion; subscribers = $Mod.subscriberCount
    rating = $Mod.rating; ratingCount = $Mod.ratingCount; updatedAt = $Mod.updatedAt; deployments = $Mod.analytics.totalDeployments
    tags = @($Mod.tags | Where-Object { $_ -is [string] }); image = [string]$Mod.imageUrl
  }
}
function Get-WorkshopDetails([string]$Id, [switch]$Refresh) {
  $id = Test-ModId $Id
  if (!$id) { throw 'Invalid Workshop ID.' }
  $mod = (Get-DirectoryResponse "mods/$id" 90 -Refresh:$Refresh -AllowMissing).mod
  if ($mod.id -ne $id -or $mod.private) { throw 'This Workshop item is unavailable.' }
  $preview = Get-WorkshopPreview $mod
  $preview.description = [string]$mod.description
  $preview.images = @((@($mod.previewImages) + @($mod.screenshots)) | Where-Object { $_ -is [string] } | Select-Object -Unique -First 8)
  $preview.dependencies = @($mod.dependencies | Where-Object { (Test-ModId $_.id) -and $_.id -notin $script:builtInAddonIds } |
    Select-Object @{ Name = 'id'; Expression = { Test-ModId $_.id } }, name, version, size)
  $preview.scenarios = @($mod.scenarios | Where-Object { $_ } | Select-Object name, id)
  $preview.totalSize = [double]$mod.totalSize
  $preview.obsolete = [bool]$mod.obsolete
  $preview.license = [string]$mod.license
  $preview
}
function Get-WorkshopVersions([string]$Id, [string]$Version) {
  $id = Test-ModId $Id
  if (!$id) { throw 'Invalid Workshop ID.' }
  if ($Version) {
    if ($Version -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$') { throw 'Invalid Workshop version.' }
    $row = (Get-DirectoryResponse "mods/$id/versions/$([uri]::EscapeDataString($Version))" 300 -AllowMissing).data
    if (!$row -or $row.version -cne $Version) { throw 'This Workshop version is unavailable.' }
    return @{ changelog = [string]$row.changelog }
  }
  $rows = (Get-DirectoryResponse "mods/$id/versions" 90).data.versions
  @{ versions = @($rows | Where-Object { $_ -and $_.published -ne $false } | Select-Object version, gameVersion, size, createdAt) }
}
function Get-ModDeps([string]$Id) {
  # Include dependencies in the queue and size estimate.
  @((Get-DirectoryResponse "mods/$Id/dependencies" 90).data.dependencies)
}
function Get-StartNote {
  # Starting can fail (no engine installed, another server running). The queue change
  # itself already succeeded, so report the failure instead of failing the action.
  try { " ($(Start-DS))" } catch { " (could not start: $($_.Exception.Message))" }
}

function Add-QueuedMods($Mods, [string]$QueueRevision, [switch]$KeepPaused) {
  $ctl = Lock-Engine
  if (!$ctl) { throw 'The downloader is busy. Try adding the mods again.' }
  try {
    if ($PSBoundParameters.ContainsKey('QueueRevision') -and $QueueRevision -ne [string](Get-QueueRevision)) {
      return @{ count = 0; queueChanged = $true }
    }
    $config = Get-Cfg
    $existing = @{}
    foreach ($mod in $config.game.mods) { $existing[$mod.modId] = $true }
    $add = @(foreach ($mod in $Mods) {
      if ($existing.ContainsKey($mod.modId)) { continue }
      $existing[$mod.modId] = $true
      $mod
    })
    if (!$add.Count) {
      return @{ count = 0; note = '' }
    }
    $engine = Get-DS -Fresh
    if ($null -eq $engine) { throw 'Cannot check whether the downloader is running. Try again.' }
    $wasRunning = @($engine).Count -gt 0
    $paused = !$wasRunning -and $config.game.mods.Count -and (Test-Path -LiteralPath (Join-Path $Data 'paused.flag'))
    # A priority engine uses its own config, so appending to the waiting queue cannot overwrite its batch.
    $priorityRunning = [IO.File]::Exists("$Cfg.priority.json") -and @(Get-PriorityQueue $config).Count
    if ($wasRunning -and (!$priorityRunning -or $KeepPaused)) { Stop-DS | Out-Null }
    $count = Update-Cfg {
      param($cfg)
      # Read again after stopping the engine, which can write the config as it exits.
      $existing = @{}
      foreach ($mod in $cfg.game.mods) { $existing[$mod.modId] = $true }
      $new = @($add | Where-Object { !$existing.ContainsKey($_.modId) })
      $cfg.game.mods = @($cfg.game.mods) + $new
      $new.Count
    } $Cfg
    $note = if ($paused) { ' (downloads remain paused)' }
      elseif (!$KeepPaused -and ($count -gt 0 -or $wasRunning)) { Get-StartNote } else { '' }
    @{ count = $count; note = $note }
  } finally { Unlock-Engine $ctl }
}
function Get-WorkshopModForAdd([string]$Id, [int]$TimeoutSec = 10) {
  $resource = "mods/$Id"
  $now = [datetime]::UtcNow
  $entry = $script:directoryCache[$resource]
  if ($entry -and $entry.expires -gt $now) { return $entry.response.mod }
  # A public catalog result already verifies the item if its detail endpoint is slow.
  $mod = $script:directoryCache.GetEnumerator() | Where-Object { $_.Key.StartsWith('mods?') -and $_.Value.expires -gt $now } |
    ForEach-Object { $_.Value.response.data } | Where-Object { (Test-ModId $_.id) -eq $Id -and $_.name -and !$_.private } | Select-Object -First 1
  if ($mod) { return $mod }
  try { (Get-DirectoryResponse $resource 90 -AllowMissing -TimeoutSec $TimeoutSec).mod }
  catch [TimeoutException] { (Get-DirectoryResponse $resource 90 -AllowMissing -TimeoutSec $TimeoutSec).mod }
}
function Invoke-AddMod([string]$Id) {
  # Append the mod and its dependencies to the queue.
  $Id = Test-ModId $Id
  if (!$Id) { throw 'not a mod id' }
  if ($Id -in $script:builtInAddonIds) { return 'This addon is included with the game.' }
  # Check the disk again in case a cached addon has been removed.
  $script:haveAt = $script:dirCacheAt = (Get-Date).AddMinutes(-10)
  $have = Get-HaveIds -Fresh
  $j = Get-Cfg
  $queued = @{}
  foreach ($m in $j.game.mods) { $queued[$m.modId] = $true }
  if ($queued.ContainsKey($Id) -or $have.ContainsKey($Id)) { return "already $(if ($have.ContainsKey($Id)) { 'installed' } else { 'queued' }) - nothing to add" }
  $m = Get-WorkshopModForAdd $Id
  if ((Test-ModId $m.id) -ne $Id -or !$m.name -or $m.private) {
    throw 'No public Workshop mod matches this ID. Check the ID or choose another mod.'
  }
  $add = @([PSCustomObject]@{ modId = $Id; name = [string]$m.name; size = [double]$m.size })
  $depNames = @()
  $seen = @{}; $seen[$Id] = $true
  $queue2 = @(@{ id = $Id; depth = 0 })
  # Cap the dependency scan at 20 seconds and 200 mods. Queue the results found so far.
  $budget = (Get-Date).AddSeconds(20)
  $cap = 200
  $cut = $false
  $depsUnavailable = $false
  while ($queue2.Count) {
    if ((Get-Date) -gt $budget -or $add.Count -ge $cap) { $cut = $true; break }
    $cur = $queue2[0]; $queue2 = @($queue2 | Select-Object -Skip 1)
    if ($cur.depth -ge 3) { continue }
    try {
      $dependencies = if ($cur.id -eq $Id -and $m.dependencies -is [array]) { $m.dependencies } else { Get-ModDeps $cur.id }
    } catch { $depsUnavailable = $true; continue }
    foreach ($d in $dependencies) {
      if ($add.Count -ge $cap) { $cut = $true; break }
      $did = Test-ModId $d.id
      if (!$did -or $did -in $script:builtInAddonIds) { continue }
      if ($seen[$did] -or $queued.ContainsKey($did) -or $have.ContainsKey($did)) { continue }
      $seen[$did] = $true
      $add += [PSCustomObject]@{ modId = $did; name = [string]$d.name; size = [double]$d.size }
      $depNames += [string]$d.name
      $queue2 += @{ id = $did; depth = $cur.depth + 1 }
    }
    if ($cut) { break }
  }
  $queueChange = Add-QueuedMods @($add | ForEach-Object { [PSCustomObject]@{ modId = $_.modId; name = $_.name } })
  Merge-NewWorkshopSizes @($add | ForEach-Object { @{ id = $_.modId; name = $_.name; size = $_.size; sizeKnown = $_.size -gt 0 } })
  $msg = "Queued '$($m.name)'"
  if ($depNames.Count) { $msg += " and $($depNames.Count) dependencies" }
  if ($cut) { $msg += '. Dependency search reached its limit' }
  if ($depsUnavailable) { $msg += '. Workshop could not verify all dependencies' }
  $msg + $queueChange.note
}
function Test-DirectoryServerId([string]$Id) {
  # Official Nitrado servers use numeric IDs prefixed by the hosting provider.
  $Id -match '\A(?:[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|nitrado_[0-9]{1,16})\z'
}
function Get-ServerPreview($Server) {
  @{
    id = $Server.id; name = $Server.name; players = $Server.players; maxPlayers = $Server.maxPlayers
    region = $Server.region; online = [bool]$Server.online; modCount = $Server.modCount
    scenarioName = $Server.scenarioName; scenarioId = $Server.scenarioId
    platforms = @($Server.platforms | Where-Object { $_ })
    platform = $Server.platform; official = $Server.official; locked = $Server.passwordProtected
    battleye = $Server.battlEye; queue = $Server.queue; queueMax = $Server.queueMax
    gameVersion = $Server.gameVersion; lastSeen = $Server.lastSeen; image = $Server.scenarioThumbnailUrl
    joinable = [bool]($Server.online -and $Server.joinable -ne $false -and ($script:localGameExecutable -or $Server.joinUrl))
  }
}
function Get-ServerPopulation($Server) {
  if (!$Server.online -or $null -eq $Server.players -or $Server.players -lt 0) { return }
  if ($Server.players -eq 0) { return 'none' }
  if ($Server.maxPlayers -le 0) { return }
  if ($Server.players -ge $Server.maxPlayers) { return 'full' }
  if ($Server.players * 3 -le $Server.maxPlayers) { return 'low' }
  if ($Server.players * 3 -le $Server.maxPlayers * 2) { return 'medium' }
  'high'
}
function Get-FilteredServerPage([string]$Resource, [string[]]$Bands, [int]$Page,
    [string[]]$RegionsFirst, [string[]]$EligibleRegions, [switch]$LimitLatency, [switch]$Refresh,
    [switch]$CountMatches) {
  $key = "$Resource|$($Bands -join ',')|$($RegionsFirst -join ',')|$($EligibleRegions -join ',')|$LimitLatency"
  $scan = $script:filteredBrowse
  if ($Refresh -or !$scan -or $scan.key -ne $key -or $scan.expires -lt [datetime]::UtcNow) {
    $groups = @($RegionsFirst | Where-Object { $_ })
    if (!$LimitLatency -or !$groups.Count) { $groups += '' }
    $scan = @{ key = $key; rows = [Collections.Generic.List[object]]::new(); seen = @{}
               groups = $groups; group = 0; next = 1; last = 1; requests = 0
               dataset = $null; refresh = [bool]$Refresh; seekEmpty = $Bands.Count -eq 1 -and $Bands[0] -eq 'none' -and
                 $Resource.StartsWith('servers?sort=players&'); low = 0; high = 0 }
    $script:filteredBrowse = $scan
  }
  $scan.expires = [datetime]::UtcNow.AddSeconds(60)
  # Read measured regions in latency order. The final group retains the directory order for unmeasured servers.
  $wanted = $Page * 24 + 1
  $batchLimit = if ($CountMatches) { 2 } else { 5 }
  $sortByPlayers = $Resource.StartsWith('servers?sort=players&')
  for ($step = 0; $step -lt $batchLimit -and $scan.group -lt $scan.groups.Count -and
      ($CountMatches -or $scan.rows.Count -lt $wanted); $step++) {
    $region = $scan.groups[$scan.group]
    $query = if ($region) { "$Resource&region=$region" } else { $Resource }
    $batchResource = "$query&perPage=100&page=$($scan.next)"
    $cached = $script:directoryCache[$batchResource]
    if ($scan.requests -ge 15 -and ($scan.refresh -or !$cached -or $cached.expires -le [datetime]::UtcNow)) {
      Start-Sleep -Milliseconds 1050
    }
    $batch = Get-DirectoryResponse $batchResource 60 -Refresh:$scan.refresh
    $scan.requests++
    if ($scan.next -eq 1) {
      $scan.last = [int]$batch.meta.totalPages
      if (!$scan.dataset) { $scan.dataset = $batch.dataset }
    }
    # With descending player order, seek to the first page containing empty servers.
    # Keep the request size at 100 because larger page strides can omit results.
    $hasEmpty = $hasPlayers = $false
    if ($sortByPlayers -and $Bands.Count) {
      foreach ($server in $batch.data) {
        if (!$server.online -or $null -eq $server.players) { continue }
        if ($server.players -eq 0) { $hasEmpty = $true; break }
        if ($server.players -gt 0) { $hasPlayers = $true }
      }
    }
    if ($scan.seekEmpty -and ($scan.low -gt 0 -or ($scan.next -eq 1 -and $hasPlayers -and !$hasEmpty -and $scan.last -gt 1))) {
      if ($scan.low -eq 0) { $scan.low = 2; $scan.high = $scan.last }
      # A page with only unreported counts may be past the empty servers.
      elseif ($hasEmpty -or !$hasPlayers) { $scan.high = $scan.next }
      else { $scan.low = $scan.next + 1 }
      if ($scan.low -lt $scan.high) {
        $scan.next = [int][Math]::Floor(($scan.low + $scan.high) / 2)
      } else {
        $scan.next = $scan.low
        $scan.low = -1
      }
      continue
    }
    foreach ($server in $batch.data) {
      if (!(Test-DirectoryServerId $server.id) -or $scan.seen.ContainsKey($server.id)) { continue }
      if ($LimitLatency -and $server.region -notin $EligibleRegions) { continue }
      if ($region -and $server.region -ne $region) { continue }
      if (!$region -and $server.region -in $RegionsFirst) { continue }
      if ($Bands.Count -and (Get-ServerPopulation $server) -notin $Bands) { continue }
      $scan.seen[$server.id] = $true
      $scan.rows.Add($server)
    }
    if ($hasEmpty -and 'none' -notin $Bands) {
      $scan.last = $scan.next
    }
    $scan.next++
    if ($scan.next -gt $scan.last) {
      $scan.group++
      $scan.next = $scan.last = 1
      $scan.low = $scan.high = 0
    }
  }
  $complete = $scan.group -ge $scan.groups.Count
  if (!$complete -and ($CountMatches -or $scan.rows.Count -lt $wanted)) { return @{ pending = $true } }
  $pages = if ($complete) { [int][Math]::Ceiling($scan.rows.Count / 24.0) } else { $null }
  if ($complete) { $Page = [Math]::Min($Page,[Math]::Max(1,$pages)) }
  @{ data = @($scan.rows | Select-Object -Skip (($Page - 1)*24) -First 24)
     meta = @{ totalServers = $scan.rows.Count; totalPages = $pages; currentPage = $Page }; dataset = $scan.dataset }
}
function Get-Browse($Query) {
  $page = Get-DirectoryPage $Query
  $sort = [string]$Query['sort']
  $sortLatency = $sort -eq 'ping'
  if ($sort -notin 'players','name','newest','lastSeen') { $sort = 'players' }
  $bands = @(([string]$Query['population'] -split ',') | Where-Object { $_ -in 'none','low','medium','high','full' } | Sort-Object -Unique)
  $resource = "servers?sort=$sort"
  $online = [string]$Query['online']
  if ($bands.Count -and $online -eq 'false') { return @{ servers = @(); total = 0; pages = 0; page = 1 } }
  if ($online -eq 'false') { $resource += '&includeOffline=true&online=false' }
  elseif ($online -eq 'all' -and !$bands.Count) { $resource += '&includeOffline=true' }
  else { $resource += '&includeOffline=false&online=true' }
  $search = ([string]$Query['q']).Trim()
  if ($search) { $resource += "&search=$([uri]::EscapeDataString($search.Substring(0, [Math]::Min($search.Length, 120))))" }
  $region = [string]$Query['region']
  if ($region -notmatch '^[a-z0-9_-]{1,32}$') { $region = '' }
  if ($region) { $resource += "&region=$region" }
  $platform = [string]$Query['platform']
  if ($platform -in 'pc','xbox','psn') { $resource += "&platform=$platform" }
  foreach ($filter in 'official','hasMods','battleye','locked') {
    if ($Query[$filter] -in 'true','false') { $resource += "&$filter=$($Query[$filter].ToLowerInvariant())" }
  }
  $ceiling = 0
  $limitLatency = [int]::TryParse($Query['maxPing'], [ref]$ceiling) -and $ceiling -in 50,100,150,200
  $measurements = $script:regionLatency.response.regions
  $latencyUnavailable = $limitLatency -and !$measurements.Count
  if ($latencyUnavailable) { $limitLatency = $false }
  $eligible = @(if ($limitLatency) {
    $measurements.Keys | Where-Object { $measurements[$_] -le $ceiling } | Sort-Object
  })
  if ($limitLatency -and (!$eligible.Count -or ($region -and $region -notin $eligible))) {
    return @{ servers = @(); total = 0; pages = 0; page = 1 }
  }
  $regionsFirst = @(if ($sortLatency -and !$region -and $measurements) {
    $measurements.GetEnumerator() | Where-Object { !$limitLatency -or $_.Key -in $eligible } |
      Sort-Object Value, Key | ForEach-Object { $_.Key }
  })
  $refresh = $Query['refresh'] -eq '1'
  $countMatches = $bands.Count -gt 0 -and $Query['countMatches'] -eq '1'
  if ($bands.Count -or $regionsFirst.Count -or ($limitLatency -and !$region)) {
    $r = Get-FilteredServerPage $resource $bands $page $regionsFirst $eligible -LimitLatency:$limitLatency -Refresh:$refresh `
      -CountMatches:$countMatches
    if ($r.pending) { return $r }
    if ($countMatches) { return @{ total = $r.meta.totalServers; pages = $r.meta.totalPages; page = $r.meta.currentPage } }
  } else {
    $r = Get-DirectoryResponse "$resource&perPage=24&page=$page" -Refresh:$refresh
  }
  $rows = @(foreach ($server in $r.data) {
    if (!(Test-DirectoryServerId $server.id)) { continue }
    $script:browserServers[$server.id] = [DateTime]::UtcNow.AddMinutes(30)
    Get-ServerPreview $server
  })
  if ($script:browserServers.Count -gt 750) {
    $recent = @($script:browserServers.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 500)
    $script:browserServers = @{}
    foreach ($server in $recent) { $script:browserServers[$server.Key] = $server.Value }
  }
  @{ servers = $rows; total = [int]$r.meta.totalServers; pages = $r.meta.totalPages; latencyUnavailable = $latencyUnavailable
     page = if ($r.meta.currentPage) { [int]$r.meta.currentPage } else { $page }
     dataset = $r.dataset | Select-Object warming, stale, lastCollectionAt, snapshotAgeSeconds }
}
function Get-Detail([string]$Id, [switch]$AllowEmpty, [switch]$Refresh) {
  if (!(Test-DirectoryServerId $Id)) { throw 'Invalid server ID.' }
  $server = (Get-DirectoryResponse "servers/$Id" -Refresh:$Refresh).server
  if ($server.id -ne $Id) { throw 'This server is unavailable.' }
  if (!$AllowEmpty -and !($server.mods | Select-Object -First 1)) { throw 'This server has no public mod list.' }
  $server
}
function Get-ServerHistory([string]$Id, [string]$Range) {
  if (!(Test-DirectoryServerId $Id)) { throw 'Invalid server ID.' }
  if ($Range -notin '6h','24h','7d','30d') { $Range = '24h' }
  $r = Get-DirectoryResponse "servers/$Id/history?range=$Range" 90
  @{ points = @($r.points | Where-Object { $_.t -and $null -ne $_.avg } | Select-Object t, avg, min, max, cap) }
}
function Measure-ServerRegions {
  $now = [DateTime]::UtcNow
  if ($script:regionLatency -and $script:regionLatency.expires -gt $now) { return $script:regionLatency.response }
  if (!$script:regionProbes) {
    # Only the directory's regional ping sites are probed.
    $sites = @{
      frankfurt = 'de'; london = 'ukln'; los_angeles = 'usla'; miami = 'usmi'
      new_york = 'usny'; singapore = 'sg'; sydney = 'ausy'; tokyo = 'jpto'
    }
    $script:regionProbes = @{ pending = @{}; timer = [Diagnostics.Stopwatch]::StartNew() }
    foreach ($site in $sites.GetEnumerator()) {
      $probe = [Net.NetworkInformation.Ping]::new()
      try {
        $script:regionProbes.pending[$site.Key] = $probe.SendPingAsync("ping-location-$($site.Value).nitrado.net", 1400)
      } catch {
        Write-Host "Ping could not start for $($site.Key): $($_.Exception.Message)"
      } finally {
        # Ping completes its outstanding call before releasing its resources.
        $probe.Dispose()
      }
    }
  }
  $pending = $script:regionProbes.pending
  if ($script:regionProbes.timer.ElapsedMilliseconds -lt 2300 -and
      ($pending.Values | Where-Object { !$_.IsCompleted } | Select-Object -First 1)) {
    return @{ pending = $true }
  }
  $results = @{}
  try {
    foreach ($entry in $pending.GetEnumerator()) {
      $task = $entry.Value
      if ($task.Status -eq 'RanToCompletion' -and $task.Result.Status -eq 'Success') {
        $results[$entry.Key] = [long]$task.Result.RoundtripTime
      }
    }
  } finally {
    $script:regionProbes = $null
  }
  $response = @{ regions = $results }
  $script:regionLatency = @{ expires = $now.AddSeconds(45); response = $response }
  $response
}
function Get-ServerCollection {
  $saved = Read-Json $ServerCollectionFile $null
  @{ favorites = @($saved.favorites | Where-Object { Test-DirectoryServerId $_.id })
     recent = @($saved.recent | Where-Object { Test-DirectoryServerId $_.id }) }
}
function Save-ServerCollectionEntry($Entry, [string]$Id, [switch]$Recent) {
  $lock = Lock-WorkshopState $Data
  try {
    $saved = Get-ServerCollection
    $key = if ($Recent) { 'recent' } else { 'favorites' }
    $rows = @($saved[$key] | Where-Object id -ne $Id)
    if ($Entry) { $rows = @($Entry) + $rows }
    if ($Recent) { $rows = @($rows | Select-Object -First 25) }
    $saved[$key] = $rows
    Save-Json $saved $ServerCollectionFile
    $saved
  } finally { Unlock-WorkshopState $lock }
}
function Get-LibraryJoin([string]$Id, [switch]$Browser, [switch]$Local) {
  $collection = Get-ServerCollection
  if (!(Test-DirectoryServerId $Id) -or
      ($Id -notin $serverList.id -and $Id -notin $collection.favorites.id -and $Id -notin $collection.recent.id -and
       (!$Browser -or $script:browserServers[$Id] -lt [DateTime]::UtcNow))) {
    throw 'This server is not in your Library.'
  }
  $server = (Invoke-WorkshopApi "$ApiBase/servers/$Id" -Headers $ApiH -TimeoutSec 10).server
  if ($server.id -ne $Id -or !$server.online -or $server.joinable -eq $false -or (!$Local -and !$server.joinable)) {
    throw 'This server is unavailable. Try again later.'
  }
  if ($Local) {
    $code = [string]$server.directJoinCode
    $ip = $null
    $port = 0
    $address = if ([Net.IPAddress]::TryParse([string]$server.host, [ref]$ip) -and
        $ip.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork -and
        [int]::TryParse([string]$server.port, [ref]$port) -and $port -ge 1 -and $port -le 65535) {
      $ip.ToString()
    } else { '' }
    return @{ server = Get-ServerPreview $server; directJoin = @{
      name = [string]$server.name; code = if ($code -cmatch '\A[0-9]{10}\z') { $code } else { '' }
      address = $address; port = if ($address) { [string]$port } else { '' }
    } }
  }
  $url = [string]$server.joinUrl
  if ($url -cnotmatch '^steam://run/1874880//([A-Za-z0-9_-]{16,2048})={0,2}/$') {
    throw 'The server directory did not provide a valid Steam invite.'
  }
  $tokenText = $Matches[1].Replace('-', '+').Replace('_', '/')
  $padded = $tokenText.PadRight([int](4 * [Math]::Ceiling($tokenText.Length / 4.0)), '=')
  try { $invite = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($padded)) | ConvertFrom-Json }
  catch { throw 'The Steam invite could not be read.' }
  if ($invite.id -ne $Id -or $invite.inviteToken -isnot [string]) { throw 'The Steam invite does not match this server.' }
  @{ url = $url; server = Get-ServerPreview $server }
}
function Invoke-AddServer([string]$Id) {
  # Append missing server mods with their Workshop sizes.
  $s = Get-Detail $Id -AllowEmpty
  if ($s.passwordProtected) { throw 'This server is password protected and its mod list is private.' }
  if (!($s.mods | Select-Object -First 1) -and (!$s.online -or $null -eq $s.modCount -or $s.modCount -ne 0)) {
    throw 'This server has no public mod list.'
  }
  $name = ([string]$s.name -split '\|')[0].Trim()
  if ($name.Length -gt 60) { $name = $name.Substring(0, 60).Trim() }
  $script:haveAt = $script:dirCacheAt = (Get-Date).AddMinutes(-10)
  $want = @($s.mods | ForEach-Object {
    $mid = Test-ModId $_.id
    if ($mid -in $script:builtInAddonIds) { return }
    if (-not $mid) { Write-Host "ignoring a mod with an invalid id from the API: $($_.id)" -ForegroundColor Yellow; return }
    [PSCustomObject]@{ id = $mid; name = $_.name; version = [string]$_.version; size = [double]$_.size; sizeKnown = [bool]$_.sizeKnown }
  })
  $new = @(Get-ServerModsToQueue $want)

  $server = [PSCustomObject]@{
    id = $Id; name = $s.name; mods = @($want | ForEach-Object {
      [PSCustomObject]@{ id = $_.id; name = $_.name; version = $_.version; e = [double]$_.size } }) }
  $mutex = Lock-WorkshopState $Data
  try {
    $current = @(Read-TrackedServers)
    $previous = $current | Where-Object id -eq $Id | Select-Object -First 1
    if ($previous.modListLocked -eq $true) { return 'This server mod list is locked. Use Queue first in Library to queue the saved list.' }
    Save-TrackedServers (@($current | Where-Object id -ne $Id) + $server)
  } finally { Unlock-WorkshopState $mutex }
  if ($new.Count) {
    $queueChange = Add-QueuedMods @($new | ForEach-Object { ConvertTo-ServerQueueMod $_ })
    Merge-NewWorkshopSizes $new
    if ($queueChange.count) { return "Queued $($queueChange.count) mods for '$name'$($queueChange.note)." }
  }
  "'$name' is in the list - all $(@($want).Count) mods are on disk or queued, nothing to download"
}
function Merge-ServerMods($sv, $mods, $sz) {
  # Validate and apply the refreshed server lists and sizes on the request thread.
  $mods = @(foreach ($m in $mods) {
    $mid = Test-ModId $m.id
    if ($mid -in $script:builtInAddonIds) { continue }
    if (-not $mid) { Write-Host "refresh: ignoring a mod with an invalid id: $($m.id)" -ForegroundColor Yellow; continue }
    [PSCustomObject]@{ id = $mid; name = $m.name; version = [string]$m.version; size = [double]$m.size; sizeKnown = [bool]$m.sizeKnown }
  })
  foreach ($m in $mods) {
    $known = $sizeMap[$m.id]
    if ($known -and !$known.name -and $m.name) {
      Set-WorkshopSize $sz $m.id $m.name $known.bytes $known.exact
    } elseif (!$known -and $m.sizeKnown -and $m.size) {
      Set-WorkshopSize $sz $m.id $m.name $m.size $true
    }
  }
  $oldIds = @($sv.mods | ForEach-Object { $_.id })
  $sv.mods = @($mods | ForEach-Object {
    $sm = $sizeMap[$_.id]
    [PSCustomObject]@{ id = $_.id; name = $_.name; version = $_.version; e = $(if ($sm) { [double]$sm.bytes } else { [double]0 }) }
  })
  $newIds = @($sv.mods | ForEach-Object { $_.id })
  $addN = @($newIds | Where-Object { $oldIds -notcontains $_ }).Count
  $remN = @($oldIds | Where-Object { $newIds -notcontains $_ }).Count
  if ($oldIds.Count -and ($addN + $remN)) {
    $sv | Add-Member -NotePropertyName changed -NotePropertyValue ([PSCustomObject]@{ added = $addN; removed = $remN; at = (Get-Date -f 'yyyy-MM-dd HH:mm') }) -Force
  } elseif ($oldIds.Count) {
    $sv | Add-Member -NotePropertyName changed -NotePropertyValue $null -Force
  }
}
function Start-RefreshJob([string[]]$Ids) {
  # Fetch server lists and sizes in one background job at a time. Apply the result on the request thread.
  $lockedIds = @(Read-TrackedServers | Where-Object { $_.modListLocked -eq $true } | ForEach-Object { $_.id })
  $ids = @($Ids | Where-Object { $_ -and $_ -notin $lockedIds })
  if (-not $ids.Count) { return @{ job = $null; msg = 'No unlocked server lists to refresh.' } }
  if ($script:refreshJob) {
    if (!($ids | Where-Object { $_ -notin $script:refreshJob.ids } | Select-Object -First 1)) {
      return @{ job = $script:refreshJob.id; msg = "Servers are already refreshing." }
    }
    $previous = Complete-RefreshJob $script:refreshJob.id
    if ($previous.state -eq 'running') { throw 'Another server refresh is running. Try again when it finishes.' }
  }
  $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
  $out = Join-Path $Data "job-$id.json"
  $known = @($sizeMap.Keys)
  $queueRevision = [string](Get-QueueRevision)
  $job = Start-Job -ArgumentList $id, $ids, $out, $ApiBase, $known, $UserAgent, (Join-Path $PSScriptRoot 'workshop-api.ps1') -ScriptBlock {
    param($jobId, $serverIds, $out, $base, $known, $ua, $stateScript)
    . $stateScript
    $h = @{ 'User-Agent' = $ua }
    $servers = @()
    $need = @{}
    foreach ($sid in $serverIds) {
      try {
        $d = Invoke-WorkshopApi -Uri "$base/servers/$sid" -Headers $h -TimeoutSec 30
        if ($d.server.id -ne $sid -or $d.server.passwordProtected -or
          (!$d.server.mods -and (!$d.server.online -or $null -eq $d.server.modCount -or $d.server.modCount -ne 0))) {
          throw 'No public mod list.'
        }
        $mods = @()
        foreach ($m in @($d.server.mods)) {
          if ($m.id -notmatch '^[a-fA-F0-9]{16}$') { continue }
          $mods += [PSCustomObject]@{ id = $m.id; name = $m.name; version = [string]$m.version; size = [double]$m.size; sizeKnown = [bool]$m.sizeKnown }
          if ($known -notcontains $m.id -and -not ($m.sizeKnown -and $m.size)) { $need[$m.id] = $true }
        }
        $servers += [PSCustomObject]@{ id = $sid; name = $d.server.name; mods = $mods }
      } catch {
        $servers += [PSCustomObject]@{ id = $sid; name = ''; error = $_.Exception.Message; mods = @() }
      }
    }
    $sizes = @{}
    if ($need.Count) {
      try {
        $body = @{ mode = 'replace'; desired = @($need.Keys | ForEach-Object { @{ id = $_ } }) } | ConvertTo-Json -Depth 5
        $plan = Invoke-WorkshopApi -Uri "$base/tools/storage-plan" -Method Post -Body $body -Headers $h -ContentType 'application/json' -TimeoutSec 120
        foreach ($x in $plan.data.downloads) { $sizes[$x.id] = @{ bytes = [double]$x.bytes; exact = [bool]$x.exact } }
      } catch { }
    }
    @{ servers = $servers; sizes = $sizes } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $out -Encoding UTF8
  }
  $script:refreshJob = @{ id = $id; ids = $ids; out = $out; job = $job; queueRevision = $queueRevision }
  @{ job = $id; msg = "Refreshing $($ids.Count) servers." }
}
function Save-RefreshState($Payload) {
  $mutex = Lock-WorkshopState $Data
  try {
    $document = Read-WorkshopSizes
    Set-WorkshopSizeCache $document
    foreach ($entry in $Payload.sizes.PSObject.Properties) {
      $modId = Test-ModId $entry.Name
      if (!$modId) { Write-Host "refresh: ignoring a size entry with an invalid id: $($entry.Name)" -ForegroundColor Yellow; continue }
      $existing = $sizeMap[$modId]
      if (!$existing.exact -or $entry.Value.exact) {
        Set-WorkshopSize $document $modId $existing.name $entry.Value.bytes $entry.Value.exact
      }
    }
    $servers = @(Read-TrackedServers)
    $ok = 0
    $changed = 0
    $want = [ordered]@{}
    foreach ($incoming in $Payload.servers) {
      $server = $servers | Where-Object id -eq $incoming.id | Select-Object -First 1
      if (!$server -or $incoming.error -or $server.modListLocked -eq $true) { continue }
      if ($incoming.name) { $server.name = $incoming.name }
      $previous = @{}
      foreach ($mod in $server.mods) { $previous[$mod.id] = $true }
      Merge-ServerMods $server @($incoming.mods) $document
      foreach ($mod in $server.mods) {
        if (!$previous.ContainsKey($mod.id)) { $want[$mod.id] = $mod }
      }
      if ($server.changed) { $changed++ }
      $ok++
    }
    Save-WorkshopSizes $document
    Save-TrackedServers $servers
    @{ ok = $ok; changed = $changed; want = $want }
  } finally { Unlock-WorkshopState $mutex }
}
function Complete-RefreshJob([string]$Id) {
  # Called by /job. Returns { state = running|done|failed }; applies the result
  # exactly once, on the request thread, then cleans the job up.
  if ($Id -and $script:lastRefreshResult.id -eq $Id) { return $script:lastRefreshResult }
  $rj = $script:refreshJob
  if (-not $rj) { return @{ state = 'failed'; error = 'no refresh job is running' } }
  if ($Id -and $Id -ne $rj.id) { return @{ state = 'failed'; error = "unknown job $Id" } }
  $state = [string]$rj.job.State
  if ($state -eq 'Running' -or $state -eq 'NotStarted') { return @{ state = 'running'; id = $rj.id } }

  $err = ''
  if ($state -eq 'Failed') { $err = [string]$rj.job.ChildJobs[0].JobStateInfo.Reason.Message }
  $payload = $null
  if (-not $err) {
    if (Test-Path $rj.out) {
      try { $payload = Get-Content -LiteralPath $rj.out -Raw -Encoding UTF8 | ConvertFrom-Json }
      catch { $err = "unreadable refresh result: $($_.Exception.Message)" }
    } else { $err = 'the refresh produced no result' }
  }

  $result = $null
  try {
    if ($err) {
      $result = @{ state = 'failed'; error = $err }
    } else {
      $script:directoryCache.Clear()
      $script:dirCacheAt = (Get-Date).AddMinutes(-10)
      $script:clCacheAt = (Get-Date).AddMinutes(-10)
      $saved = Save-RefreshState $payload
      $q = Add-MissingToQueue $saved.want -QueueRevision $rj.queueRevision
      $summary = "Refreshed $($saved.ok) of $(@($payload.servers).Count) servers."
      if ($q.count) { $summary += " Queued $($q.count) mods$($q.note)." }
      if ($q.queueChanged) { $summary += ' Skipped automatic queueing because the queue changed during refresh.' }
      if ($saved.changed) { $summary += " $($saved.changed) mod lists changed." }
      $result = @{ state = 'done'; msg = $summary }
    }
  } catch {
    $result = @{ state = 'failed'; error = $_.Exception.Message }
  } finally {
    Remove-Job $rj.job -Force -ErrorAction SilentlyContinue
    Remove-Item $rj.out -Force -ErrorAction SilentlyContinue
    $script:refreshJob = $null
  }
  $result.id = $rj.id
  $script:lastRefreshResult = $result
  $result
}
function Add-MissingToQueue($want, [string]$QueueRevision) {
  $new = @(Get-ServerModsToQueue $want.Values |
    ForEach-Object { ConvertTo-ServerQueueMod $_ })
  if (!$new.Count) { return @{ count = 0; note = '' } }
  $PSBoundParameters.Remove('want') | Out-Null
  Add-QueuedMods $new @PSBoundParameters
}
function Invoke-RemoveServer([string]$Id) {
  $mutex = Lock-WorkshopState $Data
  try {
    $current = @(Read-TrackedServers)
    $server = $current | Where-Object id -eq $Id | Select-Object -First 1
    if (!$server) { throw 'server is not in the list' }
    if ($server.modListLocked -eq $true) { throw 'Unlock this server mod list before removing it.' }
    Save-TrackedServers @($current | Where-Object id -ne $Id)
    "Removed '$($server.name)' from tracked servers."
  } finally { Unlock-WorkshopState $mutex }
}
function Invoke-RemoveQueuedMod([string]$Id) {
  $Id = Test-ModId $Id
  if (!$Id) { throw 'Invalid mod ID.' }
  $ctl = Lock-Engine
  if (!$ctl) { throw 'another start/stop is in progress - the queue was not changed' }
  try {
    $mod = (Get-Cfg).game.mods | Where-Object modId -eq $Id | Select-Object -First 1
    if (!$mod) { return 'mod is no longer queued' }
    $engine = Get-DS -Fresh
    if ($null -eq $engine) { throw 'cannot read the process list right now - the queue was not changed' }
    $restart = @($engine).Count -gt 0
    if ($restart) { Stop-DS | Out-Null }
    Update-Cfg {
      param($cfg)
      $cfg.game.mods = @($cfg.game.mods | Where-Object modId -ne $Id)
      if ($cfg.rfmmPriority) { $cfg.rfmmPriority = @($cfg.rfmmPriority | Where-Object { $_ -ne $Id }) }
    } $Cfg | Out-Null
    Reset-QueueRevision
    $message = "removed '$($mod.name)' from the queue"
    if ($restart -and @((Get-Cfg).game.mods).Count) { $message += " ($(Start-DS))" }
    $message
  } finally { Unlock-Engine $ctl }
}
function Invoke-ClearQueue {
  $ctl = Lock-Engine
  if (!$ctl) { throw 'another start/stop is in progress - the queue was not changed' }
  try {
    Stop-DS | Out-Null
    $n = Update-Cfg {
      param($cfg)
      @($cfg.game.mods).Count
      $cfg.game.mods = @()
      $cfg.PSObject.Properties.Remove('rfmmPriority')
    } $Cfg
    Reset-QueueRevision
    "queue cleared ($n mods removed)"
  } finally { Unlock-Engine $ctl }
}
function Set-ServerModListLock([string]$Id, [bool]$Locked) {
  $mutex = Lock-WorkshopState $Data
  try {
    $servers = @(Read-TrackedServers)
    $server = $servers | Where-Object id -eq $Id | Select-Object -First 1
    if (!$server) { throw 'Server is not in the list.' }
    $server | Add-Member -NotePropertyName modListLocked -NotePropertyValue $Locked -Force
    Save-TrackedServers $servers
    if ($Locked) { 'Server mod list locked.' } else { 'Server mod list unlocked.' }
  } finally { Unlock-WorkshopState $mutex }
}

function Set-IndividualModLock([string]$Id, [bool]$Locked) {
  $Id = Test-ModId $Id
  if (!$Id) { throw 'Invalid mod ID.' }
  $mutex = Lock-WorkshopState $Data
  try {
    $ids = @(Get-IndividualModLocks | Where-Object { $_ -ne $Id })
    if ($Locked) { $ids += $Id }
    Save-Json @{ ids = $ids } (Join-Path $Data 'mod-locks.json')
    if ($Locked) { 'Mod locked.' } else { 'Individual lock removed.' }
  } finally { Unlock-WorkshopState $mutex }
}

function Remove-UnprotectedMods([string]$ServerId, [switch]$All, [switch]$Preview, [string]$Key) {
  $ctl = Lock-Engine
  if (!$ctl) { throw 'The downloader is busy. Try again.' }
  try {
    $mutex = Lock-WorkshopState $Data
    try {
      $servers = @(Read-TrackedServers)
      $serverIds = @{}
      if (!$All) {
        $server = $servers | Where-Object id -eq $ServerId | Select-Object -First 1
        if (!$ServerId -or !$server) { throw 'Server is not in the list.' }
        if ($server.modListLocked -eq $true) { throw 'Unlock this server mod list before deleting it.' }
        foreach ($id in $server.mods.id) {
          $id = Test-ModId $id
          if ($id) { $serverIds[$id] = $true }
        }
      }
      Assert-ReforgerClientClosed
      if (Get-EngineProcesses) { throw 'Pause downloads and close any dedicated server before deleting mods.' }
      $protected = (Get-ModProtection $servers).all
      $kept = @{}
      $remove = {
        param([string]$Id)
        if (!$Id -or (!$All -and !$serverIds.ContainsKey($Id))) { return $false }
        if ($protected.ContainsKey($Id)) { $kept[$Id] = $true; return $false }
        $true
      }

      # Validate the entire deletion plan before changing the queue or touching files.
      Assert-PhysicalAddonsPath $Addons
      $folders = @(foreach ($folder in (Get-AddonDirectories $Addons)) {
        $id = if ($folder.Name -match '(?:^|_)([0-9a-f]{16})$') { $Matches[1] }
          elseif (!($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) { (Get-PresetAddon $folder).id }
        if (!(& $remove $id)) { continue }
        if (!(Test-PartialDeleteTree $folder)) { throw 'An addon folder contains a link. No mods were deleted.' }
        $folder
      })
      $config = Get-Cfg
      $targets = @($config.game.mods | Where-Object { & $remove (Test-ModId $_.modId) } | Select-Object modId,name)
      $priority = @($config.rfmmPriority | Where-Object { & $remove (Test-ModId $_) })
      $plan = [ordered]@{
        path = $Addons; server = $(if (!$All) { $server.name }); folders = @($folders | Sort-Object Name | ForEach-Object Name)
        queue = $targets; priority = $priority; protectedCount = $kept.Count
      }
      $planKey = Get-PlanKey $(if ($All) { 'all' } else { $ServerId }) $plan
      if ($Preview) { $plan.key = $planKey; return $plan }
      if ($Key -cne $planKey) { throw 'The cleanup list changed. Review it again before deleting mods.' }
      if ($All -and !$folders.Count -and !$targets.Count -and !$priority.Count) { return 'No unprotected mods to delete.' }
      $queued = Update-Cfg {
        param($cfg)
        $before = @($cfg.game.mods).Count
        $cfg.game.mods = @($cfg.game.mods | Where-Object { !(& $remove (Test-ModId $_.modId)) })
        if ($cfg.rfmmPriority) { $cfg.rfmmPriority = @($cfg.rfmmPriority | Where-Object { !(& $remove (Test-ModId $_)) }) }
        $before - $cfg.game.mods.Count
      } $Cfg
      Reset-QueueRevision
      $removed = 0
      try {
        foreach ($folder in $folders) {
          Assert-PhysicalAddonsPath $Addons
          if (!(Test-PartialDeleteTree ([IO.DirectoryInfo]::new($folder.FullName)))) { throw 'An addon folder changed during deletion.' }
          Remove-Item -LiteralPath $folder.FullName -Recurse -Force -ErrorAction Stop
          $removed++
        }
      } catch {
        throw "Removed $removed addon folders and $queued queue entries before deletion stopped. $($_.Exception.Message)"
      } finally {
        $script:dirCacheAt = $script:haveAt = $script:clCacheAt = $script:clBytesAt = [datetime]::MinValue
        $script:exactCache = @{}
        Remove-Item -LiteralPath (Join-Path $Data 'verify.json') -Force -ErrorAction SilentlyContinue
      }
      if (!$All) { Save-TrackedServers @($servers | Where-Object id -ne $ServerId) }
      $folderLabel = if ($removed -eq 1) { 'addon folder' } else { 'addon folders' }
      $queueLabel = if ($queued -eq 1) { 'queue entry' } else { 'queue entries' }
      $protectedLabel = if ($kept.Count -eq 1) { 'protected mod' } else { 'protected mods' }
      $summary = "Removed $removed $folderLabel and $queued $queueLabel. Kept $($kept.Count) $protectedLabel."
      if ($All) { return $summary }
      "Deleted the server mod list. $summary"
    } finally { Unlock-WorkshopState $mutex }
  } finally { Unlock-Engine $ctl }
}

function Invoke-CancelDownloads {
  $ctl = Lock-Engine
  if (!$ctl) { throw 'The downloader is busy. Try cancelling again.' }
  $mutex = $null
  try {
    $mutex = Lock-WorkshopState $Data
    $tracked = @{}
    $preservePackages = @{}
    $queuedVersions = @{}
    foreach ($id in $sizeMap.Keys) { $tracked[$id] = $true }
    foreach ($mod in (Get-Cfg).game.mods) {
      $id = Test-ModId $mod.modId
      if (!$id) { continue }
      $tracked[$id] = $true
      if ($mod.version) { $queuedVersions[$id] = $mod.version }
    }
    $updates = Read-Json (Join-Path $Data 'mod-update-batch.json') $null
    foreach ($update in $updates.updates) {
      $id = Test-ModId $update.modId
      if ($id) { $tracked[$id] = $true; $preservePackages[$id] = $true }
    }

    # The game and the downloader may share the same addons directory.
    $game = Get-Process -Name 'ArmaReforger*' -ErrorAction SilentlyContinue |
      Where-Object { $_.ProcessName -notlike 'ArmaReforgerSer*' }
    if ($game) { throw 'Close Arma Reforger before deleting partial downloads.' }
    Stop-DS | Out-Null
    if (Get-EngineProcesses) { throw 'Close the other dedicated server before deleting partial downloads.' }
    $protected = (Get-ModProtection @(Read-TrackedServers)).all

    Update-Cfg {
      param($cfg)
      $cfg.game.mods = @()
      $cfg.PSObject.Properties.Remove('rfmmPriority')
    } $Cfg | Out-Null
    Reset-QueueRevision
    Remove-Item -LiteralPath (Join-Path $Data 'verify.json') -Force -ErrorAction SilentlyContinue
    $root = Get-Item -LiteralPath $Addons -Force -ErrorAction SilentlyContinue
    if (!$root) { return 'Downloads cancelled.' }
    if ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) {
      $client = Get-ClientAddons $DsProfile
      $target = $root.Target | Select-Object -First 1
      if (!$target -or ![IO.Path]::IsPathRooted($target) -or
          [IO.Path]::GetFullPath($target) -ne [IO.Path]::GetFullPath($client)) {
        return 'Downloads cancelled. Partial files stayed on disk because the addons folder is linked elsewhere.'
      }
      $root = Get-Item -LiteralPath $target -Force -ErrorAction Stop
      if ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        return 'Downloads cancelled. Partial files stayed on disk because the addons folder is linked elsewhere.'
      }
    }
    try { Assert-PhysicalAddonsPath $root.FullName }
    catch { return 'Downloads cancelled. Partial files stayed on disk because the addons path is unavailable or linked.' }
    $removed = 0
    $failed = 0
    $script:exactCache = @{}
    foreach ($folder in Get-ChildItem -LiteralPath $root.FullName -Directory -Force) {
      if ($folder.Name -notmatch '(?:^|_)([a-fA-F0-9]{16})$') { continue }
      $id = $Matches[1]
      if ($protected.ContainsKey($id) -or !$tracked.ContainsKey($id) -or $folder.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
      try { if (Test-LocalAddon $folder) { continue } }
      catch { $failed++; continue }
      $keepPackage = $preservePackages.ContainsKey($id) -or (Test-AddonComplete $folder.FullName -Fresh)
      $metadata = Join-Path $folder.FullName 'meta'
      if (!$keepPackage -and (Test-Path -LiteralPath $metadata)) {
        try {
          $previous = Get-Content -LiteralPath $metadata -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
          $keepPackage = !$previous.meta -or @($previous.meta.versions).Count -gt 1
          # Old queues may have started a patch against an existing package.
          if (!$keepPackage -and $queuedVersions.ContainsKey($id)) {
            $installedVersion = Get-InstalledVersion $folder.FullName
            $keepPackage = [bool]($installedVersion -and $installedVersion -ne $queuedVersions[$id])
          }
        } catch { $keepPackage = $true }
      }
      $candidate = if ($keepPackage) { Get-Item -LiteralPath (Join-Path $folder.FullName 'temp') -Force -ErrorAction SilentlyContinue } else { $folder }
      if ($candidate -isnot [IO.DirectoryInfo]) { continue }
      try {
        Assert-PhysicalAddonsPath $root.FullName
        if (($candidate.Parent.FullName -ne $root.FullName -and $candidate.Parent.FullName -ne $folder.FullName) -or
            !(Test-PartialDeleteTree $candidate)) { throw 'The partial download contains a link.' }
        Remove-Item -LiteralPath $candidate.FullName -Recurse -Force -ErrorAction Stop
        $removed++
      } catch { $failed++ }
    }
    $script:dirCacheAt = (Get-Date).AddMinutes(-10)
    $script:haveAt = (Get-Date).AddMinutes(-10)
    $script:clCacheAt = (Get-Date).AddMinutes(-10)
    $script:clBytesAt = (Get-Date).AddMinutes(-10)
    $message = if ($removed) { "Downloads cancelled. Removed $removed partial downloads." } else { 'Downloads cancelled.' }
    if ($failed) { $message += " Couldn't remove $failed partial downloads." }
    $message
  } finally {
    if ($mutex) { Unlock-WorkshopState $mutex }
    Unlock-Engine $ctl
  }
}
function Invoke-ResumeAll {
  $want = [ordered]@{}
  foreach ($sv in $serverList) { foreach ($m in $sv.mods) { $want[$m.id] = $m } }
  $result = Add-MissingToQueue $want
  "Queued $($result.count) more missing server mods$($result.note)."
}
