param([string]$Source = (Split-Path $PSScriptRoot -Parent))
$ErrorActionPreference = 'Stop'
$Source = (Resolve-Path -LiteralPath $Source).Path
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('rfmm-presets-' + [guid]::NewGuid().ToString('N'))
$data = Join-Path $fixture 'data'
$profile = Join-Path $fixture 'game'
$addons = Join-Path $profile 'addons'
$extra = Join-Path $fixture 'Local Mods'
$settings = Join-Path $profile 'profile/.save/app1874880_user1/settings'
$conf = Join-Path $settings 'ReforgerGameSettings.conf'
$base = '58D0FB3206B6F859'
$shared = 'AAAAAAAAAAAAAAAA'
$left = 'BBBBBBBBBBBBBBBB'
$right = 'CCCCCCCCCCCCCCCC'
$root = 'DDDDDDDDDDDDDDDD'
$cycleA = 'EEEEEEEEEEEEEEEE'
$cycleB = 'FFFFFFFFFFFFFFFF'
$missing = 'ABABABABABABABAB'
$server = 'aaaaaaaa-0000-0000-0000-000000000000'

function Assert($Condition, [string]$Message) {
  if (!$Condition) { throw $Message }
  Write-Host "OK $Message"
}

function Write-Addon([string]$Path, [string]$Name, [string]$Id, [string[]]$Dependencies) {
  $folder = Join-Path $Path $Name
  [void][IO.Directory]::CreateDirectory($folder)
  $declared = ($Dependencies | ForEach-Object { '  "' + $_ + '"' }) -join "`n"
  [IO.File]::WriteAllText((Join-Path $folder 'addon.gproj'), "GameProject {`n GUID `"$Id`"`n TITLE `"$Name`"`n Dependencies {`n$declared`n }`n}")
  [IO.File]::WriteAllText((Join-Path $folder 'data.pak'), 'fixture')
}

function Ask([string]$Path, [string]$Method = 'GET') {
  $worker.StandardInput.WriteLine((@{ path = $Path; method = $Method } | ConvertTo-Json -Compress))
  $logs = @()
  do {
    $read = $worker.StandardOutput.ReadLineAsync()
    if (!$read.Wait(25000) -or $null -eq $read.Result) { throw "Preset worker did not reply: $($logs -join ' | ')" }
    $line = $read.Result
    $logs += $line
  } until ($line.StartsWith('RFMM '))
  $reply = $line.Substring(5) | ConvertFrom-Json
  @{ status = $reply.status; json = $reply.body | ConvertFrom-Json }
}

function Edit-Preset([string]$Action, [string]$Extra = '', [switch]$ExpectError) {
  $id = if ($preset) { $preset.id } else { '' }
  $rev = if ($preset) { $preset.revision } else { '' }
  $reply = Ask "/edit-preset?action=$Action&t=$token&id=$id&revision=$rev$Extra" 'POST'
  if (!$ExpectError -and $reply.status -ne 200) { throw "Preset $Action failed: $($reply.json.error)" }
  $reply
}

