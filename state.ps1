# Shared helpers for state, files, and engine processes.
$script:exactCache = @{}
$script:builtInAddonIds = '58D0FB3206B6F859','5614BBCCBB55ED1C','6566A2D70498DA6B' # Reforger, Enfusion core and Rally DLC

# The engine requires a game name and a built-in scenario before it downloads mods.
$script:CfgStub = '{"bindAddress":"127.0.0.1","game":{"name":"Reforger Mod Downloader","scenarioId":"{59AD59368755F41A}Missions/21_GM_Eden.conf","visible":false,"maxPlayers":1,"mods":[]}}'

function Get-ProjectRepository {
  $entries = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'repository.txt'))
  if ($entries.Count -ne 2 -or $entries[0] -cnotmatch '^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$' -or $entries[1] -notmatch '^[1-9][0-9]*$') {
    throw 'Invalid GitHub repository configuration.'
  }
  @{ name = $entries[0]; id = [long]$entries[1] }
}

function Expand-ProjectArchive([string]$Archive, [string]$Destination) {
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $root = (Get-NormalizedFilePath $Destination) + [IO.Path]::DirectorySeparatorChar
  $comparison = if ($IsLinux) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
  $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
  try {
    foreach ($entry in $zip.Entries) {
      $name = $entry.FullName.Replace('\', '/')
      if (!$name -or $name.StartsWith('/') -or $name -match '[:\x00-\x1f]') {
        throw 'The update contains an invalid archive path.'
      }
      $path = [IO.Path]::GetFullPath((Join-Path $root $name))
      if (!$path.StartsWith($root, $comparison)) { throw 'The update contains a file outside the extraction folder.' }
      if ($name.EndsWith('/')) { $null = [IO.Directory]::CreateDirectory($path) }
      else {
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $path, $false)
      }
    }
  } finally {
    $zip.Dispose()
  }
}

function Repair-Cfg($j) {
  # Fill required fields on saved configs. Use Add-Member for properties absent from the saved JSON.
  if ($null -eq $j -or $null -eq $j.game) { return $CfgStub | ConvertFrom-Json }
  if (!$j.bindAddress) { $j | Add-Member -NotePropertyName bindAddress -NotePropertyValue '127.0.0.1' -Force }
  if (-not $j.game.name) { $j.game | Add-Member -NotePropertyName name -NotePropertyValue 'Reforger Mod Downloader' -Force }
  if (-not $j.game.scenarioId) { $j.game | Add-Member -NotePropertyName scenarioId -NotePropertyValue '{59AD59368755F41A}Missions/21_GM_Eden.conf' -Force }
  if ($null -eq $j.game.visible) { $j.game | Add-Member -NotePropertyName visible -NotePropertyValue $false -Force }
  if (!$j.game.maxPlayers) { $j.game | Add-Member -NotePropertyName maxPlayers -NotePropertyValue 1 -Force }
  # The engine writes a null mod list on shutdown. Normalize it to an empty list.
  if ($null -eq $j.game.mods) { $j.game | Add-Member -NotePropertyName mods -NotePropertyValue @() -Force }
  $j
}

function Get-GameProfile {
  if ($env:RFMM_GAME_PROFILE) { return $env:RFMM_GAME_PROFILE }
  if ($IsLinux) { return $null }
  Join-Path ([Environment]::GetFolderPath('MyDocuments', 'DoNotVerify')) 'My Games/ArmaReforger'
}
function Get-ReforgerClientProcess {
  Get-Process -Name 'ArmaReforger*' -ErrorAction SilentlyContinue |
    Where-Object {
      # Linux truncates Wine's process names to 15 characters.
      $_.ProcessName -match '^ArmaReforger(?:Steam|Ste)?(?:\.exe)?$' -or ($IsLinux -and $_.ProcessName -eq 'ArmaReforger.ex')
    } | Select-Object -First 1
}
function Assert-ReforgerClientClosed {
  if (Get-ReforgerClientProcess) { throw 'Close Arma Reforger first. The game saves its current settings when it exits.' }
}
function Get-ClientAddons([string]$EngineProfile) {
  if ($env:RFMM_DOWNLOAD_ROOT) { return [IO.Path]::Combine($env:RFMM_DOWNLOAD_ROOT, 'addons') }
  Get-DefaultAddons $EngineProfile
}
function Get-DefaultAddons([string]$EngineProfile) {
  $game = Get-GameProfile
  if ($game) { return (Join-Path (Get-NormalizedFilePath $game) 'addons') }
  Join-Path $EngineProfile 'addons'
}
function Initialize-EngineAddonsDirectory([string]$Path) {
  if ($env:RFMM_DOWNLOAD_ROOT -and ![IO.Directory]::Exists($env:RFMM_DOWNLOAD_ROOT)) {
    throw 'The selected download folder is unavailable. Reconnect the drive or choose another location.'
  }
  $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  if ($item.LinkType -in 'Junction', 'SymbolicLink') {
    # Windows can report that a junction exists even when its target is gone.
    try {
      $null = [IO.Directory]::EnumerateFileSystemEntries($Path) | Select-Object -First 1
      return
    } catch [IO.DirectoryNotFoundException] {
      if ($IsLinux) { [IO.File]::Delete($Path) }
      else { [IO.Directory]::Delete($Path) }
      Write-Host 'The game addons folder is missing. Downloads will use the downloader folder.'
    }
  }
  [void][IO.Directory]::CreateDirectory($Path)
}
function Test-WindowsEngineImage([string]$Path) {
  $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
  try {
    $file = $reader.BaseStream
    if ($file.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5a4d) { return $false }
    $file.Position = 60
    $pe = [long]$reader.ReadUInt32()
    if ($pe -lt 64 -or $pe -gt ($file.Length - 26)) { return $false }
    $file.Position = $pe
    if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0x8664) { return $false }
    $sections = $reader.ReadUInt16()
    $file.Position = $pe + 20
    $optionalSize = $reader.ReadUInt16()
    $flags = $reader.ReadUInt16()
    return ($sections -gt 0 -and $optionalSize -ge 112 -and ($flags -band 0x2002) -eq 2 -and
      ($pe + 24 + $optionalSize + 40 * $sections) -le $file.Length -and $reader.ReadUInt16() -eq 0x20b)
  } finally { $reader.Dispose() }
}

