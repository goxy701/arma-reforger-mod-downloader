# Filesystem and process ownership checks shared by Windows and Linux CI.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$state = Join-Path $repo 'state.ps1'
. $state
. (Join-Path $repo 'dashboard-core.ps1')
$temp = Join-Path ([IO.Path]::GetTempPath()) ('rfmm-state-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($temp)
$jobs = @()
$failures = 0

function Check([string]$Name, [bool]$Passed) {
  if ($Passed) { "  ok   $Name" }
  else { "  FAIL $Name"; $script:failures++ }
}

function Invoke-SessionProbe([string]$Token, [string]$Request = '/download-location', [switch]$ReadOnly) {
  $info = [Diagnostics.ProcessStartInfo]::new()
  $info.FileName = (Get-Process -Id $PID).Path
  $worker = Join-Path $repo 'download-web.ps1'
  $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Desktop -NoHelpers' -f $worker
  if ($ReadOnly) { $info.Arguments += ' -ReadOnly' }
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  $info.RedirectStandardInput = $true
  $info.RedirectStandardOutput = $true
  $info.RedirectStandardError = $true
  $info.StandardOutputEncoding = [Text.Encoding]::UTF8
  $info.EnvironmentVariables['RFMM_HOME'] = $temp
  $info.EnvironmentVariables['RFMM_DATA'] = $Data
  $info.EnvironmentVariables['RFMM_GAME_PROFILE'] = $game
  $info.EnvironmentVariables['RFMM_DESKTOP_SESSION_TOKEN'] = $Token
  $info.EnvironmentVariables.Remove('RFMM_DOWNLOAD_ROOT')
  $process = [Diagnostics.Process]::Start($info)
  try {
    $errorOutput = $process.StandardError.ReadToEndAsync()
    $method = if ($Request.Contains('?')) { 'POST' } else { 'GET' }
    $lineToSend = @{ path = $Request; method = $method } | ConvertTo-Json -Compress
    for ($attempt = 0; $attempt -lt 40; $attempt++) {
      $process.StandardInput.WriteLine($lineToSend)
      do {
        $read = $process.StandardOutput.ReadLineAsync()
        if (!$read.Wait(15000)) { throw 'Desktop session request timed out.' }
        $line = $read.Result
        if ($null -eq $line) { throw "Desktop session exited: $($errorOutput.Result)" }
      } until ($line.StartsWith('RFMM '))
      $reply = $line.Substring(5) | ConvertFrom-Json
      if ($reply.status -ne 200) { throw "Desktop session returned $($reply.status): $($reply.body)" }
      $result = $reply.body | ConvertFrom-Json
      if (!$ReadOnly -or !$result.inventoryPending) { return $result }
      Start-Sleep -Milliseconds 100
    }
    throw 'Desktop inventory did not finish.'
  } finally {
    $process.StandardInput.Close()
    if (!$process.WaitForExit(5000)) { $process.Kill(); $process.WaitForExit() }
    $process.Dispose()
  }
}

try {
  $config = Join-Path $temp 'queue.json'
  $alternate = $temp + '\queue.json'
  Save-Json @{ value = 'initial' } $config
  try {
    Save-Json @{ value = 'backslash' } $alternate
    Check 'a backslash path can replace existing JSON' ((Read-Json $config $null).value -eq 'backslash')
  } catch { Check 'a backslash path can replace existing JSON' $false }
  Check 'engine config matches its normalized path' (Test-EngineCommandLine "server -config `"$alternate`"" $config)
  Check 'engine config matches without a trailing separator' (Test-EngineCommandLine "server -config `"$config/`"" $config)
  Check 'engine config ignores a different path' (-not (Test-EngineCommandLine "server -config `"$config-other`"" $config))

  $blocked = Join-Path $temp 'blocked.json'
  $null = [IO.Directory]::CreateDirectory($blocked)
  $failed = $false
  try { Save-Json @{ value = 'blocked' } $blocked } catch { $failed = $true }
  Check 'the swap errors when the destination is a directory' $failed
  Check 'the failed swap removes its temporary file' (-not @(Get-ChildItem -LiteralPath $temp -Filter 'blocked.json*.tmp').Count)

  $concurrent = Join-Path $temp 'concurrent.json'
  $merged = Join-Path $temp 'merged.json'
  Save-Json @{ writer1 = 0; writer2 = 0 } $merged
  foreach ($writer in 1, 2) {
    $jobs += Start-Job -ArgumentList $state,$temp,$concurrent,$writer -ScriptBlock {
      param($StatePath, $Root, $Destination, $Writer)
      $ErrorActionPreference = 'Stop'
      . $StatePath
      [IO.File]::WriteAllText((Join-Path $Root "ready-$Writer"), '')
      $deadline = [datetime]::UtcNow.AddSeconds(15)
      while (!(Test-Path -LiteralPath (Join-Path $Root 'start'))) {
        if ([datetime]::UtcNow -ge $deadline) { throw 'Writer did not get the start signal.' }
        Start-Sleep -Milliseconds 10
      }
      foreach ($revision in 1..200) {
        Save-Json @{ writer = $Writer; revision = $revision } $Destination
        $mutex = Lock-WorkshopState $Root
        try {
          $path = Join-Path $Root 'merged.json'
          $document = Read-Json $path $null
          $property = "writer$Writer"
          $document.$property++
          Save-Json $document $path
        } finally { Unlock-WorkshopState $mutex }
      }
    }
  }
  $deadline = [datetime]::UtcNow.AddSeconds(15)
  while (!(Test-Path -LiteralPath (Join-Path $temp 'ready-1')) -or !(Test-Path -LiteralPath (Join-Path $temp 'ready-2'))) {
    if ([datetime]::UtcNow -ge $deadline) { throw 'Writers did not start.' }
    Start-Sleep -Milliseconds 20
  }
  [IO.File]::WriteAllText((Join-Path $temp 'start'), '')
  $null = Wait-Job -Job $jobs -Timeout 60
  foreach ($job in $jobs) {
    if ($job.State -ne 'Completed') {
      Write-Host $job.ChildJobs[0].JobStateInfo.Reason
    }
  }
  Check 'both writers complete all 200 swaps' (@($jobs | Where-Object State -EQ 'Completed').Count -eq 2)
  $latest = Read-Json $concurrent $null
  Check 'the concurrent destination contains valid JSON' ($latest.writer -in 1, 2 -and $latest.revision -eq 200)
  Check 'the concurrent swaps leave no temporary files' (-not @(Get-ChildItem -LiteralPath $temp -Filter 'concurrent.json*.tmp').Count)
  $shared = Read-Json $merged $null
  Check 'overlapping read-modify-writes preserve both writers' ($shared.writer1 -eq 200 -and $shared.writer2 -eq 200)

  $Data = Join-Path $temp 'desktop-data'
  $null = [IO.Directory]::CreateDirectory($Data)
  $revisionFile = Join-Path $Data 'queue-revision.txt'
  Reset-QueueRevision
  $oldRevision = Get-QueueRevision
  $reader = [IO.File]::Open($revisionFile, 'Open', 'Read', [IO.FileShare]::Read -bor [IO.FileShare]::Delete)
  try {
    $swapped = $true
    try { Reset-QueueRevision } catch { $swapped = $false }
    $bytes = [byte[]]::new(32)
    $readCount = $reader.Read($bytes, 0, $bytes.Length)
    Check 'a queue revision advances without truncating a reader snapshot' ($swapped -and
      (Get-QueueRevision) -match '^[0-9a-f]{32}$' -and (Get-QueueRevision) -ne $oldRevision -and
      [Text.Encoding]::UTF8.GetString($bytes,0,$readCount) -ceq $oldRevision)
  } finally { $reader.Dispose() }

  $game = Join-Path $temp 'game'
  $destination = Join-Path $temp 'other-location'
  $null = [IO.Directory]::CreateDirectory($game)
  $null = [IO.Directory]::CreateDirectory($destination)
  $token = [guid]::NewGuid().ToString('N')
  $original = Invoke-SessionProbe $token
  $staged = Invoke-SessionProbe $token ("/save-download-folder?t=$token&folder=" + [uri]::EscapeDataString($destination))
  $restarted = Invoke-SessionProbe $token
  Check 'restarting a worker preserves this session download folder' ($staged.next -ne $original.current -and
    $restarted.current -eq $original.current -and $restarted.next -eq $staged.next)
  $null = [IO.Directory]::CreateDirectory($original.current)
  [IO.File]::WriteAllText((Join-Path $original.current 'probe'), 'original')
  $restartedStatus = Invoke-SessionProbe $token '/status' -ReadOnly
  Check 'a replacement status worker reads the active folder and shares the token' (
    $restartedStatus.addonsB -eq 8 -and $restartedStatus.tok -eq $token)
  $nextToken = [guid]::NewGuid().ToString('N')
  $standaloneStatus = Invoke-SessionProbe $nextToken '/status' -ReadOnly
  Check 'a standalone status worker with an explicit token can start before its action worker' (
    $standaloneStatus.tok -eq $nextToken)
  $next = Invoke-SessionProbe $nextToken
  Check 'a new desktop session applies the staged folder' ($next.current -eq $staged.next)
} finally {
  foreach ($job in $jobs) { Remove-Job -Job $job -Force }
  Remove-Item -LiteralPath $temp -Recurse -Force
}
if ($failures) { exit 1 }
