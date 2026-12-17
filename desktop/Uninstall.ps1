$ErrorActionPreference = 'Stop'

function Test-InFolder([string]$Path, [string]$Folder) {
  $comparison = [StringComparison]::OrdinalIgnoreCase
  $Path.Equals($Folder, $comparison) -or $Path.StartsWith($Folder.TrimEnd('\') + '\', $comparison)
}

function Assert-PhysicalParents([string]$Path) {
  for ($parent = [IO.Directory]::GetParent($Path); $parent; $parent = $parent.Parent) {
    if ($parent.Exists -and ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "Uninstall stopped at a linked parent folder: $($parent.FullName)"
    }
  }
}

function Remove-DownloaderPath([string]$Path) {
  $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  if (!$item) { return }
  if ($item.PSIsContainer) {
    if (!($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      foreach ($child in (Get-ChildItem -LiteralPath $item.FullName -Force)) {
        Remove-DownloaderPath $child.FullName
      }
    }
    [IO.Directory]::Delete($item.FullName)
  } else {
    Remove-Item -LiteralPath $item.FullName -Force
  }
}

function Remove-DownloaderInstallation([string]$Root, [string]$Local, [string]$Executable, [string[]]$GameProfiles,
    [switch]$Engine, [string]$DataFolder, [string]$StandaloneEngine) {
  $Root = [IO.Path]::GetFullPath($Root)
  $Local = [IO.Path]::GetFullPath($Local)
  if ($Root -eq [IO.Path]::GetPathRoot($Root) -or $Local -eq [IO.Path]::GetPathRoot($Local)) { throw 'Select a downloader folder below the drive root.' }
  $Root = $Root.TrimEnd('\')
  $Local = $Local.TrimEnd('\')
  $Executable = [IO.Path]::GetFullPath($Executable)
  $data = if ($DataFolder) { [IO.Path]::GetFullPath($DataFolder) } else { Join-Path $Root 'data' }
  $targets = @(
    (Join-Path $Local 'app'), (Join-Path $Local 'webview'), (Join-Path $Local 'desktop.log'),
    (Join-Path $Local 'desktop.log.1'), (Join-Path $Local 'download-location.txt'),
    (Join-Path $Local 'engine-setup.log'), (Join-Path $Local 'engine-setup.log.1'), (Join-Path $Local 'skipped-app-update.txt'),
    $Executable, "$Executable.update"
  )
  if (Test-Path -LiteralPath (Join-Path $data 'batch1-serverconfig.json') -PathType Leaf) {
    $targets += Join-Path $Root 'serverprofile'
    $ownedNames = @('actions.log', 'batch1-serverconfig.json', 'batch1-serverconfig.json.priority.json', 'batch1-servers.json', 'batch1-sizes.json', 'custom-presets.json', 'mod-locks.json',
      'desktop-owner.json', 'desktop-token.json', 'download-folder.json', 'game-client.json', 'server-collection.json', 'engine-error.log', 'engine-output.log', 'engine-location.txt', 'skip-engine-setup.flag', 'mod-update-available.json',
      'mod-update-batch.json', 'paused.flag', 'preset-scenarios.log', 'queue-revision.txt', 'redownload.json',
      'skipped.json', 'update-progress.json', 'verify.json', 'queue-blocked.flag', 'watchdog-error.log', 'watchdog-output.log', 'watchdog.log')
    $ownedData = @((Get-ChildItem -LiteralPath $data -File -Force) | Where-Object {
      $_.Name -in $ownedNames -or $_.Name -match '^job-[0-9a-f]+\.json$' -or
        ($_.Name -replace '\.(?:corrupt-[0-9-]+(?:-[a-f0-9]{8})?|[a-f0-9]{32}\.tmp)$', '') -in $ownedNames
    })
    $targets += $ownedData.FullName
  }
  if ($Engine) {
    $managed = Join-Path $Root 'armar-server'
    $steamcmd = Join-Path $Root 'steamcmd'
    if (Test-Path -LiteralPath (Join-Path $managed 'ArmaReforgerServer.exe') -PathType Leaf) { $targets += $managed }
    if (Test-Path -LiteralPath (Join-Path $steamcmd 'steamcmd.exe') -PathType Leaf) { $targets += $steamcmd }
    if ($StandaloneEngine) {
      $serverExe = [IO.Path]::GetFullPath($StandaloneEngine)
      $server = [IO.Path]::GetDirectoryName($serverExe)
      if ($StandaloneEngine -notmatch '^[A-Za-z]:[\\/]' -or [IO.Path]::GetFileName($serverExe) -ne 'ArmaReforgerServer.exe' -or
          $serverExe -match '[\\/]steamapps[\\/]common[\\/]' -or $server -eq [IO.Path]::GetPathRoot($server)) {
        throw 'The selected folder is not a standalone dedicated server installation.'
      }
      $windows = [Environment]::GetFolderPath('Windows')
      if ($windows -and (Test-InFolder $server $windows)) { throw "The server folder is in the Windows system folder: $windows" }
      $user = [Environment]::GetFolderPath('UserProfile')
      $downloads = if ($user) { Join-Path $user 'Downloads' }
      foreach ($folder in @($Local, $user, $windows, $downloads, [Environment]::GetFolderPath('DesktopDirectory'),
          [Environment]::GetFolderPath('MyDocuments'), [Environment]::GetFolderPath('CommonApplicationData'),
          [Environment]::GetFolderPath('ProgramFiles'), [Environment]::GetFolderPath('ProgramFilesX86'))) {
        if ($folder -and (Test-InFolder $folder $server)) { throw "The server folder overlaps a system or user folder: $folder" }
      }
      if ($server -ne $Root -and (Test-InFolder $Root $server)) { throw 'The server folder contains the downloader folder.' }
      foreach ($file in @($serverExe, (Join-Path $server 'addons/core/core.gproj'),
          (Join-Path $server 'addons/data/ArmaReforger.gproj'), (Join-Path $server 'addons/data/data.pak'))) {
        Assert-PhysicalParents $file
        $item = Get-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
        if (!$item -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
          throw "Could not verify the selected server install: $server"
        }
      }
      if (!(Test-EngineInstallation $serverExe)) { throw "Could not verify the selected server install: $server" }
      foreach ($client in 'ArmaReforger.exe','ArmaReforgerSteam.exe') {
        if (Test-Path -LiteralPath (Join-Path $server $client)) { throw 'The selected server folder also contains the playable game.' }
      }
      if (Get-Process -Name ArmaReforgerServer -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $serverExe }) {
        throw 'Close the selected dedicated server before uninstalling it.'
      }
      foreach ($entry in 'game-client.json','download-folder.json','desktop-token.json','custom-presets.json') {
        $file = Join-Path $data $entry
        if (!(Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        $value = [IO.File]::ReadAllText($file) | ConvertFrom-Json
        if ($value.executable) { $GameProfiles += [IO.Path]::GetDirectoryName($value.executable) }
        if ($value.root) { $GameProfiles += Join-Path $value.root 'addons' }
        if ($value.downloadRoot) { $GameProfiles += Join-Path $value.downloadRoot 'addons' }
        $GameProfiles += @($value.presets | ForEach-Object { $_.folder } | Where-Object { $_ })
      }
      foreach ($game in $GameProfiles) {
        if ($game) { Assert-PhysicalParents (Join-Path $game 'rfmm-uninstall-check') }
      }
      $targets = @($server) + $targets
    }
  }

  foreach ($path in ($targets | Where-Object { $_ })) {
    Assert-PhysicalParents $path
    foreach ($game in $GameProfiles) {
      if (!$game) { continue }
      $game = [IO.Path]::GetFullPath($game).TrimEnd('\')
      if ((Test-InFolder $path $game) -or (Test-InFolder $game $path)) {
        throw "Uninstall would overlap a game folder: $game"
      }
    }
  }
  foreach ($path in ($targets | Where-Object { $_ })) {
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while ($true) {
      try { Remove-DownloaderPath $path; break }
      catch [IO.IOException] {
        if ([DateTime]::UtcNow -ge $deadline) { throw }
        Start-Sleep -Milliseconds 250
      }
    }
  }
  $standardData = Join-Path $Root 'data'
  if ($data -eq $standardData -and [IO.Directory]::Exists($data) -and
      !((Get-Item -LiteralPath $data -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -and
      !(Get-ChildItem -LiteralPath $data -Force | Select-Object -First 1)) { [IO.Directory]::Delete($data) }
  $defaultRoot = Join-Path $Local 'downloads'
  if ($Root -eq $defaultRoot -and [IO.Directory]::Exists($Root) -and
      !(Get-ChildItem -LiteralPath $Root -Force | Select-Object -First 1)) { [IO.Directory]::Delete($Root) }
  if ([IO.Directory]::Exists($Local) -and
      !(Get-ChildItem -LiteralPath $Local -Force | Select-Object -First 1)) { [IO.Directory]::Delete($Local) }
}

if ($MyInvocation.InvocationName -eq '.') { return }
try {
  $owner = Get-Process -Id ([int]$env:RFMM_UNINSTALL_PARENT) -ErrorAction SilentlyContinue
  if ($owner -and !$owner.WaitForExit(60000)) { throw 'The downloader is still open.' }
  $profiles = @((Join-Path ([Environment]::GetFolderPath('MyDocuments', 'DoNotVerify')) 'My Games/ArmaReforger'), $env:RFMM_UNINSTALL_GAME_PROFILE)
  $local = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Reforger Mod Downloader'
  $root = $env:RFMM_UNINSTALL_ROOT
  if ($env:RFMM_UNINSTALL_STANDALONE_ENGINE) { . (Join-Path $env:RFMM_UNINSTALL_RUNTIME 'state.ps1') }
  Remove-DownloaderInstallation $root $local $env:RFMM_UNINSTALL_EXE $profiles -Engine:($env:RFMM_UNINSTALL_ENGINE -eq '1') `
    -DataFolder $env:RFMM_UNINSTALL_DATA -StandaloneEngine $env:RFMM_UNINSTALL_STANDALONE_ENGINE
} catch {
  Add-Type -AssemblyName System.Windows.Forms
  [void][Windows.Forms.MessageBox]::Show("Uninstall could not finish. $($_.Exception.Message)", 'Uninstall', 'OK', 'Warning')
  exit 1
} finally {
  Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
}
