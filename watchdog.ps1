# Restart the download engine when it stalls and track repeated Workshop refusals.
# The dashboard starts one watchdog per installation.
$ErrorActionPreference = 'Continue'
$Root = if ($env:RFMM_HOME) { $env:RFMM_HOME } else { $PSScriptRoot }
$Data = if ($env:RFMM_DATA) { $env:RFMM_DATA } else { Join-Path $PSScriptRoot 'data' }
. (Join-Path $PSScriptRoot 'state.ps1')
$Cfg = Join-Path $Data 'batch1-serverconfig.json'
$Exe = Get-EngineExecutable $Root
$DsProfile = Join-Path $Root 'serverprofile'
$Addons = Get-ClientAddons $DsProfile
$LogFile = Join-Path $Data 'watchdog.log'
$PauseFlag = Join-Path $Data 'paused.flag'
$SkipFile = Join-Path $Data 'skipped.json'

function Write-Wd([string]$t) { try { Add-Content -LiteralPath $LogFile -Encoding UTF8 -Value "[$(Get-Date -f 'yyyy-MM-dd HH:mm:ss')] $t" } catch { } }
function Get-LatestLog {
  Get-ChildItem -LiteralPath (Join-Path $DsProfile 'logs') -Recurse -Filter console.log -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
}

function Start-EngineLocked {
  # Acquire the engine lock and check ownership again before restarting.
  $ctl = Lock-Engine
  if (-not $ctl) { return $false }
  try {
    if ((Test-Path -LiteralPath $PauseFlag) -or !((Get-Queued $Cfg).Count)) { return $false }
    $cur = Get-OwnEngine $Cfg
    if ($null -eq $cur) { return $false }   # cannot ask: do not risk a second engine
    if ($cur -or (Get-EngineProcesses)) { return $false }
    Start-DownloadEngine
    return $true
  } finally { Unlock-Engine $ctl }
}

function Stop-OwnerlessDownloads {
  $ctl = Lock-Engine
  if (!$ctl) { return $false }
  try {
    $marker = Read-Json (Join-Path $Data 'desktop-owner.json') $null
    if ($marker -and $marker.token -ne $env:RFMM_DESKTOP_OWNER_TOKEN) { return $true }
    New-Item -ItemType File -Force (Join-Path $Data 'paused.flag') | Out-Null
    $engine = Get-OwnEngine $Cfg
    if ($null -eq $engine) { return $false }
    foreach ($process in $engine) {
      Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
    }
    $remaining = Get-OwnEngine $Cfg
    if ($null -eq $remaining -or @($remaining).Count) { return $false }
    Write-Wd 'desktop closed - download engine stopped; queue kept'
    return $true
  } finally { Unlock-Engine $ctl }
}

$owner = if ($env:RFMM_DESKTOP_OWNER_PID) {
  Get-Process -Id $env:RFMM_DESKTOP_OWNER_PID -ErrorAction SilentlyContinue
}
$mutexName = 'ReforgerDownloaderWatchdog'
if ($env:RFMM_DESKTOP_OWNER_TOKEN) {
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $path = [IO.Path]::GetFullPath($Cfg)
    if (!$IsLinux) { $path = $path.ToUpperInvariant() }
    $key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($path))).Replace('-', '')
    $mutexName += "-desktop-$key"
  } finally { $sha.Dispose() }
}
if ($IsLinux) {
  $mutex = Enter-DownloaderFileLock (Get-DownloaderLockPath $mutexName) 5000
  if (!$mutex) { exit 0 }
} else {
  $mutex = [System.Threading.Mutex]::new($false, $mutexName)
  try { if (-not $mutex.WaitOne(5000)) { $mutex.Dispose(); exit 0 } }
  catch [Threading.AbandonedMutexException] { Write-Wd 'Acquired the watchdog lock after the previous owner exited.' }
}

