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
    m_aAddonsMeta {
     SCR_WorkshopAddonPresetAddonMeta "{2000000000000001}" {
      m_sGuid "1234567890ABCDEF"
      m_sName "Original game addon"
     }
    }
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
  $clean = (Ask '/custom-presets').json
  Assert ($clean.presets.Count -eq 0 -and !$clean.PSObject.Properties['warning']) 'Opening a clean preset list returns no recovery warning'
  $brokenStore = Join-Path $data 'custom-presets.json'
  [IO.File]::WriteAllText($brokenStore, '{"presets":[')
  $recovered = (Ask '/custom-presets').json
  $backupStore = @(Get-ChildItem -LiteralPath $data -Filter 'custom-presets.json.corrupt-*')
  Assert ($recovered.presets.Count -eq 0 -and $recovered.warning -is [string] -and $recovered.warning -and $backupStore.Count -eq 1 -and
    [IO.File]::ReadAllText($backupStore[0].FullName) -ceq '{"presets":[') 'Invalid saved presets are backed up and reported before opening an empty list'
  $preset = (Edit-Preset 'create' '&name=My%20loadout').json.preset
  $picker = Ask "/choose-preset-folder?id=$($preset.id)&revision=$($preset.revision)&t=$token" 'POST'
  Assert ($picker.status -eq 200 -and $picker.json.folder -eq $addons) 'The folder picker starts in the active game addons folder'
  $preset = (Edit-Preset 'folder' ('&folder=' + [uri]::EscapeDataString($extra))).json.preset
  Assert ($root -in $preset.installed.id) 'Packed local mods without Workshop metadata appear in the editor'
  $preset = (Edit-Preset 'add' "&mod=$root").json.preset
  Assert (($preset.mods.id -join ',') -ceq "$shared,$left,$right,$root") 'Downloadable dependencies load once and built-in Rally content is excluded'
  Assert (@($preset.mods | Where-Object explicit).Count -eq 1) 'Automatically loaded dependencies are distinguished from selected mods'
  $preset = (Edit-Preset 'lock' '&locked=true').json.preset
  Assert ($preset.locked -and (Edit-Preset 'delete' -ExpectError).json.error -match 'Unlock' -and
    (Edit-Preset 'remove-preview' "&mod=$root" -ExpectError).json.error -match 'Unlock') 'A locked preset rejects deletion and changes to its mod list'
  Assert ((Ask '/servers').json.listProtectedMods -contains $shared) 'Library protection includes the locked preset dependency'
  Assert ((Ask "/delete-unprotected-mods?t=$token").status -eq 405 -and
    (Ask '/delete-unprotected-mods' 'POST').status -eq 403) 'Bulk deletion requires a tokened POST'
  $loose = Join-Path $addons 'Loose_ABCDEF1234567890'
  $keep = Join-Path $addons 'Keep_ABCDEF1234567891'
  $protectedCopy = Join-Path $addons "Copy_$shared"
  foreach ($directory in $loose,$keep,$protectedCopy) { [void][IO.Directory]::CreateDirectory($directory) }
  Write-Addon $addons 'Local mod without an ID suffix' 'ABCDEF1234567892' @()
  $null = Ask "/lock-mod?id=ABCDEF1234567891&locked=true&t=$token" 'POST'
  $route = "/delete-unprotected-mods?t=$token"
  $preview = (Ask "$route&preview=1" 'POST').json
  Assert ($preview.key -and $preview.folders.Count -eq 2 -and $preview.queue.Count -eq 0 -and
    (Test-Path -LiteralPath $loose)) 'Preview lists the folders without deleting them'
  $null = Ask "/lock-mod?id=ABCDEF1234567891&locked=false&t=$token" 'POST'
  Assert ((Ask "$route&key=$($preview.key)" 'POST').json.error -match 'changed' -and
    (Test-Path -LiteralPath $keep) -and (Test-Path -LiteralPath $loose)) 'An intervening unlock invalidates confirmation before any deletion'
  $null = Ask "/lock-mod?id=ABCDEF1234567891&locked=true&t=$token" 'POST'
  $cleanup = Ask "$route&key=$($preview.key)" 'POST'
  Assert ($cleanup.status -eq 200 -and $cleanup.json.msg -match 'Removed 2 addon folders' -and
    !(Test-Path -LiteralPath $loose) -and (Test-Path -LiteralPath $keep) -and
    !(Test-Path -LiteralPath (Join-Path $addons 'Local mod without an ID suffix')) -and
    (Test-Path -LiteralPath $protectedCopy) -and (Ask '/servers').json.lockedMods -contains 'ABCDEF1234567891') 'Bulk deletion preserves individual locks and overlapping preset dependencies'
  $preview = (Ask "$route&preview=1" 'POST').json
  Assert ((Ask "$route&key=$($preview.key)" 'POST').json.msg -eq 'No unprotected mods to delete.') 'Repeating cleanup gives an explicit no-op result'
  $null = Ask "/lock-mod?id=ABCDEF1234567891&locked=false&t=$token" 'POST'
  $preset = (Edit-Preset 'lock' '&locked=false').json.preset
  Assert (!$preset.locked -and (Ask '/servers').json.listProtectedMods -notcontains $shared) 'Unlocking the preset removes its dependency protection'
  $launchFixture = $preset.mods | ForEach-Object { [pscustomobject]@{ id = $_.id; installed = $true } }
  . (Join-Path $Source 'state.ps1')
  . (Join-Path $Source 'preset-manager.ps1')
  & {
    function Get-Process {
      [pscustomobject]@{ ProcessName = 'ArmaReforgerServer' }
      [pscustomobject]@{ ProcessName = if ($IsLinux) { 'ArmaReforger.ex' } else { 'ArmaReforger.exe' } }
    }
    Assert ((Get-ReforgerClientProcess).ProcessName -in 'ArmaReforger.ex','ArmaReforger.exe') 'Running local clients are detected without mistaking the downloader engine for a client'
  }
  $pinned = @([pscustomobject]@{ id = $root; name = 'Pinned pack'; version = '2.0.0'; source = 'server' })
  $wrongVersion = @{}
  $wrongVersion[$root] = @{ known = $true; version = '1.0.0'; dependencies = @($left) }
  $pinnedGraph = Get-PresetGraph $pinned $wrongVersion @()
  Assert ($pinnedGraph.rows.Count -eq 2 -and @((Get-PresetMissingMods $pinnedGraph).id) -contains $left -and
    @((Get-PresetMissingMods $pinnedGraph).id) -notcontains $root) 'A saved version pin uses the installed mod and its dependencies'
  $launchInventory = @{}; foreach ($mod in $launchFixture) { $launchInventory[$mod.id] = @{ directory = Join-Path $extra $mod.id } }
  $DsProfile = $addons
  $launch = @(Get-PresetLaunchArguments @{ rows = @($launchFixture) } $launchInventory)
  Assert ($launch[3] -ceq "$shared,$left,$right,$root" -and $launch[4] -eq '-addonsDir' -and $launch[5].Contains('Local Mods')) 'Steam receives the addon order and the extra path with spaces as one argument'
  $manualLaunch = (Edit-Preset 'launch-options').json.arguments
  Assert ($manualLaunch.StartsWith('"-addons" "' + "$shared,$left,$right,$root" + '"') -and
    $manualLaunch.Contains('Local Mods"') -and
    $manualLaunch.Contains('"-profile"') -and $manualLaunch.Contains('"-addonDownloadDir"') -and
    !$manualLaunch.Contains('-applaunch')) 'Manual launch uses the same profile, download directory and dependency order without Steam'
  $previousDownloadRoot = $env:RFMM_DOWNLOAD_ROOT
  try {
    $env:RFMM_DOWNLOAD_ROOT = Join-Path $fixture 'Custom Downloads'
    $launch = @(Get-PresetLaunchArguments @{ rows = @($launchFixture) } $launchInventory)
    Assert ($launch[6] -eq '-addonDownloadDir' -and $launch[7].EndsWith('Custom Downloads')) 'Preset launches use the configured Workshop download location'
    $env:RFMM_DOWNLOAD_ROOT = Join-Path $fixture 'Custom, Downloads'
    $activeAddon = @{ directory = Join-Path $env:RFMM_DOWNLOAD_ROOT "addons/$shared" }
    $single = @{}; $single[$shared] = $activeAddon
    $localLaunch = @(Get-PresetLaunchArguments @{ rows = @($launchFixture | Where-Object id -eq $shared) } $single -Local)
    Assert ($localLaunch[-1].EndsWith('Custom, Downloads') -and $localLaunch -notcontains '-addonsDir') 'The active download folder with a comma is used as a single path'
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
  Assert ([regex]::Matches([IO.File]::ReadAllText($conf), 'm_sGuid ').Count -eq 1) 'An empty preset clears its own mods and preserves the existing game preset'
  $preset = (Edit-Preset 'add' "&mod=$cycleA").json.preset
  Assert ($preset.cycles -and $preset.mods.Count -eq 2 -and (Edit-Preset 'export' -ExpectError).json.error -match 'circular') 'Circular dependencies terminate and block native export'
  $preset = (Edit-Preset 'create' "&server=$server").json.preset
  Assert ($preset.name -eq 'Test server' -and $preset.serverId -eq $server -and $missing -in $preset.mods.id) 'A tracked server can be copied with its missing mods'
  $preset = (Edit-Preset 'folder' ('&folder=' + [uri]::EscapeDataString($extra))).json.preset
  $copiedMod = $preset.mods | Where-Object id -eq $root
  Assert ($copiedMod.installed -and $copiedMod.name -eq 'Local pack from server') 'An installed server mod keeps its server display name'
  $saved = Edit-Preset 'export'
  $preset = $saved.json.preset
  Assert ($saved.json.msg -match 'before playing' -and ([IO.File]::ReadAllText($conf)).Contains('m_sGuid "' + $missing + '"')) 'A missing Workshop mod does not prevent saving its ID to the game'
  Assert ((Edit-Preset 'play' -ExpectError).json.error -match 'Install the missing') 'Playing still requires the actual mod files'
  $preset = (Edit-Preset 'create' '&name=Existing%20preset').json.preset
  $preset = (Edit-Preset 'add' "&mod=$shared").json.preset
  $before = [IO.File]::ReadAllText($conf)
  $saved = Edit-Preset 'export'
  $preset = $saved.json.preset
  $after = [IO.File]::ReadAllText($conf)
  Assert ($saved.json.msg -match 'updated' -and $after -match 'SCR_WorkshopAddonPreset "\{1000000000000001\}"' -and
    $after -notmatch 'Original game addon' -and $after.Contains('m_sGuid "' + $shared + '"') -and
    [regex]::Matches($after, 'm_sName "Existing preset"').Count -eq 1 -and $after -match 'Test server') 'Same-name export replaces a native preset in place and preserves unrelated entries'
  Assert (@(Get-ChildItem -LiteralPath $settings -Filter 'ReforgerGameSettings.conf.bak-*' |
    Where-Object { [IO.File]::ReadAllText($_.FullName) -ceq $before }).Count -ge 1) 'Overwriting a native preset keeps the previous settings in a backup'
  $renameConf = Join-Path $fixture 'Rename test.conf'
  [IO.File]::WriteAllText($renameConf, $after)
  $exportArgs = @{ ModList = @(@{ id = $shared; name = 'Shared library' }); PresetId = '1234567890abcdef1234567890abcdef'; ConfPath = $renameConf; Summary = $true }
  $null = & (Join-Path $Source 'make-preset.ps1') @exportArgs -Name 'Earlier export'
  $null = & (Join-Path $Source 'make-preset.ps1') @exportArgs -Name 'Existing preset' -PreviousName 'Earlier export'
  $renamed = [IO.File]::ReadAllText($renameConf)
  Assert ($renamed -notmatch 'Earlier export' -and [regex]::Matches($renamed, 'm_sName "Existing preset"').Count -eq 1 -and
    $renamed -match 'SCR_WorkshopAddonPreset "\{1000000000000001\}"' -and $renamed -match 'Test server') 'Renaming onto an existing game preset replaces it and clears the earlier export'
  $null = Edit-Preset 'delete'
  Assert ((Ask '/custom-presets').json.presets.Count -eq 2) 'Deleting a preset removes just that saved entry'
  Assert ((Get-ChildItem -LiteralPath $settings -Filter '*.tmp').Count -eq 0) 'Native writes leave no temporary settings files'

  . (Join-Path $Source 'dashboard-core.ps1')
  $ServerCollectionFile = Join-Path $data 'server-collection.json'
  $serverList = $tracked.servers
  $serverState = @{ id = $server; name = 'Test server'; online = $true; joinable = $true
    host = '192.0.2.4'; port = 2001; directJoinCode = '0123456789' }
  function Invoke-WorkshopApi { @{ server = $serverState } }
  $direct = (Get-LibraryJoin $server -Local).directJoin
  Assert ($direct.code -ceq '0123456789' -and $direct.address -eq '192.0.2.4' -and $direct.port -eq '2001') 'Direct Join returns the code, IP address and port as separate fields without a Steam invite'
  $serverState.host = '2001:db8::4'; $serverState.directJoinCode = 'invalid'
  $direct = (Get-LibraryJoin $server -Local).directJoin | ConvertTo-Json | ConvertFrom-Json
  Assert ($direct.name -eq 'Test server' -and $direct.code -ceq '' -and $direct.address -ceq '' -and $direct.port -ceq '') 'Invalid join details fall back to the server name'

  $oldProfile = $env:RFMM_GAME_PROFILE
  $env:RFMM_GAME_PROFILE = $profile
  $oldData = $env:RFMM_DATA
  $env:RFMM_DATA = $data
  try {
    $localDirectory = Join-Path $extra 'Local pack'
    $scenarioPath = 'Missions/ProceduralCombat_Arland.conf'
    $scenarioId = '{7D69C49ABD9B239E}' + $scenarioPath
    $index = [byte[]]([byte[]]::new(65531) + [Text.Encoding]::ASCII.GetBytes($scenarioPath) + [byte[]]::new(7) +
      [BitConverter]::GetBytes([Convert]::ToUInt64('7D69C49ABD9B239E', 16)))
    [IO.File]::WriteAllBytes((Join-Path $localDirectory 'resourceDatabase.rdb'), $index)
    $metaPath = Join-Path $localDirectory 'meta'
    $metadata = @{ meta = @{ id = $root; selectedRev = 1; versions = @(
      @{ version = '1.0.0'; scenarios = @() }, @{ version = '1.92.7'; published = '2025-03-01T12:45:00+02:00'; precise = 9007199254740993 }
    ) } } | ConvertTo-Json -Depth 7
    [IO.File]::WriteAllText($metaPath, $metadata)
    $catalog = @{ props = @{ pageProps = @{
      asset = @{ id = $root; currentVersionNumber = '1.92.7' }
      assetVersionDetail = @{ scenarios = @(
        @{ gameId = $scenarioId; name = 'Procedural Combat - Arland'; authorName = 'Hushmodee'; playerCount = 6 },
        @{ gameId = '{673D8A05197B13E6}Missions/ProceduralCombat_Cain.conf'; name = 'Missing payload' }
      ) }
    } } }
    function Invoke-WebRequest { @{ Content = '<script id="__NEXT_DATA__">' + ($catalog | ConvertTo-Json -Depth 9 -Compress) + '</script>' } }
    $savedPreset = (Get-PresetStore).presets | Where-Object serverId -eq $server
    $query = @{ action = 'export'; id = $savedPreset.id; revision = $savedPreset.revision }
    $catalog.props.pageProps.asset.id = $missing
    $result = Invoke-CustomPreset $query
    Assert ($result.msg -match "Couldn't check scenarios" -and [IO.File]::ReadAllText($metaPath) -ceq $metadata) 'Game export rejects an unrelated Workshop catalog and preserves local metadata'
    $catalog.props.pageProps.asset.id = $root
    $catalog.props.pageProps.asset.currentVersionNumber = '2.0.0'
    $query.revision = $result.preset.revision
    $result = Invoke-CustomPreset $query
    $repaired = ([IO.File]::ReadAllText($metaPath) | ConvertFrom-Json).meta.versions
    Assert ($repaired[1].scenarios.Count -eq 1 -and $repaired[1].scenarios[0].gameId -ceq $scenarioId -and
      $repaired[0].scenarios.Count -eq 0 -and [IO.File]::ReadAllText("$metaPath.before-preset-scenarios") -ceq $metadata) 'Custom preset export restores only installed missions on the selected revision and backs up the catalog'
    Assert ([IO.File]::ReadAllText($metaPath).Contains('"published":"2025-03-01T12:45:00+02:00"') -and
      $repaired[1].precise -eq 9007199254740993) 'Scenario repair preserves timestamp strings and large integers'
    $query.revision = $result.preset.revision
    [void](Invoke-CustomPreset $query)
    Assert ([IO.File]::ReadAllText("$metaPath.before-preset-scenarios") -ceq $metadata) 'Preparing the same catalog again leaves its backup intact'
    $catalog.props.pageProps.asset.currentVersionNumber = '1.92.7'
    [IO.File]::WriteAllText($metaPath, $metadata)
    $query.revision = (Get-PresetStore).presets.Where({ $_.id -eq $query.id })[0].revision
    $result = Invoke-CustomPreset $query
    Assert ($result.msg -match "Couldn't check scenarios") 'An official mission missing from the installed index is reported'
    $catalog.props.pageProps.assetVersionDetail.scenarios = @($catalog.props.pageProps.assetVersionDetail.scenarios[0])
    $incomplete = $metadata | ConvertFrom-Json
    $incomplete.meta.versions[1] | Add-Member -NotePropertyName package -NotePropertyValue @{
      files = @(@{ name = 'missing.pak'; size = 42 })
    }
    $incompleteJson = $incomplete | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText($metaPath, $incompleteJson)
    $checked = Sync-PresetScenarioCatalogs @(@{ id = $root; name = 'Local pack' }) @{ $root = $localDirectory } -Summary
    Assert ($checked.warning -and [IO.File]::ReadAllText($metaPath) -ceq $incompleteJson) 'Scenario repair leaves an incomplete selected revision untouched'
    [IO.File]::WriteAllText($metaPath, $metadata)
    $inventory = Get-PresetInventory $extra
    $graph = Get-PresetGraph @(@{ id = $root }) $inventory @()
    $script:localGameExecutable = 'fixture'
    function Start-LocalReforger([string[]]$GameArguments) {
      $catalogAtLaunch = ([IO.File]::ReadAllText($metaPath) | ConvertFrom-Json).meta.versions[1].scenarios
      if ($GameArguments -contains '-applaunch' -or $catalogAtLaunch[0].gameId -cne $scenarioId) {
        throw 'The local client was called with Steam arguments or a missing scenario catalog.'
      }
    }
    Assert ((Start-PresetGame $graph $inventory) -eq 'Opening Arma Reforger with this preset.') 'Playing the local preset repairs its scenario catalog before starting the game'
  } finally { $env:RFMM_GAME_PROFILE = $oldProfile; $env:RFMM_DATA = $oldData }
} finally {
  if ($worker) {
    $worker.StandardInput.Close()
    if (!$worker.WaitForExit(3000)) { $worker.Kill(); $worker.WaitForExit() }
    $worker.Dispose()
  }
  if ([IO.Directory]::Exists($fixture)) { [IO.Directory]::Delete($fixture, $true) }
}