function Test-EngineInstallation([string]$Executable) {
  if (![IO.File]::Exists($Executable)) { return $false }
  $folder = [IO.Path]::GetDirectoryName($Executable)
  try {
    if (!$IsLinux -and !(Test-WindowsEngineImage $Executable)) { return $false }
    return ([IO.FileInfo]::new($Executable).Length -gt 0 -and
      [IO.FileInfo]::new([IO.Path]::Combine($folder, 'addons', 'core', 'core.gproj')).Length -gt 0 -and
      [IO.FileInfo]::new([IO.Path]::Combine($folder, 'addons', 'data', 'ArmaReforger.gproj')).Length -gt 0 -and
      [IO.FileInfo]::new([IO.Path]::Combine($folder, 'addons', 'data', 'data.pak')).Length -gt 0)
  } catch [IO.IOException], [UnauthorizedAccessException] { return $false }
}
function Get-EngineExecutable([string]$InstallRoot) {
  $name = if ($IsLinux) { 'ArmaReforgerServer' } else { 'ArmaReforgerServer.exe' }
  if (Test-EngineInstallation $env:RFMM_ENGINE_EXE) { return $env:RFMM_ENGINE_EXE }
  $managed = Join-Path (Join-Path $InstallRoot 'armar-server') $name
  if (Test-EngineInstallation $managed) { return $managed }
  $direct = Join-Path $InstallRoot $name
  if (Test-EngineInstallation $direct) { return $direct }
  if ($Data) {
    try {
      $saved = [IO.File]::ReadAllText((Join-Path $Data 'engine-location.txt')).Trim()
      if ([IO.Path]::IsPathRooted($saved) -and [IO.Path]::GetFileName($saved) -eq $name -and (Test-EngineInstallation $saved)) {
        return $saved
      }
    } catch [IO.IOException], [UnauthorizedAccessException], [ArgumentException] { }
  }
}
function Get-CurrentEngineExecutable {
  if (Test-EngineInstallation $Exe) { return $Exe }
  if ($Root) { Get-EngineExecutable $Root }
}
function Get-PriorityQueue($Config) {
  if (!$Config.rfmmPriority) { return }
  $ids = @{}
  foreach ($id in $Config.rfmmPriority) { if ($id) { $ids[$id] = $true } }
  $Config.game.mods | Where-Object { $_.modId -and $ids.ContainsKey($_.modId) }
}
function Get-AddonDirectories([string]$Path, [string]$Pattern = '*') {
  $root = [IO.DirectoryInfo]::new($Path)
  if (!$root.Exists) { return }
  try {
    if ($IsLinux -and $Pattern -ne '*') {
      $root.EnumerateDirectories() | Where-Object Name -like $Pattern
    } else { $root.EnumerateDirectories($Pattern) }
  }
  catch [IO.DirectoryNotFoundException] { } # The game profile can be removed between polls.
}
function Test-LocalAddon([IO.DirectoryInfo]$Folder) {
  # Presets support packed local projects without Workshop metadata.
  ![IO.File]::Exists((Join-Path $Folder.FullName 'meta')) -and
    [bool]($Folder.EnumerateFiles('*.gproj') | Select-Object -First 1) -and
    [bool]($Folder.EnumerateFiles('*.pak') | Select-Object -First 1)
}
function Test-QueuedAddonComplete([IO.DirectoryInfo]$Folder, [switch]$Fresh) {
  $temp = [IO.DirectoryInfo]::new((Join-Path $Folder.FullName 'temp'))
  try {
    if (!(Test-AddonComplete $Folder.FullName -Fresh:$Fresh)) {
      return [bool](Find-CompleteAlternateAddon $Folder.FullName)
    }
    !($temp.Exists -and ($temp.EnumerateFileSystemInfos() | Select-Object -First 1))
  } catch [IO.IOException], [UnauthorizedAccessException] { $false }
}
function Remove-QueueVersionPins($Config) {
  foreach ($mod in $Config.game.mods) { $mod.PSObject.Properties.Remove('version') }
}
function Start-DownloadEngine {
  $engine = Get-CurrentEngineExecutable
  if (!$engine) { throw 'The download engine is missing. Open engine setup to continue.' }
  $downloadRoot = Split-Path -Parent (Get-ClientAddons $DsProfile)
  if (!$IsLinux -and $downloadRoot.EndsWith('\')) { $downloadRoot += '.' }
  $configPath = $Cfg
  $config = Read-EngineConfig $Cfg
  if ($config.game.mods | Where-Object { $_.PSObject.Properties['version'] } | Select-Object -First 1) {
    Remove-QueueVersionPins $config
    Save-Json $config $Cfg
  }
  if ($config.PSObject.Properties['rfmmPriority']) {
    $priority = @(Get-PriorityQueue $config)
    $config.PSObject.Properties.Remove('rfmmPriority')
    if ($priority.Count) {
      # Give the engine only this batch. The full queue remains on disk for the next start.
      $config.game.mods = $priority
      $configPath = "$Cfg.priority.json"
      Save-Json $config $configPath
    } else {
      Save-Json $config $Cfg
    }
  }
  if ($configPath -eq $Cfg) { Remove-Item -LiteralPath "$Cfg.priority.json" -Force -ErrorAction SilentlyContinue }
  # Let the unattended engine exit when a downloaded mod fails to compile.
  $arguments = '-config "{0}" -profile "{1}" -addonDownloadDir "{2}" -maxFPS 60 -noThrow' -f $configPath,$DsProfile,$downloadRoot
  if ($IsLinux) {
    Start-Process -FilePath $engine -ArgumentList $arguments -WorkingDirectory (Split-Path $engine -Parent) -RedirectStandardInput '/dev/null' -RedirectStandardOutput (Join-Path $Data 'engine-output.log') -RedirectStandardError (Join-Path $Data 'engine-error.log')
  } else {
    Start-Process -FilePath $engine -ArgumentList $arguments -WorkingDirectory (Split-Path $engine -Parent) -WindowStyle Hidden
  }
}
function Get-EngineProcesses {
  $name = if ($IsLinux) { 'ArmaReforgerSer*' } else { 'ArmaReforgerServer' }
  Get-Process -Name $name -ErrorAction SilentlyContinue
}

function Test-EngineTransferStalled([datetime]$StartedAt, [datetime]$LogWrite, [string]$Addons, $Queued, [datetime]$Now, [datetime]$LastProcessIO) {
  $cutoff = $Now.ToUniversalTime().AddMinutes(-5)
  if ($StartedAt.ToUniversalTime() -ge $cutoff -or $LogWrite.ToUniversalTime() -ge $cutoff -or $LastProcessIO.ToUniversalTime() -ge $cutoff) { return $false }
  $ids = @{}
  foreach ($mod in $Queued) {
    $id = Test-ModId $mod.modId
    if ($id) { $ids[$id] = $true }
  }
  $root = [IO.DirectoryInfo]::new($Addons)
  if (!$root.Exists) { return $true }
  try {
    foreach ($directory in $root.EnumerateDirectories()) {
      $match = [regex]::Match($directory.Name, '(?:^|_)([0-9A-Fa-f]{16})$')
      if (!$match.Success -or !$ids.ContainsKey($match.Groups[1].Value)) { continue }
      foreach ($file in $directory.EnumerateFiles()) {
        if ($file.Length -gt 0 -and $file.LastWriteTimeUtc -ge $cutoff) { return $false }
      }
      $cache = [IO.DirectoryInfo]::new([IO.Path]::Combine($directory.FullName, 'temp'))
      if ($cache.Exists) {
        foreach ($chunk in $cache.EnumerateFiles('*', [IO.SearchOption]::AllDirectories)) {
          if ($chunk.Length -gt 0 -and $chunk.LastWriteTimeUtc -ge $cutoff) { return $false }
        }
      }
    }
  } catch [IO.IOException], [UnauthorizedAccessException] {
    # A file scan racing with assembly is insufficient evidence to stop an engine.
    return $false
  }
  $true
}

function Get-NormalizedFilePath([string]$Path) {
  if ($IsLinux) { $Path = $Path.Replace('\', '/') }
  $full = [IO.Path]::GetFullPath($Path)
  if ($full.Length -gt ([IO.Path]::GetPathRoot($full)).Length) {
    return $full.TrimEnd([char[]]'\/')
  }
  $full
}

function Test-EngineConfigArgument([string[]]$Arguments, [string]$ConfigPath) {
  $option = if ($IsLinux) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
  $positions = @(for ($i = 1; $i -lt $Arguments.Count; $i++) {
    if ([string]::Equals($Arguments[$i], '-config', $option)) { $i }
  })
  if ($positions.Count -ne 1 -or $positions[0] + 1 -ge $Arguments.Count) { return $false }
  $candidate = $Arguments[$positions[0] + 1]
  if (!$candidate -or !$ConfigPath) { return $false }
  try {
    [string]::Equals((Get-NormalizedFilePath $candidate), (Get-NormalizedFilePath $ConfigPath), $option)
  } catch [ArgumentException] { $false }
  catch [NotSupportedException] { $false }
}

function Test-EngineCommandLine([string]$CommandLine, [string]$ConfigPath) {
  $tokens = @([regex]::Matches($CommandLine, '"[^"]*"|[^\s"]+') | ForEach-Object { $_.Value.Trim('"') })
  Test-EngineConfigArgument $tokens $ConfigPath
}

function Get-OwnEngine([string]$ConfigPath, [switch]$IncludeTransferBytes) {
  # Identify the engine by its full config path. An empty array means no match. $null means the query failed.
  if (-not $ConfigPath) { return $null }
  if ($IsLinux) {
    $found = @(foreach ($process in Get-Process -Name 'ArmaReforgerSer*' -ErrorAction SilentlyContinue) {
      try { $argsOnDisk = [IO.File]::ReadAllText("/proc/$($process.Id)/cmdline").TrimEnd([char]0).Split([char]0) }
      catch [IO.FileNotFoundException] { continue }
      catch [IO.DirectoryNotFoundException] { continue }
      catch { return $null }
      if ($argsOnDisk.Length -gt 1 -and [IO.Path]::GetFileName($argsOnDisk[0]) -ceq 'ArmaReforgerServer' -and
          ((Test-EngineConfigArgument $argsOnDisk $ConfigPath) -or (Test-EngineConfigArgument $argsOnDisk "$ConfigPath.priority.json"))) {
        if ($IncludeTransferBytes) {
          try {
            $io = [IO.File]::ReadAllText("/proc/$($process.Id)/io")
            if ($io -match '\Archar:\s*(\d+)\s+wchar:\s*(\d+)') {
              $process | Add-Member -NotePropertyName TransferBytes -NotePropertyValue ([long]$Matches[1] + [long]$Matches[2])
            }
          } catch [IO.IOException], [UnauthorizedAccessException] { }
        }
        $process
      }
    })
    return ,$found
  }
  # Retry the WMI query once. If it still fails, engine ownership is unknown.
  for ($attempt = 1; $attempt -le 2; $attempt++) {
    try {
      $found = @(Get-CimInstance Win32_Process -Filter "Name='ArmaReforgerServer.exe'" `
        -OperationTimeoutSec 5 -ErrorAction Stop |
        Where-Object { $_.CommandLine -and ((Test-EngineCommandLine $_.CommandLine $ConfigPath) -or
          (Test-EngineCommandLine $_.CommandLine "$ConfigPath.priority.json")) } |
        ForEach-Object {
          $process = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
          if (!$process) { return }
          if ($IncludeTransferBytes -and $null -ne $_.ReadTransferCount -and $null -ne $_.WriteTransferCount) {
            $process | Add-Member -NotePropertyName TransferBytes -NotePropertyValue ([long]$_.ReadTransferCount + [long]$_.WriteTransferCount)
          }
          $process
        })
      return ,$found   # the comma keeps an empty result an array, not $null
    } catch {
      if ($attempt -eq 2) { return $null }
      Start-Sleep -Milliseconds 500
    }
  }
}

function Enter-DownloaderFileLock([string]$Path, [int]$Milliseconds) {
  $timer = [Diagnostics.Stopwatch]::StartNew()
  do {
    try { return [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] {
      if ($timer.ElapsedMilliseconds -ge $Milliseconds) { return $null }
      Start-Sleep -Milliseconds 25
    }
  } while ($true)
}

function Get-DownloaderLockPath([string]$Name) {
  $user = [Environment]::UserName -replace '[^A-Za-z0-9_.-]', '_'
  Join-Path ([IO.Path]::GetTempPath()) "rfmm-$user-$Name.lock"
}

function Lock-Engine([int]$Milliseconds = 20000) {
  # The dashboard and watchdog share the engine lock so one engine writes to the profile at a time.
  if ($IsLinux) {
    if ($global:RFMMEngineFileLock) {
      $global:RFMMEngineFileLock.Depth++
      return $global:RFMMEngineFileLock
    }
    $stream = Enter-DownloaderFileLock (Get-DownloaderLockPath 'engine') $Milliseconds
    if (!$stream) { return $null }
    $lock = [pscustomobject]@{ Stream = $stream; Depth = 1 }
    $lock | Add-Member -MemberType ScriptMethod -Name ReleaseMutex -Value {
      $this.Depth--
      if (!$this.Depth) {
        $this.Stream.Dispose()
        $global:RFMMEngineFileLock = $null
      }
    }
    $global:RFMMEngineFileLock = $lock
    return $lock
  }
  $m = [Threading.Mutex]::new($false, 'ReforgerEngineCtl')
  try {
    if (-not $m.WaitOne($Milliseconds)) { $m.Dispose(); return $null }
  } catch [System.Threading.AbandonedMutexException] {
    # WaitOne grants ownership even when it throws because the previous holder exited.
    return $m
  } catch {
    $m.Dispose()
    throw
  }
  $m
}

function Unlock-Engine($Lock) {
  try { $Lock.ReleaseMutex() }
  finally { if ($Lock -is [Threading.Mutex]) { $Lock.Dispose() } }
}

function Save-Json($obj, [string]$Path, [int]$Depth = 5) {
  $json = ConvertTo-Json -InputObject $obj -Depth $Depth
  Save-AtomicText $Path ($json + [Environment]::NewLine)
}

function Save-AtomicText([string]$Path, [string]$Content) {
  # Write beside the destination and swap files after the write completes.
  if ($Path -notmatch '[\\/]') { throw "Refusing to write state to '$Path'" }
  $Path = Get-NormalizedFilePath $Path
  $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
  try {
    [IO.File]::WriteAllText($tmp, $Content)
    for ($attempt = 0; ; $attempt++) {
      try {
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $Path) }
        break
      } catch [IO.IOException] {
        # Another writer can create the file between Exists and Move. On Windows a reader
        # can also briefly hold the destination open without sharing deletion.
        if ($attempt -ge 9 -or ![IO.File]::Exists($tmp)) { throw }
        Start-Sleep -Milliseconds 25
      }
    }
  } finally {
    if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
  }
}

function Lock-WorkshopState([string]$Directory, [ValidateSet('workshop','preset','game-settings')][string]$Scope = 'workshop') {
  $path = Get-NormalizedFilePath $Directory
  if ($IsLinux) {
    # A file lock works across graphical and headless sessions without a session runtime directory.
    $file = Join-Path $path ".$Scope-state.lock"
    $lock = Enter-DownloaderFileLock $file 20000
    if ($lock) { return $lock }
    throw 'Workshop state is busy. Try again.'
  }
  $path = $path.ToUpperInvariant()
  if ($Scope -ne 'workshop') { $path = "$Scope`:$path" }
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($path))).Replace('-', '') }
  finally { $sha.Dispose() }
  $mutex = [Threading.Mutex]::new($false, "ReforgerWorkshopState-$key")
  try {
    if ($mutex.WaitOne(20000)) { return $mutex }
  } catch [Threading.AbandonedMutexException] { return $mutex }
  catch {
    $mutex.Dispose()
    throw
  }
  $mutex.Dispose()
  throw 'Workshop state is busy. Try again.'
}
function Unlock-WorkshopState($Lock) {
  try {
    if ($Lock -is [Threading.Mutex]) { $Lock.ReleaseMutex() }
  } finally { $Lock.Dispose() }
}

function Read-SharedStateText([string]$Path) {
  for ($attempt = 0; ; $attempt++) {
    try {
      $file = [IO.File]::Open($Path, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
      try {
        $reader = [IO.StreamReader]::new($file, [Text.Encoding]::UTF8)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
      } finally { $file.Dispose() }
    } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return $null }
    catch [IO.IOException] {
      if ($attempt -ge 3) { throw }
      Start-Sleep -Milliseconds (30 * ($attempt + 1))
    }
  }
}

function Read-Json([string]$Path, $Default, [scriptblock]$Validate, [ref]$Recovery, [switch]$PreserveInvalid) {
  # A transient read failure must never turn into an empty state that a caller can save.
  $raw = Read-SharedStateText $Path
  if ($null -eq $raw -or (!$raw -and !$Validate)) { return $Default }
  try {
    $value = $raw | ConvertFrom-Json -ErrorAction Stop
    if ($Validate -and !(& $Validate $value)) { throw 'Invalid JSON document shape.' }
    return $value
  }
  catch {
    if ($PreserveInvalid) { throw "Cannot read $([IO.Path]::GetFileName($Path)). Fix the saved state before continuing." }
    if ((Read-SharedStateText $Path) -cne $raw) { throw 'This state file changed while being read. Try again.' }
    $bad = "$Path.corrupt-$(Get-Date -f yyyyMMdd-HHmmss)-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    [IO.File]::Move($Path, $bad)
    $name = [IO.Path]::GetFileName($bad)
    if ($Recovery) { $Recovery.Value = $name }
    Write-Host "Moved invalid state to $name and started with default values." -ForegroundColor Yellow
    return $Default
  }
}

function Read-EngineConfig([string]$Path) {
  try {
    $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ($json -isnot [pscustomobject] -or $json.game -isnot [pscustomobject]) { throw 'Missing game configuration.' }
    if ($null -ne $json.game.mods -and $json.game.mods -isnot [array]) { throw 'The mod list is not an array.' }
    Repair-Cfg $json
  } catch {
    throw "Could not read the download queue at '$Path': $($_.Exception.Message)"
  }
}

function Update-Cfg([scriptblock]$Change, [string]$ConfigPath, [int]$LockMs = 20000) {
  # Hold the engine lock while applying $Change to the config. Start-DS and Stop-DS acquire that lock separately.
  if (-not $ConfigPath) { throw 'Update-Cfg: no config path' }
  $ctl = Lock-Engine $LockMs
  if (-not $ctl) { throw 'another start/stop is in progress - the queue was not changed' }
  try {
    $j = Read-EngineConfig $ConfigPath
    $out = & $Change $j
    Save-Json $j $ConfigPath
    $out
  } finally { Unlock-Engine $ctl }
}

function Get-Queued([string]$ConfigPath) {
  # Return $null on read or parse failure. The unary comma preserves an empty queue as an array.
  if (-not $ConfigPath) { return $null }
  $raw = $null
  try { $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 -ErrorAction Stop } catch { return $null }
  if (-not $raw) { return $null }
  $j = $null
  try { $j = $raw | ConvertFrom-Json } catch { return $null }
  if ($j -isnot [pscustomobject] -or $j.game -isnot [pscustomobject]) { return $null }
  $m = $j.game.mods
  # the DS writes "mods": null on shutdown: a real, empty queue
  if ($null -eq $m) { return ,@() }
  if ($m -isnot [array]) { return $null }
  return ,@($m)
}

function Test-ModId([string]$Id) {
  # Accept a case-insensitive 16-digit hexadecimal Workshop ID and return its uppercase form.
  if (-not $Id) { return $null }
  if ($Id -notmatch '\A[0-9A-Fa-f]{16}\z') { return $null }
  $Id.ToUpper()
}

function Test-Sha256([string]$Path, [string]$Expected) {
  # Check the SHA-256 digest published with the asset. $null indicates that the asset has no digest.
  if (-not $Expected) { return $null }
  $m = [regex]::Match($Expected, '^sha256:([0-9a-fA-F]{64})$')
  if (-not $m.Success) { return $null }
  (Get-FileHash $Path -Algorithm SHA256).Hash.ToLower() -eq $m.Groups[1].Value.ToLower()
}

function Get-WorkshopFailures($Lines) {
  # Only the explicit missing-addon message identifies a mod that can be skipped.
  $counts = @{}
  $retryable = $false
  foreach ($ln in $Lines) {
    if ($ln -match '\bAddon ([0-9A-F]{16}) - Addon was not found on workshop\b') {
      # Startup can fail before any download begins. The engine identifies the rejected ID itself.
      $id = $Matches[1].ToUpperInvariant()
      if (!$counts.ContainsKey($id)) { $counts[$id] = 1 }
      continue
    }
    if ($ln -match 'Failed to fetch addon details') { $retryable = $true }
  }
  @{ counts = $counts; retryable = $retryable }
}

function Read-WorkshopFailureLog([string]$Path, [long]$Offset) {
  $counts = @{}
  $retryable = $false
  $stream = [IO.File]::Open($Path, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try {
    if ($Offset -gt $stream.Length) { $Offset = 0 }
    $stream.Position = $Offset
    $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
    try {
      # The watchdog only reads this log after the engine is no longer writing it.
      $lines = [Collections.Generic.List[string]]::new(256)
      while (!$reader.EndOfStream) {
        $lines.Clear()
        while ($lines.Count -lt 256 -and $null -ne ($line = $reader.ReadLine())) { $lines.Add($line) }
        $scan = Get-WorkshopFailures $lines
        foreach ($id in $scan.counts.Keys) { $counts[$id] = 1 }
        $retryable = $retryable -or $scan.retryable
      }
      @{ counts = $counts; retryable = $retryable; offset = $stream.Position }
    } finally { $reader.Dispose() }
  } finally { $stream.Dispose() }
}

function Get-LockedServerModIds($Servers) {
  $protected = @{}
  foreach ($server in $Servers) {
    if ($server.modListLocked -ne $true) { continue }
    if ($server.mods -isnot [array]) { throw 'Cannot read a locked server mod list. Check batch1-servers.json.' }
    foreach ($mod in $server.mods) {
      $id = Test-ModId $mod.id
      if (!$id) { throw 'Invalid mod ID in a locked server list. Check batch1-servers.json.' }
      $protected[$id] = $true
    }
  }
  $protected
}

function Get-IndividualModLocks {
  (Read-Json (Join-Path $Data 'mod-locks.json') ([pscustomobject]@{ ids = @() }) -PreserveInvalid -Validate {
    param($state)
    $state.ids -is [array] -and @($state.ids | Where-Object { $_ -isnot [string] -or !(Test-ModId $_) }).Count -eq 0
  }).ids
}

function Assert-PhysicalAddonsPath([string]$Path) {
  for ($ancestor = [IO.DirectoryInfo]::new($Path); $ancestor; $ancestor = $ancestor.Parent) {
    try { $attributes = [IO.File]::GetAttributes($ancestor.FullName) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { continue }
    if (!($attributes -band [IO.FileAttributes]::Directory) -or ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "Mods can only be deleted from a regular addons folder. Check this path: $($ancestor.FullName)"
    }
  }
}

function Get-AddonPackageFiles([string]$Path) {
  $metadata = [IO.File]::ReadAllText([IO.Path]::Combine($Path, 'meta')) | ConvertFrom-Json -ErrorAction Stop
  $versions = @($metadata.meta.versions)
  $selected = [int]$metadata.meta.selectedRev
  if ($selected -ge 0 -and $selected -lt $versions.Count) { $versions[$selected].package.files }
}

function Get-AddonPayloadPath([string]$Folder, [string]$Name) {
  if (!$Name -or [IO.Path]::IsPathRooted($Name) -or $Name -match ':' -or $Name -match '^[\\/]') { return $null }
  $segments = @($Name -split '[\\/]')
  if ($segments -contains '..') { return $null }
  [IO.Path]::Combine($Folder, ($segments -join [IO.Path]::DirectorySeparatorChar))
}

function Get-TruncatedAddonPayload([string]$Path) {
  $temp = [IO.DirectoryInfo]::new((Join-Path $Path 'temp'))
  try {
    if ($temp.Exists -and ($temp.EnumerateFileSystemInfos() | Select-Object -First 1)) { return }
    $meta = ([IO.File]::ReadAllText((Join-Path $Path 'meta')) | ConvertFrom-Json -ErrorAction Stop).meta
    if (@($meta.versions).Count -ne 1 -or [int]$meta.selectedRev -ne 0 -or
        !$meta.versions[0].version) { return }
    foreach ($file in $meta.versions[0].package.files) {
      $payload = Get-AddonPayloadPath $Path $file.name
      $size = [long]0
      if (!$payload -or ![long]::TryParse([string]$file.size, [ref]$size)) { continue }
      $local = [IO.FileInfo]::new($payload)
      if ($local.Exists -and $local.Length -lt $size) { return @{ actual = $local.Length; expected = $size } }
    }
  } catch { } # Unreadable metadata cannot establish a truncated package.
}

function Test-AddonFiles([string]$Path, $Files) {
  if (!$Files.Count) { return $false }
  foreach ($file in $Files) {
    $size = [long]0
    if (!$file -or !$file.name -or ![long]::TryParse([string]$file.size, [ref]$size) -or $size -lt 0) { return $false }
    $payload = Get-AddonPayloadPath $Path $file.name
    if (!$payload) { return $false }
    $local = [IO.FileInfo]::new($payload)
    if (!$local.Exists -or $local.Length -ne $size) { return $false }
  }
  $true
}

function Test-AddonComplete([string]$Path, [switch]$Fresh) {
  # Revalidate periodically because overwriting a payload does not change the directory timestamp.
  $dirTime = [IO.Directory]::GetLastWriteTimeUtc($Path).Ticks
  $meta = [IO.FileInfo]::new([IO.Path]::Combine($Path, 'meta'))
  $metaStamp = if ($meta.Exists) { "$($meta.LastWriteTimeUtc.Ticks)|$($meta.Length)" }
  $now = [datetime]::UtcNow
  if (!$script:exactCacheSweepAt -or $script:exactCacheSweepAt -le $now) {
    foreach ($key in @($script:exactCache.Keys)) {
      if ($script:exactCache[$key].expires -le $now) { $script:exactCache.Remove($key) }
    }
    $script:exactCacheSweepAt = $now.AddMinutes(1)
  }
  $c = $script:exactCache[$Path]
  if (!$Fresh -and $c -and $c.dir -eq $dirTime -and
      $c.meta -eq $metaStamp -and $now -lt $c.expires) { return $c.ok }
  $ok = $false
  if ($metaStamp) {
    try { $ok = Test-AddonFiles $Path @(Get-AddonPackageFiles $Path) }
    catch { $ok = $false }
  }
  $script:exactCache[$Path] = @{ dir = $dirTime; meta = $metaStamp; expires = $now.AddSeconds(30); ok = $ok }
  $ok
}

function Find-CompleteAlternateAddon([string]$Path) {
  # Called after Test-AddonComplete, so an alternate result shares the selected package's cache lifetime.
  $cached = $script:exactCache[$Path]
  if (!$cached) { return }
  if ($cached.ContainsKey('alternate')) { return $cached.alternate }
  $revision = $null
  if ($cached.meta) {
    try {
      $metadata = ([IO.File]::ReadAllText((Join-Path $Path 'meta')) | ConvertFrom-Json -ErrorAction Stop).meta
      $versions = @($metadata.versions)
      $selected = [int]$metadata.selectedRev
      for ($i = 0; $i -lt $versions.Count; $i++) {
        if ($i -ne $selected -and (Test-AddonFiles $Path @($versions[$i].package.files))) {
          $revision = $versions[$i]
          break
        }
      }
    } catch { }
  }
  $cached.alternate = $revision
  $revision
}

function Test-PartialDeleteTree([IO.DirectoryInfo]$Directory) {
  if ($Directory.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
  foreach ($child in $Directory.EnumerateFileSystemInfos()) {
    if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    if ($child -is [IO.DirectoryInfo] -and !(Test-PartialDeleteTree $child)) { return $false }
  }
  $true
}

function Initialize-AddonsLink([string]$Addons, [string]$ClientAddons, [string]$ConfigPath) {
  $lock = Lock-Engine 0
  if (!$lock) { return $false }
  try {
    $item = Get-Item -LiteralPath $Addons -Force -ErrorAction SilentlyContinue
    if ($item.LinkType) { return $true }
    $own = Get-OwnEngine $ConfigPath
    if ($null -eq $own -or @($own).Count) { return $false }
    [void][IO.Directory]::CreateDirectory($ClientAddons)
    [void][IO.Directory]::CreateDirectory((Split-Path $Addons -Parent))
    $backup = $null
    if ($item) {
      $ids = @{}
      $idPattern = '_([A-Fa-f0-9]{16})$'
      foreach ($dir in (Get-ChildItem -LiteralPath $ClientAddons -Directory -Force -ErrorAction Stop)) {
        if ($dir.Name -match $idPattern) { $ids[$Matches[1]] = $true }
      }
      $failed = @()
      foreach ($dir in (Get-ChildItem -LiteralPath $Addons -Force -ErrorAction Stop)) {
        $id = if ($dir.PSIsContainer -and $dir.Name -match $idPattern) { $Matches[1] }
        if (!$id -or $dir.LinkType -or $ids[$id]) { continue }
        $target = Join-Path $ClientAddons $dir.Name
        if (Test-Path -LiteralPath $target) { continue }
        if ([IO.Path]::GetPathRoot($dir.FullName) -eq [IO.Path]::GetPathRoot($target)) {
          try { [IO.Directory]::Move($dir.FullName, $target) }
          catch [IO.IOException] { $failed += $dir.Name; continue }
        } else {
          Move-Item -LiteralPath $dir.FullName -Destination $target -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $dir.FullName) {
          if (!(Get-ChildItem -LiteralPath $target -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
            Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
          }
          $failed += $dir.Name
        } else { $ids[$id] = $true }
      }
      if ($failed.Count) {
        Write-Host "Could not move these mods into the game addons folder: $($failed -join ', ')." -ForegroundColor Yellow
        return $false
      }
      $remaining = @(Get-ChildItem -LiteralPath $Addons -Force -ErrorAction Stop)
      if ($remaining | Where-Object { $_.PSIsContainer -and $_.Name -match $idPattern }) { return $false }
      if ($remaining.Count) {
        $backup = "$Addons-before-link-$([guid]::NewGuid().ToString('N'))"
        [IO.Directory]::Move($Addons, $backup)
      } else { [IO.Directory]::Delete($Addons) }
    }
    try {
      $linkType = if ($IsLinux) { 'SymbolicLink' } else { 'Junction' }
      New-Item -ItemType $linkType -Path $Addons -Target $ClientAddons -ErrorAction Stop | Out-Null
      return $true
    } catch {
      if ($backup -and !(Get-Item -LiteralPath $Addons -Force -ErrorAction SilentlyContinue)) {
        [IO.Directory]::Move($backup, $Addons)
      }
      Write-Host "Could not link the game addons folder: $($_.Exception.Message)" -ForegroundColor Yellow
      return $false
    }
  } catch {
    Write-Host "Could not move the addons into the game folder: $($_.Exception.Message)" -ForegroundColor Yellow
    return $false
  } finally { Unlock-Engine $lock }
}

function Get-InstalledVersion([string]$Directory) {
  # Reuse the revision until the metadata file's timestamp or length changes.
  if (-not $script:versionCache) { $script:versionCache = @{} }
  $metaPath = Join-Path $Directory 'meta'
  $file = [IO.FileInfo]::new($metaPath)
  if (-not $file.Exists) { return $null }
  $stamp = "$($file.LastWriteTimeUtc.Ticks)|$($file.Length)"
  $hit = $script:versionCache[$Directory]
  if ($hit -and $hit.stamp -eq $stamp) { return $hit.version }
  $version = $null
  try {
    $meta = ([IO.File]::ReadAllText($metaPath) | ConvertFrom-Json).meta
    $index = [int]$meta.selectedRev
    if ($index -ge 0 -and $index -lt $meta.versions.Count) { $version = [string]$meta.versions[$index].version }
  } catch { }
  $script:versionCache[$Directory] = @{ stamp = $stamp; version = $version }
  $version
}