$fail = @{}
$scanFile = ''      # log file the failure scan is reading
$scanAt = 0         # bytes of that file already counted
$retryableRuns = 0
$retryableCounted = $false
$transferRun = ''
$transferBytes = $null
$lastProcessIO = [datetime]::MinValue
# Log each of these states once per transition.
$saidEmpty = $false
$saidBlind = $false
$saidPause = $false
$saidUnreadable = $false
$watchedEngine = $null
try {
  while ($true) {
    try {
      if ($watchedEngine) {
        # Wake on engine exit without polling the process list more often.
        for ($second = 0; $second -lt 15; $second++) {
          if ($owner) {
            if ($owner.WaitForExit(1000)) { break }
          } else { Start-Sleep -Seconds 1 }
          try { if ($watchedEngine.HasExited) { break } }
          catch { } # Recheck ownership on the regular tick if the handle is unavailable.
        }
      } elseif ($owner) {
        $null = $owner.WaitForExit(15000)
      } elseif (!$env:RFMM_DESKTOP_OWNER_PID) { Start-Sleep 15 }
      $watchedEngine = $null
      if ($env:RFMM_DESKTOP_OWNER_PID -and (!$owner -or $owner.HasExited)) {
        if (Stop-OwnerlessDownloads) { break }
        Start-Sleep 2
        continue
      }
      if (![IO.File]::Exists((Get-CurrentEngineExecutable)) -or -not (Test-Path $Cfg)) { continue }
      if (Test-Path $PauseFlag) {
        if (-not $saidPause) { Write-Wd 'paused - not restarting anything until the queue is started again'; $saidPause = $true }
        $retryableRuns = 0
        continue
      }
      if ($saidPause) { Write-Wd 'pause cleared - watching again'; $saidPause = $false }
      $queued = Get-Queued $Cfg
      # Skip this tick when the queue cannot be read.
      if ($null -eq $queued) {
        if (-not $saidUnreadable) { Write-Wd 'cannot read the queue config right now - waiting for it to become readable'; $saidUnreadable = $true }
        continue
      }
      if ($saidUnreadable) { Write-Wd 'queue config readable again'; $saidUnreadable = $false }
      $ds = Get-OwnEngine $Cfg -IncludeTransferBytes
      # Log ownership errors once until the next successful query.
      if ($null -eq $ds) {
        if (-not $saidBlind) {
          Write-Wd 'cannot read the process list right now - waiting for it to recover'
          $saidBlind = $true
        }
        continue
      }
      if ($saidBlind) { Write-Wd 'process list readable again'; $saidBlind = $false }

      if (-not $ds.Count) {
        $transferRun = ''
        if ($queued.Count -eq 0) {
          # Log the empty queue once and clear refusal counts for the finished batch.
          if (-not $saidEmpty) { Write-Wd 'queue empty - downloader done'; $saidEmpty = $true; $fail = @{}; $retryableRuns = 0 }
          continue
        }
        $saidEmpty = $false

        # Resume reading the previous engine log to count each Workshop refusal once.
        $lg = Get-LatestLog
        if ($lg -and $lg.LastWriteTime -gt (Get-Date).AddMinutes(-20)) {
          $logIdentity = "$($lg.FullName)|$($lg.CreationTimeUtc.Ticks)"
          $newLog = $scanFile -ne $logIdentity
          if ($newLog) { $scanFile = $logIdentity; $scanAt = 0; $retryableCounted = $false }
          $scan = Read-WorkshopFailureLog $lg.FullName $scanAt
          $scanAt = $scan.offset
          if ($scan.counts.Count) { $retryableRuns = 0 }
          elseif ($scan.retryable -and !$retryableCounted) {
            $retryableCounted = $true
            $retryableRuns++
          } elseif ($newLog -and !$scan.retryable) { $retryableRuns = 0 }
          foreach ($k in $scan.counts.Keys) {
            if ($fail.ContainsKey($k)) { $fail[$k] += $scan.counts[$k] } else { $fail[$k] = $scan.counts[$k] }
          }
          if ($fail.Count) {
            $drop = @($fail.Keys | Where-Object { $fail[$_] -ge 3 })
            if ($drop.Count) {
              $ctl = Lock-Engine 0
              if (!$ctl) { continue }
              try {
                $current = Get-OwnEngine $Cfg
                if ($null -eq $current -or @($current).Count -or (Test-Path -LiteralPath $PauseFlag)) { continue }
                $gone = @(Update-Cfg {
                  param($cfg)
                  $removed = @($cfg.game.mods | Where-Object { $drop -contains $_.modId })
                  $cfg.game.mods = @($cfg.game.mods | Where-Object { $drop -notcontains $_.modId })
                  $removed
                } $Cfg)
              } catch {
                Write-Wd "could not rewrite the queue (skipping this tick): $($_.Exception.Message)"
                continue
              } finally { Unlock-Engine $ctl }
              foreach ($id in $drop) { $fail.Remove($id) }
              $queued = Get-Queued $Cfg
              if ($null -eq $queued) { $queued = ,@() }
              if ($gone.Count) {
                $names = @($gone | ForEach-Object { if ($_.name) { $_.name } else { $_.modId } })
                Write-Wd "skipped after 3 Workshop errors: $($names -join ', ')"
                try {
                  $prev = @(Read-Json $SkipFile @())
                  Save-Json @($prev + $names | Select-Object -Unique) $SkipFile
                } catch { Write-Wd "could not save the Workshop skip history: $($_.Exception.Message)" }
              }
            }
          }
        }

        try {
          $trim = & (Join-Path $PSScriptRoot 'trim-config.ps1')
          if ($LASTEXITCODE -ne 0) { throw ($trim -join ' ') }
        }
        catch { Write-Wd "trim failed: $($_.Exception.Message)"; continue }   # never start an untrimmed list (1 MB trap)
        $queued = Get-Queued $Cfg
        if ($null -eq $queued) {
          if (-not $saidUnreadable) { Write-Wd 'cannot read the queue config right now - waiting for it to become readable'; $saidUnreadable = $true }
          continue
        }
        if ($queued.Count -eq 0) {
          if (-not $saidEmpty) { Write-Wd 'queue empty - downloader done'; $saidEmpty = $true }
          continue
        }
        if ($retryableRuns -ge 3) {
          $ctl = Lock-Engine 0
          if (!$ctl) { continue }
          try {
            $current = Get-OwnEngine $Cfg
            if ($null -eq $current -or @($current).Count -or (Test-Path -LiteralPath $PauseFlag)) { continue }
            $currentQueue = Get-Queued $Cfg
            if (!$currentQueue.Count -or ($currentQueue.modId -join ',') -ne ($queued.modId -join ',')) {
              $retryableRuns = 0
              continue
            }
            Save-AtomicText (Join-Path $Data 'queue-blocked.flag') 'workshop-retry'
            New-Item -ItemType File -Force $PauseFlag | Out-Null
            $retryableRuns = 0
            Write-Wd 'paused after repeated Workshop lookup failures - queue kept'
          } finally { Unlock-Engine $ctl }
          continue
        }
        if (-not (Start-EngineLocked)) { Write-Wd 'a start/stop is in progress - retrying next tick'; continue }
        Write-Wd "restarted downloader ($(@($queued).Count) mods left)"
        continue
      }

      if ($queued.Count -gt 0) {
        $lg = Get-LatestLog
        $runningEngine = $ds | Select-Object -First 1
        $priority = @(if ([IO.File]::Exists("$Cfg.priority.json")) { Get-PriorityQueue (Read-EngineConfig $Cfg) })
        if ($priority.Count) {
          $queued = $priority
          $missing = @{}
          foreach ($mod in $priority) { $missing[$mod.modId] = $mod }
          foreach ($folder in (Get-AddonDirectories $Addons)) {
            if ($folder.Name -notmatch '(?:^|_)([0-9a-f]{16})$') { continue }
            $id = $Matches[1]
            if ($missing.ContainsKey($id) -and (Test-QueuedAddonComplete $folder)) {
              $missing.Remove($id)
              if (!$missing.Count) { break }
            }
          }
          if (!$missing.Count) {
            $ctl = Lock-Engine 0
            if (!$ctl) { continue }
            try {
              $owners = Get-OwnEngine $Cfg
              $same = $owners | Where-Object Id -eq $runningEngine.Id | Select-Object -First 1
              if (!$same -or (Test-Path -LiteralPath $PauseFlag)) { continue }
              # The engine stays running after downloads finish. Stop it before releasing the rest of the queue.
              $same | Stop-Process -Force
              if (!$same.WaitForExit(2000)) { continue }
              $trim = & (Join-Path $PSScriptRoot 'trim-config.ps1')
              if ($LASTEXITCODE -ne 0) { throw ($trim -join ' ') }
              if ((Get-Queued $Cfg).Count) { $null = Start-EngineLocked }
              Write-Wd 'priority downloads finished - advanced the queue'
            } catch {
              Write-Wd "could not advance the priority queue: $($_.Exception.Message)"
            } finally { Unlock-Engine $ctl }
            continue
          }
        }
        $started = try { $runningEngine.StartTime } catch { $null }
        $run = "$($runningEngine.Id)|$started"
        if ($transferRun -ne $run -or $null -eq $runningEngine.TransferBytes -or $transferBytes -ne $runningEngine.TransferBytes) {
          $transferRun = $run
          $transferBytes = $runningEngine.TransferBytes
          $lastProcessIO = Get-Date
        }
        $lastWrite = if ($lg) { $lg.LastWriteTimeUtc } else { [datetime]::MinValue }
        if ($started -and (Test-EngineTransferStalled $started $lastWrite $Addons $queued (Get-Date) $lastProcessIO)) {
          $ctl = Lock-Engine
          if ($ctl) {
            try {
              $owners = Get-OwnEngine $Cfg -IncludeTransferBytes
              $sameEngine = $owners | Where-Object { $_.Id -eq $runningEngine.Id }
              if (!$sameEngine -or (Test-Path -LiteralPath $PauseFlag) -or !((Get-Queued $Cfg).Count)) { continue }
              $latest = Get-LatestLog
              if ($latest) { $lastWrite = $latest.LastWriteTimeUtc }
              if ($null -eq $sameEngine.TransferBytes -or $sameEngine.TransferBytes -ne $transferBytes -or
                  !(Test-EngineTransferStalled $started $lastWrite $Addons $queued (Get-Date) $lastProcessIO)) { continue }
              $registered = $latest -and $latest.LastWriteTime -ge $started -and
                (Select-String -LiteralPath $latest.FullName -Pattern '^\s*[\d:.]+\s+BACKEND\s*:\s*Server registered' -Quiet -ErrorAction SilentlyContinue)
              $sameEngine | Stop-Process -Force
              if (!$sameEngine.WaitForExit(2000)) { continue }
              $trim = & (Join-Path $PSScriptRoot 'trim-config.ps1')
              if ($LASTEXITCODE -ne 0) { throw ($trim -join ' ') }
              $remaining = if ($priority.Count) { @(Get-PriorityQueue (Read-EngineConfig $Cfg)) } else { Get-Queued $Cfg }
              if ($registered -and $remaining.Count -and !($trim -match '^quarantined truncated package:')) {
                Save-AtomicText (Join-Path $Data 'queue-blocked.flag') 'engine-reported-ready'
                New-Item -ItemType File -Force $PauseFlag | Out-Null
                Write-Wd "engine reported ready but $($remaining.Count) queued mods failed verification - paused"
                continue
              }
              Write-Wd "downloader inactive 5 min with $($queued.Count) mods queued - restarting it"
              $null = Start-EngineLocked
            } catch {
              Write-Wd "could not recover stalled downloads: $($_.Exception.Message)"
            } finally { Unlock-Engine $ctl }
          } else {
            Write-Wd 'cannot take the engine lock - not restarting this time'
            continue
          }
        } elseif ($started -and ((Get-Date) - $started).TotalSeconds -ge 15) {
          # Keep the normal retry delay for engines that fail during startup.
          $watchedEngine = $runningEngine
        }
        continue
      }

      # Wait for 30 seconds of log silence before stopping an engine with an empty queue.
      $lg = Get-LatestLog
      if ($lg -and $lg.LastWriteTime -gt (Get-Date).AddSeconds(-30)) { continue }
      $ctl = Lock-Engine
      try {
        $now = Get-Queued $Cfg   # $null = unreadable; never stop on an unreadable queue
        if ($null -eq $now) { continue }
        if ($ctl -and $now.Count -eq 0) {
          $ds | Stop-Process -Force
          Write-Wd 'queue empty - engine stopped'
        }
      } finally { if ($ctl) { Unlock-Engine $ctl } }
    } catch {
      Write-Wd "watchdog tick failed: $($_.Exception.Message)"
      Start-Sleep -Seconds 2
    }
  }
} finally {
  try { if (!$IsLinux) { $mutex.ReleaseMutex() } }
  finally { $mutex.Dispose() }
}