$worker = $null
try {
  foreach ($path in $addons,$extra,$data,$settings) { [void][IO.Directory]::CreateDirectory($path) }
  Write-Addon $addons 'Shared library' $shared @($base, '6566A2D70498DA6B')
  Write-Addon $addons 'Left patch' $left @($shared)
  Write-Addon $addons 'Right patch' $right @($shared)
  Write-Addon $extra 'Local pack' $root @($left,$right)
  Write-Addon $extra 'Cycle A' $cycleA @($cycleB)
  Write-Addon $extra 'Cycle B' $cycleB @($cycleA)
  $config = @'
GameUserSettings {
 SCR_WorkshopAddonManagerPresetStorage SCR_WorkshopAddonManagerPresetStorage "{6AEA4081FE80EE32}" {
  m_aPresets {
   SCR_WorkshopAddonPreset "{1000000000000001}" {
    m_sName "Existing preset"
   }
  }
 }
}
'@
  [IO.File]::WriteAllText($conf, $config)
  $tracked = @{ servers = @(@{ id = $server; name = 'Test server'; mods = @(@{ id = $root; name = 'Local pack from server' }, @{ id = $missing; name = 'Missing Workshop item'; version = '2.0.0' }) }) }
  [IO.File]::WriteAllText((Join-Path $data 'batch1-servers.json'), ($tracked | ConvertTo-Json -Depth 6))

  $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
  $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + (Join-Path $Source 'download-web.ps1') + '" -Desktop -NoHelpers'
  $start.UseShellExecute = $false
  $start.CreateNoWindow = $true
  $start.RedirectStandardInput = $true
  $start.RedirectStandardOutput = $true
  $start.StandardOutputEncoding = [Text.Encoding]::UTF8
  $start.EnvironmentVariables['RFMM_DATA'] = $data
  $start.EnvironmentVariables['RFMM_HOME'] = Join-Path $fixture 'engine'
  $start.EnvironmentVariables['RFMM_GAME_PROFILE'] = $profile
  $start.EnvironmentVariables['RFMM_DESKTOP_SESSION_TOKEN'] = '0123456789abcdef0123456789abcdef'
  $start.EnvironmentVariables.Remove('RFMM_DOWNLOAD_ROOT')
  $worker = [Diagnostics.Process]::Start($start)
  $token = $start.EnvironmentVariables['RFMM_DESKTOP_SESSION_TOKEN']

  Assert ((Ask '/edit-preset?action=create&name=Ignored' 'POST').status -eq 403) 'Preset writes require the desktop token'
  Assert ((Ask '/custom-presets').json.presets.Count -eq 0) 'An empty store opens'
  $preset = (Edit-Preset 'create' '&name=My%20loadout').json.preset
  $picker = Ask "/choose-preset-folder?id=$($preset.id)&revision=$($preset.revision)&t=$token" 'POST'
  Assert ($picker.status -eq 200 -and $picker.json.folder -eq $addons) 'The folder picker starts in the active game addons folder'
  $preset = (Edit-Preset 'folder' ('&folder=' + [uri]::EscapeDataString($extra))).json.preset
  Assert ($root -in $preset.installed.id) 'Packed local mods without Workshop metadata appear in the editor'
  $preset = (Edit-Preset 'add' "&mod=$root").json.preset
  Assert (($preset.mods.id -join ',') -ceq "$shared,$left,$right,$root") 'Downloadable dependencies load once and built-in Rally content is excluded'
  Assert (@($preset.mods | Where-Object explicit).Count -eq 1) 'Automatically loaded dependencies are distinguished from selected mods'
  $launchFixture = $preset.mods | ForEach-Object { [pscustomobject]@{ id = $_.id; installed = $true } }
  . (Join-Path $Source 'state.ps1')
  . (Join-Path $Source 'preset-manager.ps1')
  $pinned = @([pscustomobject]@{ id = $root; name = 'Pinned pack'; version = '2.0.0'; source = 'server' })
  $wrongVersion = @{}
  $wrongVersion[$root] = @{ known = $true; version = '1.0.0'; dependencies = @($left) }
  $pinnedGraph = Get-PresetGraph $pinned $wrongVersion @()
  Assert ($pinnedGraph.rows.Count -eq 1 -and $pinnedGraph.rows[0].requiredVersion -eq '2.0.0' -and
    @((Get-PresetMissingMods $pinnedGraph)).Count -eq 1) 'A pinned mod never inherits dependencies from the wrong installed version'
  $launchInventory = @{}; foreach ($mod in $launchFixture) { $launchInventory[$mod.id] = @{ directory = Join-Path $extra $mod.id } }
  $DsProfile = $addons
  $launch = @(Get-PresetLaunchArguments @{ rows = @($launchFixture) } $launchInventory)
  Assert ($launch[3] -ceq "$shared,$left,$right,$root" -and $launch[4] -eq '-addonsDir' -and $launch[5].Contains('Local Mods')) 'Steam receives the addon order and the extra path with spaces as one argument'
  $previousDownloadRoot = $env:RFMM_DOWNLOAD_ROOT
  try {
    $env:RFMM_DOWNLOAD_ROOT = Join-Path $fixture 'Custom Downloads'
    $launch = @(Get-PresetLaunchArguments @{ rows = @($launchFixture) } $launchInventory)
    Assert ($launch[6] -eq '-addonDownloadDir' -and $launch[7].EndsWith('Custom Downloads')) 'Preset launches use the configured Workshop download location'
  } finally { $env:RFMM_DOWNLOAD_ROOT = $previousDownloadRoot }
  $export = Edit-Preset 'export'
  $preset = $export.json.preset
  $saved = [IO.File]::ReadAllText($conf)
  Assert ($saved -match 'My loadout' -and $saved -match 'Existing preset' -and $saved.IndexOf($shared) -lt $saved.IndexOf($root)) 'Native export preserves existing presets and dependency order'
  $preset = (Edit-Preset 'rename' '&name=Renamed%20loadout').json.preset
  $preset = (Edit-Preset 'export').json.preset
  $saved = [IO.File]::ReadAllText($conf)
  Assert ($saved -match 'Renamed loadout' -and $saved -notmatch 'My loadout' -and [regex]::Matches($saved, 'SCR_WorkshopAddonPreset "').Count -eq 2) 'Re-export after a rename updates the existing native entry'
  Assert ((Edit-Preset 'create' '&name=RENAMED%20loadout' -ExpectError).json.error -match 'already') 'Duplicate manager names are rejected'
  $preset = (Edit-Preset 'add' "&mod=$right").json.preset
  $plan = (Edit-Preset 'remove-preview' "&mod=$root").json
  Assert (($plan.affected.id -join ',') -eq "$left,$root") 'Removing a mod disables only its orphan dependencies'
  Assert ((Edit-Preset 'remove' "&mod=$root&key=stale" -ExpectError).status -ne 200) 'A stale removal preview cannot change the preset'
  $preset = (Edit-Preset 'remove' "&mod=$root&key=$($plan.key)").json.preset
  Assert (($preset.mods.id -join ',') -eq "$shared,$right") 'A selected mod retains the shared dependency it needs'
  $plan = (Edit-Preset 'remove-preview' "&mod=$shared").json
  Assert ($right -in $plan.affected.id) 'Disabling a dependency warns about mods that require it'
  $preset = (Edit-Preset 'remove' "&mod=$shared&key=$($plan.key)").json.preset
  Assert ($preset.mods.Count -eq 0) 'Confirmed removal disables the dependents'
  $preset = (Edit-Preset 'export').json.preset
  Assert ([IO.File]::ReadAllText($conf) -notmatch 'm_sGuid') 'An empty preset can clear all mods from its game entry'
  $preset = (Edit-Preset 'add' "&mod=$cycleA").json.preset
  Assert ($preset.cycles -and $preset.mods.Count -eq 2 -and (Edit-Preset 'export' -ExpectError).json.error -match 'circular') 'Circular dependencies terminate and block native export'
  $preset = (Edit-Preset 'create' "&server=$server").json.preset
  Assert ($preset.name -eq 'Test server' -and $preset.serverId -eq $server -and $missing -in $preset.mods.id) 'A tracked server can be copied with its missing mods and version requirements'
  $preset = (Edit-Preset 'folder' ('&folder=' + [uri]::EscapeDataString($extra))).json.preset
  $copiedMod = $preset.mods | Where-Object id -eq $root
  Assert ($copiedMod.installed -and $copiedMod.name -eq 'Local pack from server') 'An installed server mod keeps its server display name'
  $saved = Edit-Preset 'export'
  $preset = $saved.json.preset
  Assert ($saved.json.msg -match 'before playing' -and ([IO.File]::ReadAllText($conf)).Contains('m_sGuid "' + $missing + '"')) 'A missing Workshop mod does not prevent saving its ID to the game'
  Assert ((Edit-Preset 'play' -ExpectError).json.error -match 'Install the missing') 'Playing still requires the actual mod files'
  $preset = (Edit-Preset 'create' '&name=Existing%20preset').json.preset
  Assert ((Edit-Preset 'export' -ExpectError).json.error -match 'already') 'Export protects an independently created game preset'
  $null = Edit-Preset 'delete'
  Assert ((Ask '/custom-presets').json.presets.Count -eq 2) 'Deleting a preset removes just that saved entry'
  Assert ((Get-ChildItem -LiteralPath $settings -Filter '*.tmp').Count -eq 0) 'Native writes leave no temporary settings files'
} finally {
  if ($worker) {
    $worker.StandardInput.Close()
    if (!$worker.WaitForExit(3000)) { $worker.Kill(); $worker.WaitForExit() }
    $worker.Dispose()
  }
  if ([IO.Directory]::Exists($fixture)) { [IO.Directory]::Delete($fixture, $true) }
}
