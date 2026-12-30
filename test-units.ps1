# Offline self-test for the shared state helpers. No dashboard, no game, no network.
#   powershell -File test-units.ps1      (exit 0 = pass)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'state.ps1')

$fail = 0
function Check([string]$Name, [bool]$Ok) {
  if ($Ok) { "  ok   $Name" } else { "  FAIL $Name"; $script:fail++ }
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) "rfmm-units-$PID"
Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $tmp | Out-Null
$originalGameProfile = $env:RFMM_GAME_PROFILE
$originalDownloadRoot = $env:RFMM_DOWNLOAD_ROOT
$env:RFMM_GAME_PROFILE = Join-Path $tmp 'game'
$env:RFMM_DOWNLOAD_ROOT = $null

Write-Host 'PowerShell state paths'
$scriptFiles = @(Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -File -Filter '*.ps1' |
  Where-Object { $_.FullName -notmatch '[/\\](?:\.desktop-build|dist|data|serverprofile|steamcmd|armar-server)[/\\]' })
$interpolatedPaths = @($scriptFiles |
  ForEach-Object {
    $tokens = $parseErrors = $null
    $tree = [Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$tokens, [ref]$parseErrors)
    $tree.FindAll({
      param($node)
      $node -is [Management.Automation.Language.ExpandableStringExpressionAst] -and
        $node.Extent.Text -match '\$(?:\{[A-Za-z_][\w:]*\}|[A-Za-z_][\w:]*)\\(?=[A-Za-z_.])'
    }, $true)
  })
foreach ($finding in $interpolatedPaths) {
  Write-Host ("{0}:{1}: use Join-Path for this path" -f $finding.Extent.File, $finding.Extent.StartLineNumber)
}
Check 'scripts use portable path construction' ($interpolatedPaths.Count -eq 0)
$nonAsciiScripts = @($scriptFiles | Where-Object {
  [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($_.FullName)) -match '[^\x00-\x7f]'
})
foreach ($scriptFile in $nonAsciiScripts) { Write-Host "Use ASCII in Windows PowerShell script source: $($scriptFile.FullName)" }
Check 'PowerShell source stays readable across Windows code pages' ($nonAsciiScripts.Count -eq 0)

Write-Host 'project repository identity'
$retiredOwner = 'goran' + 'balsic'
$retiredReferences = @(Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -File |
  Where-Object {
    $_.FullName -notmatch '[/\\](?:\.desktop-build|dist|data|serverprofile|steamcmd|armar-server)[/\\]' -and
      ($_.Extension -in '.cs','.ps1','.py','.yml','.sh','.json','.md','.txt','.html','.cmd' -or
        $_.Name -in 'LICENSE','NOTICE','ReforgerModDownloader')
  } |
  Where-Object {
    $text = [IO.File]::ReadAllText($_.FullName).Replace("https://ko-fi.com/$retiredOwner", '')
    $text.IndexOf($retiredOwner, [StringComparison]::OrdinalIgnoreCase) -ge 0
  })
foreach ($finding in $retiredReferences) { Write-Host "$($finding.FullName) uses the retired repository owner." }
Check 'source and docs use the canonical repository owner' ($retiredReferences.Count -eq 0)

# --- the completion rule ---------------------------------------------------
function New-Addon([string]$Id, [string]$Variant) {
  $dir = Join-Path $tmp ("Mod_{0}" -f $Id)
  New-Item -ItemType Directory -Force $dir | Out-Null
  $pak = switch ($Variant) {
    'ok'      { 100 }
    'short'   { 90 }
    'missing' { 100 }
    default   { 100 }
  }
  [IO.File]::WriteAllText((Join-Path $dir 'data.pak'), ('x' * $pak))
  if ($Variant -ne 'missing') {
    [IO.File]::WriteAllText((Join-Path $dir 'addon.gproj'), '{}')
  }
  $files = @(
    [ordered]@{ name = 'data.pak'; size = 100 },
    [ordered]@{ name = 'addon.gproj'; size = 2 }
  )
  $meta = [ordered]@{ meta = [ordered]@{ versions = @([ordered]@{ package = [ordered]@{ files = @($files) } }) } }
  Save-Json $meta (Join-Path $dir 'meta') 6
  $dir
}
$ok = New-Addon 'AAAAAAAAAAAAAAAA' 'ok'
$short = New-Addon 'BBBBBBBBBBBBBBBB' 'short'
$gone = New-Addon 'CCCCCCCCCCCCCCCC' 'missing'
$nometa = Join-Path $tmp 'Mod_DDDDDDDDDDDDDDDD'
New-Item -ItemType Directory -Force $nometa | Out-Null

Write-Host 'completion rule (the addon meta file list)'
Check 'matching file list is complete'        (Test-AddonComplete $ok)
Check 'wrong file size is not complete'       (-not (Test-AddonComplete $short))
Check 'missing file is not complete'          (-not (Test-AddonComplete $gone))
Check 'no meta at all is not complete'        (-not (Test-AddonComplete $nometa))
Check 'cache returns the same answer'         ((Test-AddonComplete $ok) -eq $true)
$metaPath = Join-Path $ok 'meta'
$savedMeta = [IO.File]::ReadAllText($metaPath)
[IO.File]::WriteAllText($metaPath, '{"meta":{"versions":[]}}')
Check 'an in-place metadata rewrite invalidates completion' (!(Test-AddonComplete $ok))
[IO.File]::WriteAllText($metaPath, $savedMeta)
Check 'restoring metadata invalidates the negative result' (Test-AddonComplete $ok)
$pakPath = Join-Path $ok 'data.pak'
[IO.File]::WriteAllText($pakPath, 'short')
$script:exactCache[$ok].expires = [datetime]::MinValue
Check 'the cache rechecks an in-place payload change after expiry' (!(Test-AddonComplete $ok))
[IO.File]::WriteAllText($pakPath, ('x' * 100))
$null = Test-AddonComplete $ok -Fresh

Write-Host 'state files (atomic write, tolerant read)'
$f = Join-Path $tmp 'state.json'
Save-Json ([ordered]@{ a = 1; b = @(1, 2) }) $f
Check 'round-trips'                           ((Read-Json $f $null).a -eq 1)
Check 'no .tmp left behind'                   (-not (Test-Path "$f.tmp"))
Save-Json ([ordered]@{ a = 2 }) $f
Check 'replace overwrites'                    ((Read-Json $f $null).a -eq 2)
Save-Json @('Refused mod') $f
Check 'one skipped mod is stored as a JSON list' (([IO.File]::ReadAllText($f)).Trim() -match '^\[\s*"Refused mod"\s*\]$')
Save-Json @() $f
Check 'an empty list is valid JSON' (([IO.File]::ReadAllText($f)).Trim() -match '^\[\s*\]$')
Set-Content $f '{"a":1,"b":' -NoNewline
$got = Read-Json $f ([pscustomobject]@{ a = -1 })
Check 'corrupt file falls back to default'    ($got.a -eq -1)
Check 'corrupt original is kept, not deleted' (@(Get-ChildItem $tmp -Filter '*.corrupt-*').Count -eq 1)
$threw = $false
try { Save-Json @{} 'notapath' } catch { $threw = $true }
Check 'a non-path is refused loudly'          $threw
Check 'missing file returns the default'      ((Read-Json (Join-Path $tmp 'nope.json') 'dflt') -eq 'dflt')
Save-Json @{ a = 42 } $f
$held = [IO.File]::Open($f, 'Open', 'ReadWrite', 'None')
try {
  $failedRead = $false
  try { $null = Read-Json $f @{ a = -1 } } catch [IO.IOException] { $failedRead = $true }
  Check 'an unreadable existing state file never supplies defaults' $failedRead
} finally { $held.Dispose() }
Check 'a temporarily unreadable file survives without another corrupt backup' (
  (Read-Json $f $null).a -eq 42 -and @(Get-ChildItem $tmp -Filter '*.corrupt-*').Count -eq 1)

& {
  $requestScript = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'download-web.ps1'), [ref]$null, [ref]$null)
  foreach ($name in 'Write-DashboardError','Invoke-DashboardRequest') {
    $definition = $requestScript.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
  }
  $Desktop = $true
  $mutating = @()
  $JsonType = 'application/json; charset=utf-8'
  $stream = [pscustomobject]@{}
  $stream | Add-Member ScriptMethod Write { throw [IO.IOException]::new('fixture response disconnected') }
  $stream | Add-Member ScriptMethod Close { throw [IO.IOException]::new('fixture response already closed') }
  $reply = [pscustomobject]@{ Headers = [Net.WebHeaderCollection]::new(); Nonce = $null; StatusCode = 200; ContentType = ''; OutputStream = $stream }
  $ctx = [pscustomobject]@{ Request = [pscustomobject]@{ Url = [uri]'https://reforger.local/unavailable' }; Response = $reply }
  $stayedUp = $true
  try { Invoke-DashboardRequest $ctx } catch { $stayedUp = $false }
  $reply.OutputStream = [IO.MemoryStream]::new()
  Invoke-DashboardRequest $ctx
  Check 'a disconnected response leaves the handler available for the next request' ($stayedUp -and $reply.StatusCode -eq 404)
}

Write-Host 'engine config (the engine refuses a config without these)'
$stub = $CfgStub | ConvertFrom-Json
Check 'stub names the server'                 ([bool]$stub.game.name)
Check 'stub has a scenario'                   ([bool]$stub.game.scenarioId)
Check 'stub has a mods array'                 ($null -ne $stub.game.mods)
Check 'generated engine settings are loopback-only and hidden' ($stub.bindAddress -eq '127.0.0.1' -and $stub.game.visible -eq $false -and $stub.game.maxPlayers -eq 1)
$repaired = Repair-Cfg ([pscustomobject]@{ game = [pscustomobject]@{ mods = @([ordered]@{ modId = 'X'; name = 'y' }) } })
Check 'repair adds name and scenario'         (([bool]$repaired.game.name) -and ([bool]$repaired.game.scenarioId))
Check 'repair keeps the queue'                (@($repaired.game.mods).Count -eq 1)
Check 'legacy queue configs receive the same local-only defaults' ($repaired.bindAddress -eq '127.0.0.1' -and $repaired.game.visible -eq $false -and $repaired.game.maxPlayers -eq 1)
Check 'repair turns null mods into an array'  (@((Repair-Cfg ([pscustomobject]@{ game = [pscustomobject]@{ mods = $null } })).game.mods).Count -eq 0)

Write-Host 'preset writer (empty preset storage block, update in place)'
$pd = Join-Path $tmp 'preset'
New-Item -ItemType Directory -Force (Join-Path $pd 'data'), (Join-Path $pd 'addons\TestMod_0123456789ABCDEF'), (Join-Path $pd 'addons\Broken_1111222233334444') | Out-Null
$wrongVersion = Join-Path $pd 'addons\WrongVersion_2222333344445555'
New-Item -ItemType Directory -Force $wrongVersion | Out-Null
[IO.File]::WriteAllText((Join-Path $wrongVersion 'data.pak'), '1234')
'{"meta":{"versions":[{"version":"1.0.0","package":{"files":[{"name":"data.pak","size":4}]}}]}}' |
  Set-Content (Join-Path $wrongVersion 'meta')
[IO.File]::WriteAllText((Join-Path $pd 'addons\TestMod_0123456789ABCDEF\data.pak'), ('x' * 4))
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "data.pak", "size": 4 } ] } } ] } }' |
  Set-Content (Join-Path $pd 'addons\TestMod_0123456789ABCDEF\meta')
# a second addon that is installed but incomplete: it must never reach a preset
[IO.File]::WriteAllText((Join-Path $pd 'addons\Broken_1111222233334444\data.pak'), ('x' * 2))
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "data.pak", "size": 4 } ] } } ] } }' |
  Set-Content (Join-Path $pd 'addons\Broken_1111222233334444\meta')
@{ servers = @(@{ id = 'aaaaaaaa-0000-0000-0000-000000000000'; name = 'Test Server'
                  mods = @(@{ id = '0123456789ABCDEF'; name = 'Test Mod' }, @{ id = '1111222233334444'; name = 'Broken' },
                    @{ id = '2222333344445555'; name = 'Wrong version'; version = '2.0.0' }) }) } |
  ConvertTo-Json -Depth 5 | Set-Content (Join-Path $pd 'data\batch1-servers.json')
$conf = Join-Path $pd 'ReforgerGameSettings.conf'
"GameUserSettings {`r`n  SCR_WorkshopAddonManagerPresetStorage SCR_WorkshopAddonManagerPresetStorage `"{6AEA4081FE80EE32}`" {`r`n  }`r`n}" |
  Set-Content $conf
$oldData = $env:RFMM_DATA
$env:RFMM_DATA = Join-Path $pd 'data'
$out1 = try { (& (Join-Path $PSScriptRoot 'make-preset.ps1') -ServerId 'aaaaaaaa-0000-0000-0000-000000000000' -ConfPath $conf -AddonsDir (Join-Path $pd 'addons') 2>&1) -join ' ' } catch { "ERROR: $_" }
$out2 = try { (& (Join-Path $PSScriptRoot 'make-preset.ps1') -ServerId 'aaaaaaaa-0000-0000-0000-000000000000' -ConfPath $conf -AddonsDir (Join-Path $pd 'addons') 2>&1) -join ' ' } catch { "ERROR: $_" }
$presetText = Get-Content $conf -Raw
Check 'storage ID survives preset creation' ($presetText -match '"\{6AEA4081FE80EE32\}"\s*\{\s*m_aPresets')
Check 'creates a preset in an empty storage block' ($out1 -match 'created')
Check 'the game preset includes a complete addon with a different server version' ($presetText -match '2222333344445555')
Check 're-running updates instead of failing'     ($out2 -match 'updated')
Check 'exactly one preset after both runs'        (([regex]::Matches($presetText, 'SCR_WorkshopAddonPreset "\{')).Count -eq 1)
Check 'preset sits inside m_aPresets'             ($presetText.IndexOf('m_aPresets') -lt $presetText.IndexOf('SCR_WorkshopAddonPreset "'))
Set-Content -LiteralPath $conf ($presetText.Replace('m_sName "Test Server"', 'm_sName "My{Server"'))
$serverFile = Join-Path $env:RFMM_DATA 'batch1-servers.json'
$presetServers = Read-Json $serverFile $null
$presetServers.servers[0].name = 'My{Server'
Save-Json $presetServers $serverFile
$out3 = try { (& (Join-Path $PSScriptRoot 'make-preset.ps1') -ServerId 'aaaaaaaa-0000-0000-0000-000000000000' -ConfPath $conf -AddonsDir (Join-Path $pd 'addons') 2>&1) -join ' ' } catch { "ERROR: $_" }
$env:RFMM_DATA = $oldData
$updatedPreset = Get-Content $conf -Raw
Check 'updates an existing preset whose server name contains a brace' ($out3 -match 'updated' -and $updatedPreset.Contains('m_sName "My(Server"'))
Check 'a quoted brace leaves exactly one preset' (([regex]::Matches($updatedPreset, 'SCR_WorkshopAddonPreset "\{')).Count -eq 1)
Check 'no temp file is left behind'               (-not (Test-Path "$conf.tmp"))
Check 'an incomplete addon is kept out of the preset' ($out1 -match 'in this preset: 2' -and $presetText -notmatch '1111222233334444')
Check 'only the complete addons are written'        (([regex]::Matches($presetText, 'SCR_WorkshopAddonPresetAddonMeta')).Count -eq 2)

Write-Host 'trim: a partial that looks installed is deleted, one without markers is kept'
$td = Join-Path $tmp 'trim'
New-Item -ItemType Directory -Force (Join-Path $td 'data'), (Join-Path $td 'serverprofile\addons\Half_AAAABBBBCCCCDDDD'), (Join-Path $td 'serverprofile\addons\NoMark_EEEEFFFF00001111') | Out-Null
'x' | Set-Content (Join-Path $td 'serverprofile\addons\Half_AAAABBBBCCCCDDDD\addon.gproj')
'x' | Set-Content (Join-Path $td 'serverprofile\addons\NoMark_EEEEFFFF00001111\data.pak')
$localPack = Join-Path $td 'serverprofile\addons\Local_1234567890ABCDEF'
[void][IO.Directory]::CreateDirectory($localPack)
'project' | Set-Content (Join-Path $localPack 'addon.gproj')
'packed' | Set-Content (Join-Path $localPack 'data.pak')
'{"game":{"name":"n","scenarioId":"s","mods":[{"modId":"AAAABBBBCCCCDDDD","name":"Half"},{"modId":"EEEEFFFF00001111","name":"NoMark"},{"modId":"1234567890ABCDEF","name":"Local"}]}}' |
  Set-Content (Join-Path $td 'data\batch1-serverconfig.json')
$oldHome = $env:RFMM_HOME
$trimGameProfile = $env:RFMM_GAME_PROFILE
$env:RFMM_GAME_PROFILE = Join-Path $td 'serverprofile'
$env:RFMM_HOME = $td; $env:RFMM_DATA = Join-Path $td 'data'
try { & (Join-Path $PSScriptRoot 'trim-config.ps1') | Out-Null } catch { "ERROR: $_" }
$env:RFMM_HOME = $oldHome; $env:RFMM_DATA = $oldData
Check 'deletes the partial the engine would skip' (-not (Test-Path (Join-Path $td 'serverprofile\addons\Half_AAAABBBBCCCCDDDD')))
Check 'keeps the partial the engine re-fetches'   (Test-Path (Join-Path $td 'serverprofile\addons\NoMark_EEEEFFFF00001111'))
Check 'trim preserves a local project and its payload' (Test-Path (Join-Path $localPack 'data.pak'))
# a mod the DS can never finish must not be deleted and downloaded again on every
# restart: the second attempt within 30 minutes is refused
New-Item -ItemType Directory -Force (Join-Path $td 'serverprofile\addons\Half_AAAABBBBCCCCDDDD') | Out-Null
'x' | Set-Content (Join-Path $td 'serverprofile\addons\Half_AAAABBBBCCCCDDDD\addon.gproj')
$env:RFMM_HOME = $td; $env:RFMM_DATA = Join-Path $td 'data'
$tout2 = try { (& (Join-Path $PSScriptRoot 'trim-config.ps1') 2>&1) -join ' ' } catch { "ERROR: $_" }
$env:RFMM_HOME = $oldHome; $env:RFMM_DATA = $oldData
Check 'no second delete within 30 minutes' ((Test-Path (Join-Path $td 'serverprofile\addons\Half_AAAABBBBCCCCDDDD')) -and $tout2 -match 'kept a partial')
$rootAddons = Get-ClientAddons (Join-Path $td 'serverprofile')
$repair = Join-Path $rootAddons 'Truncated_ABCDEF0123456789'
$unrelated = Join-Path $rootAddons 'Different_EEEEFFFF00001111'
$lockedPartial = Join-Path $rootAddons 'Locked_0011223344556677'
foreach ($folder in $repair,$unrelated,$lockedPartial) {
  [void][IO.Directory]::CreateDirectory($folder)
  [IO.File]::WriteAllText((Join-Path $folder 'addon.gproj'), 'marker')
  [IO.File]::WriteAllText((Join-Path $folder 'data.pak'), 'short')
  [IO.File]::WriteAllText((Join-Path $folder 'meta'), '{"meta":{"selectedRev":0,"versions":[{"version":"1.0.0","package":{"files":[{"name":"data.pak","size":10}]}}]}}')
}
[IO.File]::WriteAllText((Join-Path $unrelated 'data.pak'), '0123456789')
$trimCfg = Join-Path $td 'data\batch1-serverconfig.json'
[IO.File]::WriteAllText($trimCfg, '{"game":{"mods":[{"modId":"ABCDEF0123456789","version":"1.0.0"},{"modId":"ABCDEF0123456789","version":"2.0.0"},{"modId":"EEEEFFFF00001111","version":"2.0.0"},{"modId":"0011223344556677"}]}}')
[IO.File]::WriteAllText((Join-Path $td 'data\batch1-servers.json'), '{"servers":[{"modListLocked":true,"mods":[{"id":"0011223344556677"}]}]}')
try {
  $env:RFMM_HOME = $td; $env:RFMM_DATA = Join-Path $td 'data'
  $trimmed = & (Join-Path $PSScriptRoot 'trim-config.ps1')
  $backup = Join-Path (Split-Path $rootAddons -Parent) 'incomplete-addons'
  $savedPartial = @(Get-ChildItem -LiteralPath $backup -Recurse -Filter 'data.pak' -ErrorAction SilentlyContinue)
  Check 'a truncated package is quarantined while its queue entry is retained' (
    $trimmed -match 'quarantined truncated package' -and !(Test-Path -LiteralPath $repair) -and
    $savedPartial.Count -eq 1 -and [IO.File]::ReadAllText($savedPartial[0].FullName) -eq 'short' -and
    'ABCDEF0123456789' -in (Get-Queued $trimCfg).modId)
  Check 'trimming skips a complete copy at a different version and removes old pins and duplicates' (
    (Test-Path -LiteralPath $unrelated) -and 'EEEEFFFF00001111' -notin (Get-Queued $trimCfg).modId -and
    (Get-Queued $trimCfg).Count -eq 2 -and !(Get-Queued $trimCfg | Where-Object version))
  Check 'automatic recovery preserves a partial in a locked server list' (Test-Path -LiteralPath $lockedPartial)
  $temp = Join-Path $lockedPartial 'temp'
  [void][IO.Directory]::CreateDirectory($temp)
  [IO.File]::WriteAllText((Join-Path $temp 'chunk'), 'resume me')
  [IO.File]::WriteAllText((Join-Path $td 'data\batch1-servers.json'), '{"servers":[]}')
  $null = & (Join-Path $PSScriptRoot 'trim-config.ps1')
  Check 'automatic recovery leaves cached chunks in a truncated but resumable addon' (
    [IO.File]::ReadAllText((Join-Path $temp 'chunk')) -eq 'resume me' -and '0011223344556677' -in (Get-Queued $trimCfg).modId)
  [IO.File]::Delete((Join-Path $temp 'chunk'))
  [IO.Directory]::Delete($temp)
  [IO.File]::WriteAllText((Join-Path $td 'data\batch1-servers.json'), '{"servers":[{"modListLocked":true,"mods":[{"id":"0011223344556677"}]}]}')
  $manual = & (Join-Path $PSScriptRoot 'trim-config.ps1') -RepairModId '0011223344556677'
  Check 'an explicit repair backs up a proven truncated locked package and keeps its queue entry' (
    $manual -match 'quarantined truncated package' -and !(Test-Path -LiteralPath $lockedPartial) -and
    '0011223344556677' -in (Get-Queued $trimCfg).modId -and (Get-Queued $trimCfg).Count -eq 2)
} finally { $env:RFMM_HOME = $oldHome; $env:RFMM_DATA = $oldData }
$env:RFMM_GAME_PROFILE = $trimGameProfile

Write-Host 'completion rule (meta file list, and its cache)'
$cd = Join-Path $tmp 'complete\Add_AAAABBBBCCCCDDDD'
New-Item -ItemType Directory -Force $cd | Out-Null
[IO.File]::WriteAllText((Join-Path $cd 'data.pak'), ('x' * 10))
[IO.File]::WriteAllText((Join-Path $cd 'data001.pak'), ('y' * 20))
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "data.pak", "size": 10 }, { "name": "data001.pak", "size": 20 } ] } } ] } }' |
  Set-Content (Join-Path $cd 'meta')
Check 'an addon whose files match its meta is complete' (Test-AddonComplete $cd)
# the newest file does not change when an OLDER one is deleted, so the cache must
# also look at the folder's own write time
Start-Sleep -Milliseconds 60
Remove-Item (Join-Path $cd 'data001.pak')
Check 'deleting an older file invalidates the cached result' (-not (Test-AddonComplete $cd))

$md = Join-Path $tmp 'complete\Add_EEEEFFFF00001111'
New-Item -ItemType Directory -Force $md | Out-Null
'x' | Set-Content (Join-Path $md 'data.pak')
'{ "meta": { "versions": [ { "package": { } } ] } }' | Set-Content (Join-Path $md 'meta')
Check 'meta without a file list is not complete' (-not (Test-AddonComplete $md))
'{ "meta": { "versions": [ { "package": { "files": [ { "size": 5 } ] } } ] } }' | Set-Content (Join-Path $md 'meta')
Check 'meta entry without a name is not complete' (-not (Test-AddonComplete $md))
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "../outside.pak", "size": 5 } ] } } ] } }' | Set-Content (Join-Path $md 'meta')
Check 'meta pointing outside the folder is not complete' (-not (Test-AddonComplete $md))
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "C:\\Windows\\win.ini", "size": 5 } ] } } ] } }' | Set-Content (Join-Path $md 'meta')
Check 'meta with an absolute path is not complete' (-not (Test-AddonComplete $md))
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "data.pak", "size": -5 } ] } } ] } }' | Set-Content (Join-Path $md 'meta')
Check 'meta with a negative size is not complete' (-not (Test-AddonComplete $md))

$gd = Join-Path $tmp 'complete\Add_0000111122223333'
New-Item -ItemType Directory -Force $gd | Out-Null
[IO.File]::WriteAllText((Join-Path $gd 'a.pak'), 'x')
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "a.pak", "size": 1 }, { "name": "b.pak", "size": 2 } ] } } ] } }' |
  Set-Content (Join-Path $gd 'meta')
Check 'a missing listed file is incomplete' (-not (Test-AddonComplete $gd))
Start-Sleep -Milliseconds 60
[IO.File]::WriteAllText((Join-Path $gd 'b.pak'), 'yy')
Check 'creating the missing file makes it complete' (Test-AddonComplete $gd)
Start-Sleep -Milliseconds 60
[IO.File]::WriteAllText((Join-Path $gd 'a.pak'), 'zz')
Check 'a fresh verification catches a changed file length' (-not (Test-AddonComplete $gd -Fresh))
$pruned = Join-Path $tmp 'expired-addon'
$script:exactCache[$pruned] = @{ expires = [datetime]::MinValue }
$script:exactCacheSweepAt = [datetime]::MinValue
$null = Test-AddonComplete $gd
Check 'the validation cache prunes expired addon paths' (!$script:exactCache.ContainsKey($pruned))

Write-Host 'watchdog failure scan (resumable, no double counting)'
$logLines = @(
  'Addon Download started EEEEFFFF00001111',
  'Failed to fetch addon details',
  'BACKEND (E): Addon AAAABBBBCCCCDDDD - Addon was not found on workshop.',
  'BACKEND (E): Addon AAAABBBBCCCCDDDD - Addon was not found on workshop.'
)
$scan1 = Get-WorkshopFailures $logLines
Check 'a generic Workshop failure never skips the previous download' (
  $scan1.retryable -and $scan1.counts.Count -eq 1 -and $scan1.counts['AAAABBBBCCCCDDDD'] -eq 1)
$engineLog = Join-Path $tmp 'watchdog-scan.log'
[IO.File]::WriteAllLines($engineLog, [string[]]@($logLines[0..1]))
$scan = Read-WorkshopFailureLog $engineLog 0
[IO.File]::AppendAllLines($engineLog, [string[]](@($logLines[2]) + (@('Other engine output') * 257) + @($logLines[3])))
$next = Read-WorkshopFailureLog $engineLog $scan.offset
$same = Read-WorkshopFailureLog $engineLog $next.offset
Check 'the watchdog resumes a completed engine log at its previous byte offset' (
  $scan.retryable -and $scan.counts.Count -eq 0 -and $next.counts['AAAABBBBCCCCDDDD'] -eq 1 -and $same.counts.Count -eq 0)
$stallNow = Get-Date
$stallOld = $stallNow.AddMinutes(-6)
$stallRoot = Join-Path $tmp 'stall-fixture'
$stallQueue = @(@{ modId = 'AAAABBBBCCCCDDDD' })
Check 'engine I/O prevents restarting a download with silent logs and cache' (!(Test-EngineTransferStalled $stallOld $stallOld $stallRoot $stallQueue $stallNow $stallNow))
Check 'an engine with no recent activity is eligible for recovery' (Test-EngineTransferStalled $stallOld $stallOld $stallRoot $stallQueue $stallNow $stallOld)

Write-Host 'download checksum'
$hf = Join-Path $tmp 'hash.bin'
[IO.File]::WriteAllText($hf, 'abc')
$hex = (Get-FileHash $hf -Algorithm SHA256).Hash.ToLower()
Check 'matching sha256 passes'          ((Test-Sha256 $hf "sha256:$hex") -eq $true)
Check 'different sha256 fails'          ((Test-Sha256 $hf ('sha256:' + ('0' * 64))) -eq $false)
Check 'no digest is unknown, not a pass' ($null -eq (Test-Sha256 $hf ''))

Write-Host 'addons folder migration (never delete what was not moved)'
if ($IsLinux) {
  '  SKIP (windows only) moves old copies and links the folder'
  '  SKIP (windows only) keeps the old folder when a move fails'
  '  SKIP (windows only) leaves no empty copy in the game folder'
} else {
  $mg = Join-Path $tmp 'migrate'
  $mp = Join-Path $mg 'profile\addons'
  $game = Join-Path $mg 'game\addons'
  New-Item -ItemType Directory -Force (Join-Path $mp 'Old_AAAABBBBCCCCDDDD') | Out-Null
  'x' | Set-Content (Join-Path $mp 'Old_AAAABBBBCCCCDDDD\meta')
  $migOk = Initialize-AddonsLink $mp $game (Join-Path $mg 'data\cfg.json')
  Check 'moves old copies and links the folder' ($migOk -and (Test-Path (Join-Path $game 'Old_AAAABBBBCCCCDDDD\meta')) -and [bool](Get-Item $mp -Force).LinkType)

  $mg2 = Join-Path $tmp 'migrate-locked'
  $mp2 = Join-Path $mg2 'profile\addons'
  $game2 = Join-Path $mg2 'game\addons'
  New-Item -ItemType Directory -Force (Join-Path $mp2 'Locked_EEEEFFFF00001111') | Out-Null
  'x' | Set-Content (Join-Path $mp2 'Locked_EEEEFFFF00001111\meta')
  $handle = [IO.File]::Open((Join-Path $mp2 'Locked_EEEEFFFF00001111\meta'), 'Open', 'Read', 'None')
  $migBad = Initialize-AddonsLink $mp2 $game2 (Join-Path $mg2 'data\cfg.json')
  $handle.Close()
  Check 'keeps the old folder when a move fails' ((-not $migBad) -and (Test-Path (Join-Path $mp2 'Locked_EEEEFFFF00001111\meta')))
  Check 'leaves no empty copy in the game folder' (-not (Test-Path (Join-Path $game2 'Locked_EEEEFFFF00001111')))
}

Write-Host 'downloads without a game profile'
$standalone = Join-Path $tmp 'standalone'
$standaloneProfile = Join-Path $standalone 'serverprofile'
$standaloneAddons = Join-Path $standaloneProfile 'addons'
$standaloneData = Join-Path $standalone 'data'
$removedGame = Join-Path $standalone 'removed-game'
$formerAddons = Join-Path $removedGame 'addons'
New-Item -ItemType Directory -Path $standaloneProfile,$standaloneData,$formerAddons -Force | Out-Null
$linkType = if ($IsLinux) { 'SymbolicLink' } else { 'Junction' }
New-Item -ItemType $linkType -Path $standaloneAddons -Target $formerAddons | Out-Null
[IO.Directory]::Delete($formerAddons)
[IO.Directory]::Delete($removedGame)
$standaloneCfg = Join-Path $standaloneData 'batch1-serverconfig.json'
'{"game":{"name":"Test","scenarioId":"fixture","mods":[{"modId":"ABCDEF0123456789","name":"Pending"}]}}' |
  Set-Content -LiteralPath $standaloneCfg -Encoding UTF8
$oldHome = $env:RFMM_HOME; $oldData = $env:RFMM_DATA; $oldProfile = $env:RFMM_GAME_PROFILE
try {
  $env:RFMM_HOME = $standalone; $env:RFMM_DATA = $standaloneData; $env:RFMM_GAME_PROFILE = $removedGame
  Check 'a missing game profile still selects the game addons directory' ((Get-ClientAddons $standaloneProfile) -eq $formerAddons)
  & (Join-Path $PSScriptRoot 'trim-config.ps1') | Out-Null
  Check 'start prepares the real game addons folder before the game exists' ($LASTEXITCODE -eq 0 -and [IO.Directory]::Exists($formerAddons))
  Check 'preparing game addons keeps the queued mod and the old link' (
    (Get-Queued $standaloneCfg)[0].modId -eq 'ABCDEF0123456789' -and (Get-Item -LiteralPath $standaloneAddons -Force).LinkType -eq $linkType)
  if (!$IsLinux) {
    [IO.Directory]::Delete($standaloneAddons)
    [IO.Directory]::Delete($formerAddons)
    [IO.Directory]::Delete($removedGame)
    $modName = 'Restored_ABCDEF0123456789'
    $privateMod = Join-Path $standaloneAddons $modName
    $privateSaves = Join-Path $standaloneAddons 'saves'
    New-Item -ItemType Directory -Path $privateMod,$privateSaves -Force | Out-Null
    'mod files' | Set-Content -LiteralPath (Join-Path $privateMod 'data.pak')
    'preserve local saves' | Set-Content -LiteralPath (Join-Path $privateSaves 'pending.txt')
    New-Item -ItemType Directory -Path (Join-Path $formerAddons 'saves') -Force | Out-Null
    & (Join-Path $PSScriptRoot 'sync-addons.ps1')
    $syncCode = $LASTEXITCODE
    $preserved = @(Get-ChildItem -LiteralPath $standaloneProfile -Directory -Filter 'addons-before-link-*')
    Check 'sync moves private mods into the restored game folder and links the engine' (
      $syncCode -eq 0 -and (Get-Item -LiteralPath $standaloneAddons -Force).LinkType -eq 'Junction' -and
      (Test-Path -LiteralPath (Join-Path (Join-Path $formerAddons $modName) 'data.pak')) -and
      @(Get-ChildItem -LiteralPath $formerAddons -Directory -Filter '*_ABCDEF0123456789').Count -eq 1)
    Check 'sync preserves unrelated downloader files outside the linked folder' (
      $preserved.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $preserved[0].FullName 'saves/pending.txt')) -and
      @(Get-ChildItem -LiteralPath $preserved[0].FullName -Directory -Filter '*_ABCDEF0123456789').Count -eq 0)

    $duplicateAddons = Join-Path $standalone 'duplicate-profile/addons'
    $existingMod = Join-Path $formerAddons 'GameName_AAAABBBB00001111'
    $duplicateMod = Join-Path $duplicateAddons 'OtherName_AAAABBBB00001111'
    New-Item -ItemType Directory -Path $existingMod,$duplicateMod -Force | Out-Null
    Check 'migration never creates a second game folder for the same Workshop ID' (
      !(Initialize-AddonsLink $duplicateAddons $formerAddons $standaloneCfg) -and
      (Test-Path -LiteralPath $duplicateMod) -and @(Get-ChildItem -LiteralPath $formerAddons -Directory -Filter '*_AAAABBBB00001111').Count -eq 1)
  }
} finally {
  $env:RFMM_HOME = $oldHome; $env:RFMM_DATA = $oldData; $env:RFMM_GAME_PROFILE = $oldProfile
}

& {
  . (Join-Path $PSScriptRoot 'dashboard-core.ps1')
  $id = '12345678-1234-1234-1234-123456789abc'
  $other = '12345678-1234-1234-1234-123456789def'
  $serverList = @(@{ id = $id })
  $ServerCollectionFile = Join-Path $tmp 'unused-server-collection.json'
  $ApiBase = 'https://example.invalid/v2'
  function Invoke-WorkshopApi { @{ server = @{ id = $id; online = $true; joinable = $true; joinUrl = $inviteUrl } } }
  $json = @{ id = $other; inviteToken = '' } | ConvertTo-Json -Compress
  $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)).TrimEnd('=').Replace('+','-').Replace('/','_')
  $inviteUrl = "steam://run/1874880//$encoded/"
  $rejected = try { $null = Get-LibraryJoin $id; $false } catch { $_.Exception.Message -match 'match this server' }
  Check 'Steam invites for a different server are rejected' $rejected
  $inviteUrl = "steam://run/1874880//$encoded/%20-console"
  $rejected = try { $null = Get-LibraryJoin $id; $false } catch { $_.Exception.Message -match 'valid Steam invite' }
  Check 'Steam invite launch arguments are rejected' $rejected
}

if (!$IsLinux) {
  & {
    . (Join-Path (Join-Path $PSScriptRoot 'desktop') 'Uninstall.ps1')
    $fixture = Join-Path $tmp 'uninstall'
    $local = Join-Path $fixture 'Local'
    $install = Join-Path $fixture 'portable'
    $engine = Join-Path $install 'armar-server'
    $steamcmd = Join-Path $install 'steamcmd'
    $dataFolder = Join-Path $install 'data'
    $profile = Join-Path $install 'serverprofile'
    $game = Join-Path $fixture 'real-game'
    New-Item -ItemType Directory -Path $local,$install,$engine,$steamcmd,$dataFolder,$profile,$game -Force | Out-Null
    $exe = Join-Path $install 'Downloader.exe'
    foreach ($file in $exe,(Join-Path $engine 'ArmaReforgerServer.exe'),(Join-Path $steamcmd 'steamcmd.exe'),
        (Join-Path $dataFolder 'batch1-serverconfig.json'),(Join-Path $game 'keep.pak'),(Join-Path $install 'unrelated.txt')) {
      'fixture' | Set-Content -LiteralPath $file
    }
    New-Item -ItemType Junction -Path (Join-Path $profile 'addons') -Target $game | Out-Null
    Remove-DownloaderInstallation $install $local $exe @($game)
    Check 'app uninstall removes private state and leaves the engine installed' (
      !(Test-Path -LiteralPath $exe) -and !(Test-Path -LiteralPath $dataFolder) -and !(Test-Path -LiteralPath $profile) -and
      (Test-Path -LiteralPath $engine) -and (Test-Path -LiteralPath $steamcmd))
    Check 'app uninstall does not follow the addons junction' ((Test-Path -LiteralPath (Join-Path $game 'keep.pak')))
    Remove-DownloaderInstallation $install $local $exe @($game) -Engine
    Check 'full uninstall removes managed engine and SteamCMD only' (
      !(Test-Path -LiteralPath $engine) -and !(Test-Path -LiteralPath $steamcmd) -and
      (Test-Path -LiteralPath (Join-Path $game 'keep.pak')) -and (Test-Path -LiteralPath (Join-Path $install 'unrelated.txt')))
    $standalone = Join-Path $fixture 'Selected dedicated server'
    $serverExe = Join-Path $standalone 'ArmaReforgerServer.exe'
    $clientExe = Join-Path $standalone 'ArmaReforger.exe'
    foreach ($file in $serverExe,(Join-Path $standalone 'addons/core/core.gproj'),
        (Join-Path $standalone 'addons/data/ArmaReforger.gproj'),(Join-Path $standalone 'addons/data/data.pak'),$clientExe) {
      [void][IO.Directory]::CreateDirectory((Split-Path $file -Parent))
      [IO.File]::WriteAllText($file, 'fixture')
    }
    [IO.File]::Copy((Join-Path ([Environment]::SystemDirectory) 'where.exe'), $serverExe, $true)
    Remove-DownloaderInstallation $install $local $exe @($game) -StandaloneEngine $serverExe
    Check 'app-only uninstall cannot remove a selected dedicated server' (Test-Path -LiteralPath $serverExe)
    $blocked = try {
      Remove-DownloaderInstallation $install $local $exe @($game) -Engine -StandaloneEngine $serverExe
      $false
    } catch { $_.Exception.Message -match 'also contains the playable game' }
    Check 'standalone engine removal refuses a mixed game and server folder' ($blocked -and (Test-Path -LiteralPath $serverExe))
    [IO.File]::Delete($clientExe)
    $running = & {
      function Get-Process { [pscustomobject]@{ Path = $serverExe } }
      try { Remove-DownloaderInstallation $install $local $exe @($game) -Engine -StandaloneEngine $serverExe; $false }
      catch { $_.Exception.Message -match 'Close the selected dedicated server' }
    }
    Check 'standalone engine removal refuses a server still running outside the downloader' ($running -and (Test-Path -LiteralPath $serverExe))
    $presetMods = Join-Path $standalone 'local-mods'
    [void][IO.Directory]::CreateDirectory($presetMods)
    [void][IO.Directory]::CreateDirectory($dataFolder)
    $presetsFile = Join-Path $dataFolder 'custom-presets.json'
    Save-Json @{ presets = @(@{ folder = $presetMods }) } $presetsFile
    $protectedMods = try {
      Remove-DownloaderInstallation $install $local $exe @($game) -Engine -StandaloneEngine $serverExe
      $false
    } catch { $_.Exception.Message -match 'overlap a game folder' }
    Check 'standalone engine removal protects the local mods in a saved preset' ($protectedMods -and (Test-Path -LiteralPath $serverExe))
    [IO.File]::Delete($presetsFile)
    Remove-DownloaderInstallation $install $local $exe @($game) -Engine -StandaloneEngine $serverExe
    Check 'full uninstall removes the confirmed standalone server and preserves other folders' (
      !(Test-Path -LiteralPath $standalone) -and (Test-Path -LiteralPath (Join-Path $game 'keep.pak')) -and
      (Test-Path -LiteralPath (Join-Path $install 'unrelated.txt')))
  }
}

Write-Host 'dashboard handlers (stubbed API and engine)'
$hd = Join-Path $tmp 'handlers'
New-Item -ItemType Directory -Force (Join-Path $hd 'data') | Out-Null
$Root = $hd
$Data = Join-Path $hd 'data'
$Cfg = Join-Path $Data 'batch1-serverconfig.json'
$Sizes = Join-Path $Data 'batch1-sizes.json'
$ServersPath = Join-Path $Data 'batch1-servers.json'
$Addons = Join-Path $hd 'serverprofile\addons'
$sizeMap = @{}
$serverList = @()
$script:calls = @()
. (Join-Path $PSScriptRoot 'dashboard-core.ps1')
function Reset-State {
  '{"game":{"name":"n","scenarioId":"s","mods":[]}}' | Set-Content $Cfg
  '{"totalBytes":0,"mods":{}}' | Set-Content $Sizes
  '{"servers":[]}' | Set-Content $ServersPath
  $script:sizeMap = @{}
  $script:serverList = @()
  $script:directoryCache = @{}
  $script:calls = @()
  $script:haveAt = (Get-Date).AddMinutes(-10)
}
function Get-HaveIds { @{} }
function Get-DS { param([switch]$Fresh) ,@() }   # comma: an empty array must not unroll to $null
function Stop-DS { $script:calls += 'stop'; 'stopped' }
function Start-DS { $script:calls += 'start'; 'started' }
function Invoke-WorkshopApi {
  param($Uri, $Headers, $Method, $Body, $ContentType, $TimeoutSec)
  $script:apiCalls += [string]$Uri
  if ("$Uri" -match '/mods/([0-9A-F]{16})$') {
    return [pscustomobject]@{ mod = [pscustomobject]@{ id = $Matches[1]; name = 'Mod ' + $Matches[1]; size = 10 } }
  }
  if ("$Uri" -match '/dependencies') { return [pscustomobject]@{ data = [pscustomobject]@{ dependencies = @() } } }
  return [pscustomobject]@{ data = @() }
}
function Get-Detail {
  param($Id)
  [pscustomobject]@{ name = 'Srv'; passwordProtected = $false; mods = @(
    [pscustomobject]@{ id = 'AAAABBBBCCCCDDDD'; name = 'Mod A'; size = 10; sizeKnown = $true }) }
}

Reset-State
# the config is empty on every call, so both calls see the mod as missing and the
# second call would hit the old duplicate-append path
function Get-Cfg { $CfgStub | ConvertFrom-Json }
$null = Invoke-AddServer '11111111-1111-1111-1111-111111111111'
$null = Invoke-AddServer '11111111-1111-1111-1111-111111111111'
$inMem = @($serverList).Count
$onDisk = @((Get-Content $ServersPath -Raw | ConvertFrom-Json).servers).Count
Check 'adding the same server twice keeps one entry in memory' ($inMem -eq 1)
Check 'adding the same server twice keeps one entry on disk'   ($onDisk -eq 1)
. (Join-Path $PSScriptRoot 'dashboard-core.ps1')   # restore the real Get-Cfg for the next blocks
Write-Host 'item 2: add server stops before writing the queue'
Reset-State
function Get-Detail {
  param($Id)
  [pscustomobject]@{ name = 'Srv'; passwordProtected = $false; mods = @(
    [pscustomobject]@{ id = 'AAAABBBBCCCCDDDD'; name = 'Mod A'; size = 10; sizeKnown = $true }) }
}
function Get-HaveIds { @{} }
function Get-DS { param([switch]$Fresh) @([pscustomobject]@{ Id = 1 }) }
function Stop-DS { $script:calls += 'stop'; 'stopped' }
function Start-DS { $script:calls += 'start'; 'started' }
function Save-Json { param($obj, $Path, $Depth) $script:calls += ('save:' + [IO.Path]::GetFileName($Path)) }
$null = Invoke-AddServer '22222222-2222-2222-2222-222222222222'
$stopAt = [array]::IndexOf($script:calls, 'stop')
$cfgAt = [array]::IndexOf($script:calls, 'save:batch1-serverconfig.json')
$startAt = [array]::IndexOf($script:calls, 'start')
Check 'the engine is stopped before the queue is written' ($stopAt -ge 0 -and $cfgAt -gt $stopAt)
Check 'the engine is started after the write' ($startAt -gt $cfgAt)
Reset-State
function Get-DS { param([switch]$Fresh) $null }
$threw = $false
try { $null = Invoke-AddServer '22222222-2222-2222-2222-222222222222' } catch { $threw = $true }
Check 'an unreadable process list aborts before stop or queue write' (
  $threw -and ([array]::IndexOf($script:calls, 'stop') -lt 0) -and
  ([array]::IndexOf($script:calls, 'save:batch1-serverconfig.json') -lt 0))
. (Join-Path $PSScriptRoot 'dashboard-core.ps1')

Write-Host 'item 3: mod ids are validated at the API boundary'
. (Join-Path $PSScriptRoot 'state.ps1')   # item 2 stubbed Save-Json; restore the real one
Check 'Test-ModId returns the upper-case id' ((Test-ModId 'abcdef0123456789') -eq 'ABCDEF0123456789')
Check 'Test-ModId rejects a wildcard' ($null -eq (Test-ModId '*'))
Check 'Test-ModId rejects path traversal' ($null -eq (Test-ModId '..\x'))
Check 'Test-ModId rejects a short id' ($null -eq (Test-ModId 'ABCD'))
Check 'Test-ModId rejects a trailing newline' ($null -eq (Test-ModId "ABCDEF0123456789`n"))
Reset-State
$sz = '{"totalBytes":0,"mods":{}}' | ConvertFrom-Json
$sv = [pscustomobject]@{ id = '99999999-9999-9999-9999-999999999999'; name = 'S'; mods = @() }
Merge-ServerMods $sv @(
  [pscustomobject]@{ id = '*'; name = 'bad'; size = 1; sizeKnown = $true },
  [pscustomobject]@{ id = '..\x'; name = 'bad2'; size = 1; sizeKnown = $true },
  [pscustomobject]@{ id = 'abcdef0123456789'; name = 'ok'; size = 2; sizeKnown = $true }
) $sz
Check 'Merge keeps only the valid id' (@($sv.mods).Count -eq 1 -and $sv.mods[0].id -eq 'ABCDEF0123456789')
Check 'invalid ids never reach the size map' ((-not $sizeMap.ContainsKey('*')) -and (-not $sizeMap.ContainsKey('..\x')))
Set-WorkshopSize $sz 'ABCDEF0123456789' '' 90 $true
Merge-ServerMods $sv @([pscustomobject]@{ id = 'ABCDEF0123456789'; name = 'Recovered name' }) $sz
Check 'the refreshed server fills an unnamed size entry without losing the measured size' (
  $sizeMap['ABCDEF0123456789'].name -ceq 'Recovered name' -and $sizeMap['ABCDEF0123456789'].bytes -eq 90)
function Get-Detail {
  param($Id)
  [pscustomobject]@{ name = 'S'; passwordProtected = $false; mods = @(
    [pscustomobject]@{ id = '*'; name = 'bad'; size = 1; sizeKnown = $true },
    [pscustomobject]@{ id = 'ABCDEF0123456789'; name = 'ok'; size = 2; sizeKnown = $true }) }
}
function Get-HaveIds { @{} }
function Get-DS { param([switch]$Fresh) ,@() }
function Stop-DS { 'stopped' }
function Start-DS { 'started' }
Reset-State
$null = Invoke-AddServer '33333333-3333-3333-3333-333333333333'
Check 'Add server drops an invalid mod id' (@($serverList[0].mods).Count -eq 1 -and $serverList[0].mods[0].id -eq 'ABCDEF0123456789')
Check 'the queue holds only the valid id' (@((Get-Content $Cfg -Raw | ConvertFrom-Json).game.mods).Count -eq 1)
. (Join-Path $PSScriptRoot 'dashboard-core.ps1')

$td2 = Join-Path $tmp 'trim-ids'
New-Item -ItemType Directory -Force (Join-Path $td2 'data'), (Join-Path $td2 'serverprofile\addons') | Out-Null
'{"game":{"name":"n","scenarioId":"s","mods":[{"modId":"*","name":"bad"}]}}' | Set-Content (Join-Path $td2 'data\batch1-serverconfig.json')
$env:RFMM_HOME = $td2; $env:RFMM_DATA = Join-Path $td2 'data'
$trimIds = try { (& (Join-Path $PSScriptRoot 'trim-config.ps1') 2>&1) -join ' ' } catch { "ERROR: $_" }
$env:RFMM_HOME = $oldHome; $env:RFMM_DATA = $oldData
Check 'trim skips an invalid queued id' ($trimIds -match 'invalid mod id')

Write-Host 'item 4: an unreadable queue is not an empty queue'
$q1 = Join-Path $tmp 'queue-ok.json'
'{"game":{"name":"n","scenarioId":"s","mods":[{"modId":"ABCDEF0123456789","name":"m"}]}}' | Set-Content $q1
$got = Get-Queued $q1
Check 'a readable queue returns its mods' (@($got).Count -eq 1)
'{"game":{"name":"n","scenarioId":"s","mods":[]}}' | Set-Content $q1
$gotEmpty = Get-Queued $q1
Check 'a readable empty queue is an empty array' ($null -ne $gotEmpty -and @($gotEmpty).Count -eq 0)
'{"game":{"name":"n","scenarioId":"s","mods":null}}' | Set-Content $q1
$gotNull = Get-Queued $q1
Check 'mods null is an empty array, not a failure' ($null -ne $gotNull -and @($gotNull).Count -eq 0)
'not json at all' | Set-Content $q1
Check 'malformed json returns null' ($null -eq (Get-Queued $q1))
'{"game":{"mods":{"modId":"ABCDEF0123456789"}}}' | Set-Content $q1
Check 'a mod object cannot be mistaken for a readable mod list' ($null -eq (Get-Queued $q1))
'{"game":[]}' | Set-Content $q1
Check 'an invalid game section cannot be mistaken for an empty queue' ($null -eq (Get-Queued $q1))
$q2 = Join-Path $tmp 'queue-locked.json'
'{"game":{"name":"n","scenarioId":"s","mods":[]}}' | Set-Content $q2
$qh = [IO.File]::Open($q2, 'Open', 'Read', 'None')
$locked = Get-Queued $q2
$qh.Close()
Check 'an unreadable file returns null' ($null -eq $locked)

Write-Host 'item 5: corrupt state and legal dot names'
$dots = Join-Path $tmp 'dots\Add_0A0B0C0D0E0F0102'
New-Item -ItemType Directory -Force $dots | Out-Null
[IO.File]::WriteAllText((Join-Path $dots 'a..b.pak'), 'abc')
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "a..b.pak", "size": 3 } ] } } ] } }' | Set-Content (Join-Path $dots 'meta')
Check 'a name like a..b.pak is a legal file' (Test-AddonComplete $dots)
$esc = Join-Path $tmp 'dots\Add_0A0B0C0D0E0F0304'
New-Item -ItemType Directory -Force $esc | Out-Null
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "..\\outside.pak", "size": 3 } ] } } ] } }' | Set-Content (Join-Path $esc 'meta')
Check 'a .. segment is still rejected' (-not (Test-AddonComplete $esc))

'not json' | Set-Content (Join-Path $Data 'skipped.json')
$script:skippedAt = (Get-Date).AddMinutes(-10)
$skipped = try { @(Get-SkippedNames) } catch { 'THREW' }
Check 'a corrupt skipped.json does not break /status' ($skipped -notcontains 'THREW')

Reset-State
Remove-Item $Sizes -Force -ErrorAction SilentlyContinue
function Get-Detail {
  param($Id)
  [pscustomobject]@{ name = 'S'; passwordProtected = $false; mods = @(
    [pscustomobject]@{ id = 'ABCDEF0123456789'; name = 'ok'; size = 10; sizeKnown = $true }) }
}
function Get-HaveIds { @{} }
function Get-DS { param([switch]$Fresh) ,@() }
function Stop-DS { 'stopped' }
function Start-DS { 'started' }
$szErr = $null
try { $null = Invoke-AddServer '44444444-4444-4444-4444-444444444444' } catch { $szErr = $_ }
$szNow = if (Test-Path $Sizes) { Get-Content $Sizes -Raw | ConvertFrom-Json } else { $null }
Check 'a missing sizes file does not break add server' ($null -eq $szErr)
Check 'the size of the new mod is recorded' ($szNow -and $szNow.mods.ABCDEF0123456789.bytes -eq 10)
. (Join-Path $PSScriptRoot 'dashboard-core.ps1')

Write-Host 'item 6: config updates are serialised'
Reset-State
$uout = Update-Cfg { param($cfg) $cfg.game.mods = @([pscustomobject]@{ modId = 'ABCDEF0123456789'; name = 'x' }); 'done' } $Cfg
$usaved = Get-Content $Cfg -Raw | ConvertFrom-Json
Check 'Update-Cfg saves the change' (@($usaved.game.mods).Count -eq 1)
Check 'Update-Cfg returns the block output' ($uout -eq 'done')
$malformedCfg = Join-Path $tmp 'malformed-engine.json'
'{"game":' | Set-Content -LiteralPath $malformedCfg
$malformedBefore = Get-Content -LiteralPath $malformedCfg -Raw
$writeError = $null
try { Update-Cfg { param($cfg) $cfg.game.mods = @() } $malformedCfg | Out-Null } catch { $writeError = $_ }
Check 'a queue mutation preserves a malformed config' ($writeError -and (Get-Content -LiteralPath $malformedCfg -Raw) -eq $malformedBefore)
Check 'an exact config argument identifies the engine' (Test-EngineCommandLine '"ArmaReforgerServer.exe" -config "C:/My Mods/queue.json"' 'C:/My Mods/queue.json')
Check 'another engine with a similarly named config is ignored' (!(Test-EngineCommandLine '"ArmaReforgerServer.exe" -config "C:/My Mods/queue.json.bak"' 'C:/My Mods/queue.json'))
Check 'the config path in an unrelated argument is ignored' (!(Test-EngineCommandLine '"ArmaReforgerServer.exe" -profile "C:/My Mods/queue.json"' 'C:/My Mods/queue.json'))

$stateScript = Join-Path $PSScriptRoot 'state.ps1'
$hold2 = Start-Job -ArgumentList $tmp,$stateScript -ScriptBlock {
  param($d,$state)
  . $state
  $m = Lock-Engine 5000
  if (!$m) { throw 'Could not acquire the fixture lock.' }
  New-Item -ItemType File -Force (Join-Path $d 'held2.lock') | Out-Null
  Start-Sleep -Milliseconds 3000
  $m.ReleaseMutex()
}
foreach ($i in 1..50) { if (Test-Path (Join-Path $tmp 'held2.lock')) { break }; Start-Sleep -Milliseconds 100 }
$beforeCfg = Get-Content $Cfg -Raw
$uerr = $null
try { Update-Cfg { param($cfg) $cfg.game.mods = @() } $Cfg 300 | Out-Null } catch { $uerr = $_ }
Check 'Update-Cfg refuses while another process holds the lock' ($null -ne $uerr)
Check 'Update-Cfg wrote nothing without the lock' ((Get-Content $Cfg -Raw) -eq $beforeCfg)
$null = Wait-Job $hold2 -Timeout 20000
Remove-Job $hold2 -Force -ErrorAction SilentlyContinue

Write-Host 'UTF-8 Workshop responses'
& {
  . (Join-Path $PSScriptRoot 'workshop-api.ps1')
  $name = ([string][char]0x65E5) + [char]0x672C + ' ' + [char]0x00D7
  $bytes = [Text.Encoding]::UTF8.GetBytes(('{"name":"' + $name + '"}'))
  $fixture = [IO.MemoryStream]::new($bytes)
  try {
    $reply = Read-WorkshopJson $fixture 512 ([Threading.CancellationToken]::None)
    Check 'server names preserve their UTF-8 characters' ($reply.name -ceq $name)
    $fixture.Position = 0
    $rejected = $false
    try { $null = Read-WorkshopJson $fixture 8 ([Threading.CancellationToken]::None) }
    catch { $rejected = $_.Exception.Message -match 'too large' }
    Check 'streaming Workshop reads enforce the decoded size limit' $rejected
  } finally { $fixture.Dispose() }
  $malformed = [Text.Encoding]::ASCII.GetBytes('{"name":"?broken"}')
  $malformed[[Array]::IndexOf($malformed, [byte]63)] = 255
  $fixture = [IO.MemoryStream]::new($malformed)
  try {
    $rejected = try { $null = Read-WorkshopJson $fixture 512 ([Threading.CancellationToken]::None); $false }
      catch { $_.Exception.Message -match 'not valid UTF-8' }
    Check 'invalid Workshop UTF-8 is rejected before it reaches the dashboard' $rejected
  } finally { $fixture.Dispose() }
  $rejected = $false
  try { $null = Get-WorkshopUri 'http://example.invalid/' } catch { $rejected = $true }
  Check 'public Workshop URLs require HTTPS' $rejected
}

Write-Host 'item 8: the dependency crawl is bounded'
Reset-State
function Get-Detail { param($Id) [pscustomobject]@{ name = 'S'; passwordProtected = $false; mods = @() } }
function Get-HaveIds { @{} }
function Get-DS { param([switch]$Fresh) ,@() }
function Stop-DS { 'stopped' }
function Start-DS { 'started' }
function Get-ModDeps { param($Id) @(1..300 | ForEach-Object { [pscustomobject]@{ id = ('{0:X16}' -f $_); name = "dep$_"; size = 1 } }) }
$amsg = Invoke-AddMod 'ABCDEF0123456789'
$queuedNow = @((Get-Content $Cfg -Raw | ConvertFrom-Json).game.mods)
Check 'the crawl stops at the 200 mod cap' ($queuedNow.Count -le 200 -and $queuedNow.Count -ge 2)
Check 'the message says the dependency walk was cut' ($amsg -match 'limit')
. (Join-Path $PSScriptRoot 'dashboard-core.ps1')
. (Join-Path $PSScriptRoot 'state.ps1')

Write-Host 'item 10: handler behaviour'
function Get-HaveIds { @{} }
function Get-DS { param([switch]$Fresh) ,@() }
function Stop-DS { 'stopped' }
function Start-DS { 'started' }
function Invoke-WorkshopApi { param($Uri, $Headers, $Method, $Body, $ContentType, $TimeoutSec)
  if ("$Uri" -match '/mods/([0-9A-Fa-f]{16})$') { return [pscustomobject]@{ mod = [pscustomobject]@{ id = $Matches[1].ToUpper(); name = 'Mod'; size = 10 } } }
  return [pscustomobject]@{ data = @() } }
function Get-ModDeps { param($Id) @() }

& {
  foreach ($record in @($null, @{ id = 'DDDDDDDDDDDDDDDD'; name = 'Other mod' },
      @{ id = 'ABCDEF0123456789'; name = 'Private mod'; private = $true })) {
    Reset-State
    function Invoke-WorkshopApi { @{ mod = $record } }
    $refused = try { $null = Invoke-AddMod 'ABCDEF0123456789'; $false } catch { $_.Exception.Message -match 'public Workshop' }
    Check 'an unavailable Workshop record leaves the queue alone' ($refused -and !((Get-Cfg).game.mods.Count))
  }
}

Reset-State
$null = Invoke-AddMod 'ABCDEF0123456789'
Check 'add mod queues the mod once' (@((Get-Content $Cfg -Raw | ConvertFrom-Json).game.mods).Count -eq 1)
$again = Invoke-AddMod 'ABCDEF0123456789'
Check 'add mod short-circuits when already queued' ($again -match 'already queued')

& {
  $pause = Join-Path $Data 'paused.flag'
  New-Item -ItemType File -Path $pause -Force | Out-Null
  try {
    function Start-DS { throw 'unexpected start' }
    $added = Add-QueuedMods @([pscustomobject]@{ modId = 'DDDDDDDDDDDDDDDD'; name = 'Later' })
    Check 'adding to a paused queue does not start it' (
      $added.count -eq 1 -and $added.note -match 'remain paused' -and (Get-Cfg).game.mods.Count -eq 2)
  } finally { Remove-Item -LiteralPath $pause }
  Reset-State
  function Get-ModDeps { @(@{ id = '58D0FB3206B6F859'; name = 'Reforger' }, @{ id = '6566A2D70498DA6B'; name = 'Rally' }) }
  $null = Invoke-AddMod 'ABCDEF0123456789'
  Check 'direct Workshop downloads skip dependencies shipped with the game' ((Get-Cfg).game.mods.Count -eq 1)
}

& {
  Reset-State
  $id = 'ABCDEF0123456789'
  $script:directoryCache['mods?page=1&sort=popularity'] = @{ expires = [datetime]::UtcNow.AddMinutes(1)
    response = @{ data = @(@{ id = $id; name = 'Catalog mod'; size = 10 }) } }
  function Invoke-WorkshopApi { throw 'The catalog result should avoid a mod detail request.' }
  function Get-ModDeps { throw [TimeoutException]::new('Dependency request timed out.') }
  $result = Invoke-AddMod $id
  Check 'a listed Workshop mod queues even while dependency metadata times out' (
    (Get-Cfg).game.mods[0].name -eq 'Catalog mod' -and $result -match 'could not verify all dependencies')

  Reset-State
  $script:modLookupAttempts = 0
  function Invoke-WorkshopApi {
    $script:modLookupAttempts++
    if ($script:modLookupAttempts -eq 1) { throw [TimeoutException]::new('First request timed out.') }
    @{ mod = @{ id = $id; name = 'Retried mod'; dependencies = @() } }
  }
  $null = Invoke-AddMod $id
  Check 'an uncached Workshop lookup retries once and queues after a successful response' (
    $script:modLookupAttempts -eq 2 -and (Get-Cfg).game.mods[0].name -eq 'Retried mod')
}

function Get-DS { param([switch]$Fresh) ,@('running engine') }
$script:duplicateStops = 0
function Stop-DS { $script:duplicateStops++ }
$duplicate = Add-QueuedMods @([pscustomobject]@{ modId = 'ABCDEF0123456789'; name = 'Mod' })
Check 'adding a queued mod keeps the active engine running' ($duplicate.count -eq 0 -and $script:duplicateStops -eq 0)
function Get-DS { param([switch]$Fresh) ,@() }
function Stop-DS { 'stopped' }

$script:queueReads = 0
$readConfigSource = (Get-Command Read-EngineConfig).ScriptBlock
function Read-EngineConfig([string]$Path) { $script:queueReads++; & $readConfigSource $Path }
$ReadOnly = $true
$firstRead = Get-Cfg
$secondRead = Get-Cfg
Check 'the status worker parses an unchanged queue once' ($script:queueReads -eq 1 -and $secondRead.game.mods.Count -eq $firstRead.game.mods.Count)
$changedConfig = $firstRead | ConvertTo-Json -Depth 6 | ConvertFrom-Json
$changedConfig.game.mods = @()
Save-Json $changedConfig $Cfg
Check 'the status worker sees an atomically replaced queue' (@((Get-Cfg).game.mods).Count -eq 0 -and $script:queueReads -eq 2)
$ReadOnly = $false
. (Join-Path $PSScriptRoot 'state.ps1')

Reset-State
function Get-HaveIds { @{ 'ABCDEF0123456789' = $true } }
$inst = Invoke-AddMod 'ABCDEF0123456789'
Check 'add mod short-circuits when already installed' ($inst -match 'already installed')

Reset-State
function Get-Detail { param($Id) [pscustomobject]@{ name = 'S'; passwordProtected = $false; mods = @(
  [pscustomobject]@{ id = 'ABCDEF0123456789'; name = 'M'; size = 10; sizeKnown = $true }) } }
$srvInst = Invoke-AddServer '55555555-5555-5555-5555-555555555555'
Check 'add server still lists a server whose mods are installed' ($srvInst -match 'is in the list' -and @($serverList).Count -eq 1)
Check 'that server added nothing to the queue' (@((Get-Content $Cfg -Raw | ConvertFrom-Json).game.mods).Count -eq 0)

Reset-State
$script:installedFixture = @{}
function Get-HaveIds { $script:installedFixture }
Update-Cfg { param($config) $config.game.mods = @([pscustomobject]@{ modId = 'ABCDEF0123456789'; name = 'Waiting' }) } $Cfg | Out-Null
$null = Invoke-AddServer '55555555-5555-5555-5555-555555555555'
Check 'adding an already queued server mod leaves the installed cache unchanged' (!$script:installedFixture.ContainsKey('ABCDEF0123456789'))

Reset-State
function Get-Detail { param($Id) [pscustomobject]@{ name = 'Pinned'; passwordProtected = $false; mods = @(
  [pscustomobject]@{ id = 'ABCDEF0123456789'; name = 'M'; version = '1.2.3'; size = 10; sizeKnown = $true }) } }
$script:installedFixture = @{ 'ABCDEF0123456789' = $true }
Update-Cfg { param($config) $config.game.mods = @([pscustomobject]@{ modId = 'ABCDEF0123456789'; name = 'Waiting' }) } $Cfg | Out-Null
$null = Invoke-AddServer '55555555-5555-5555-5555-555555555555'
$waiting = @((Get-Cfg).game.mods)
Check 'tracking a server leaves the existing queue entry alone' ($waiting.Count -eq 1 -and $waiting[0].name -eq 'Waiting' -and !$waiting[0].version)
$null = Invoke-ClearQueue
$null = Invoke-ResumeAll
Check 'resuming saved server mods skips an installed ID' (!(Get-Cfg).game.mods.Count)
$null = Invoke-QueueServer '55555555-5555-5555-5555-555555555555'
Check 'queue first skips an installed ID' (!(Get-Cfg).game.mods.Count)

$script:installedFixture = @{}
$null = Invoke-QueueServer '55555555-5555-5555-5555-555555555555'
Check 'queue first queues a missing ID without a version pin' ((Get-Cfg).game.mods.Count -eq 1 -and !(Get-Cfg).game.mods[0].version)
$required = [ordered]@{ 'ABCDEF0123456789' = @{ id = 'ABCDEF0123456789'; name = 'M'; version = '2.0.0' } }
$result = Add-MissingToQueue $required
Check 'a second server requesting a different version shares the existing queue entry' (
  $result.count -eq 0 -and (Get-Cfg).game.mods.Count -eq 1 -and !(Get-Cfg).game.mods[0].version)
$revisionBeforeRefresh = [string](Get-QueueRevision)
$null = Invoke-ClearQueue
$result = Add-MissingToQueue $required -QueueRevision $revisionBeforeRefresh
Check 'a refresh started before clear cannot repopulate the queue' ($result.queueChanged -and !((Get-Cfg).game.mods.Count))

Reset-State
$script:serverList = @([pscustomobject]@{ id = '66666666-6666-6666-6666-666666666666'; name = 'S'; mods = @(
  [pscustomobject]@{ id = '0000000000000010'; name = 'm1'; e = 1 },
  [pscustomobject]@{ id = '0000000000000010'; name = 'm1 duplicate'; e = 1 },
  [pscustomobject]@{ id = '0000000000000011'; name = 'm2'; e = 1 }) })
$script:sizeMap = @{ '0000000000000010' = @{ name = 'm1'; bytes = 1 }; '0000000000000011' = @{ name = 'm2'; bytes = 1 }; '0000000000000012' = @{ name = 'm3'; bytes = 1 } }
function Get-HaveIds { @{ '0000000000000011' = $true } }
Update-Cfg {
  param($cfg)
  $cfg.game.mods = @(@{ modId = '0000000000000012'; name = 'm3'; version = '1.2.3' }, @{ modId = '0000000000000010'; name = 'shared' })
} $Cfg | Out-Null
$sizeMap['0000000000000013'] = @{ name = 'removed'; bytes = 1 }
$null = Invoke-QueueServer '66666666-6666-6666-6666-666666666666'
$qmods = @((Get-Content $Cfg -Raw | ConvertFrom-Json).game.mods)
Check 'queue first puts the missing server mods first, then the rest' ($qmods.Count -eq 2 -and $qmods[0].modId -eq '0000000000000010' -and $qmods[1].modId -eq '0000000000000012' -and $qmods[1].version -eq '1.2.3')
Check 'overlapping mods appear once in the priority batch' (@(Get-PriorityQueue (Get-Cfg)).Count -eq 1)
& {
  function Get-DS { param([switch]$Fresh) ,@() }
  $pause = Join-Path $Data 'paused.flag'
  New-Item -ItemType File -Path $pause -Force | Out-Null
  try {
    $priorityMessage = Invoke-QueueServer '66666666-6666-6666-6666-666666666666'
    Check 'queue first respects an existing pause' ($priorityMessage -match 'remain paused')
  } finally { Remove-Item -LiteralPath $pause }
}

Reset-State
function Get-HaveIds { @{} }
$null = Invoke-AddMod 'ABCDEF0123456789'
$cmsg = Invoke-ClearQueue
Check 'clear queue empties it' (@((Get-Content $Cfg -Raw | ConvertFrom-Json).game.mods).Count -eq 0 -and $cmsg -match 'queue cleared')

Reset-State
$null = Invoke-AddMod 'ABCDEF0123456789'
Update-Cfg { param($cfg) $cfg.game.mods += [pscustomobject]@{ modId = '0000000000000020'; name = 'Other' } } $Cfg | Out-Null
$null = Invoke-RemoveQueuedMod 'abcdef0123456789'
$remaining = @((Get-Cfg).game.mods)
Check 'remove one mod preserves the other download' ($remaining.Count -eq 1 -and $remaining[0].modId -eq '0000000000000020')
$null = Invoke-ResumeAll
Check 'bulk queue does not restore a removed standalone mod from size history' (@((Get-Cfg).game.mods).Count -eq 1)

Reset-State
$script:sizeMap = @{}
$want = [ordered]@{ '0000000000000020' = @{ id = '0000000000000020'; name = 'a' }
  '0000000000000021' = @{ id = '0000000000000021'; name = 'b' } }
Update-Cfg { param($cfg) $cfg.game.mods = @([pscustomobject]@{ modId = '0000000000000021'; name = 'b' }) } $Cfg | Out-Null
$qres = Add-MissingToQueue $want
$qafter = @((Get-Content $Cfg -Raw | ConvertFrom-Json).game.mods)
Check 'add missing queues only what is missing' ($qres.count -eq 1 -and $qafter.Count -eq 2)

Reset-State
$depIds = @{ 'ABCDEF0123456789' = '0000000000000001'; '0000000000000001' = '0000000000000002'; '0000000000000002' = '0000000000000003'; '0000000000000003' = '0000000000000004' }
function Get-ModDeps { param($Id) if ($depIds.ContainsKey($Id)) { @([pscustomobject]@{ id = $depIds[$Id]; name = 'd'; size = 1 }) } else { @() } }
$null = Invoke-AddMod 'ABCDEF0123456789'
$depthMods = @((Get-Content $Cfg -Raw | ConvertFrom-Json).game.mods | ForEach-Object { $_.modId })
Check 'the dependency depth cap stops at three levels' ($depthMods.Count -eq 4 -and $depthMods -notcontains '0000000000000004')
. (Join-Path $PSScriptRoot 'dashboard-core.ps1')
. (Join-Path $PSScriptRoot 'state.ps1')

Write-Host 'download progress uses the current batch'
Reset-State
. (Join-Path $PSScriptRoot 'dashboard-core.ps1')
$recentFixture = @(
  @{ id = 'AAAAAAAAAAAAAAAA'; name = 'Latest'; b = 13; version = '1.0.0' }
  @{ id = 'BBBBBBBBBBBBBBBB'; name = 'Older'; b = 5; version = '1.0.0' }
)
$previousRevision = Get-RecentRevision $recentFixture
$recentFixture[1].version = '2.0.0'
Check 'a changed mod version anywhere in the library refreshes the installed list' (
  (Get-RecentRevision $recentFixture) -ne $previousRevision)
function Get-DS { param([switch]$Fresh) ,@() }
function Get-Log { }
function Get-ClientIds { @() }
function Get-AddonsBytes { 9999 }
function Get-SkippedNames { @() }
function Get-DirMap { $script:fixtureDirs }
function Test-AddonComplete { param($Directory, $Modified) $script:fixtureComplete }
$script:fixtureComplete = $false
$script:fixtureDirs = @{ 'ABCDEF0123456789' = @{ bytes = 5; mtime = Get-Date; path = 'fixture' } }
$script:sizeMap = @{ 'ABCDEF0123456789' = @{ bytes = 10 }; '0000000000000020' = @{ bytes = 9999 } }
# Get-Status reloads the sizes file when it changes (a second worker may have written
# it), so the fixture must exist on disk as well as in memory
'{"totalBytes":10009,"mods":{"ABCDEF0123456789":{"bytes":10},"0000000000000020":{"bytes":9999}}}' | Set-Content $Sizes
$script:sizeFileStamp = $null
Update-Cfg { param($cfg) $cfg.game.mods = @([pscustomobject]@{ modId = 'ABCDEF0123456789'; name = 'Active' }) } $Cfg | Out-Null
$status = Get-Status
Check 'progress ignores allocated files and the historical library' ($status.totalB -eq 10 -and $status.doneB -eq 0 -and $status.pct -eq 0)
Check 'status ships a completed revision, not the whole list' ($status.recentRev -and $null -eq $status.PSObject.Properties['recent'])
$transferLog = Join-Path $tmp 'transfer.log'
$transferNow = Get-Date
$stamp = $transferNow.ToString('HH:mm:ss.fff')
@("$stamp  BACKEND      : Fixture: [======>_____________] 79% 8680/11000 MB",
  "$stamp  BACKEND      : Download speed 7876.49 KB/s") | Set-Content -LiteralPath $transferLog
$report = Get-TransferSnapshot (Get-Item -LiteralPath $transferLog) $transferNow $transferNow.AddMinutes(-1)
Check 'reported bytes and speed come from the engine log' ($report.mods.Fixture.b -eq 8680MB -and $report.mods.Fixture.expB -eq 11000MB -and $report.speedB -eq [Math]::Round(7876.49 * 1KB))
$staleReport = Get-TransferSnapshot (Get-Item -LiteralPath $transferLog) $transferNow.AddSeconds(31) $transferNow.AddMinutes(-1)
Check 'old speed is withheld rather than shown as current' ($staleReport.speedB -eq 0)
& {
  function Get-DS { ,@([pscustomobject]@{ StartTime = $transferNow.AddMinutes(-1) }) }
  function Get-Log { Get-Item -LiteralPath $transferLog }
  Update-Cfg { param($cfg) $cfg.game.mods[0].name = 'Fixture' } $Cfg | Out-Null
  $script:batchRev = [string](Get-QueueRevision)
  $script:modHigh = $null
  $firstActive = try { Get-Status } catch { Write-Host $_.Exception.Message }
  Check 'first active status initializes per-mod progress without a revision change' ($firstActive -and $firstActive.active[0].b -eq 8680MB)
  $script:batchRev = $null; $script:modHigh = @{}
  $large = Get-Status
  Check 'status supports downloads above the 32-bit byte limit' ($large.doneB -eq 8680MB -and $large.totalB -eq 11000MB -and $large.pctF -gt 78)
  "$stamp BACKEND      : Addon Download started ABCDEF0123456789 - Active from log" | Set-Content -LiteralPath $transferLog
  $script:modHigh = @{}; $script:modSizes = @{}   # isolate this fixture from earlier measurements
  $started = Get-Status
  Check 'active mod appears before the first byte report' ($started.active[0].id -eq 'ABCDEF0123456789' -and $started.active[0].name -eq 'Active from log' -and $null -eq $started.active[0].b)
  Check 'Workshop size is available before the first byte report' ($started.active[0].expB -eq 10)
  $cacheFixture = Join-Path $tmp 'sample-transfer'
  $chunkDir = Join-Path $cacheFixture 'temp'
  [void][IO.Directory]::CreateDirectory($chunkDir)
  [IO.File]::WriteAllBytes((Join-Path $chunkDir 'chunk'), [byte[]](1,2,3))
  $script:fixtureDirs['ABCDEF0123456789'].path = $cacheFixture
  $oldStamp = $transferNow.AddSeconds(-45).ToString('HH:mm:ss.fff')
  "$oldStamp BACKEND : Addon Download started ABCDEF0123456789 - Quiet mod" | Set-Content -LiteralPath $transferLog
  $script:modHigh = @{}
  $quiet = Get-Status
  Check 'cache growth refreshes quiet transfers and counts toward progress' ($quiet.active[0].age -lt 30 -and $quiet.active[0].cachedB -eq 3 -and $quiet.active[0].b -eq 3 -and $quiet.active[0].fromCache)
  Check 'the batch includes the active cache before the first engine byte report' ($quiet.doneB -eq 3 -and $quiet.pctF -eq 30)
  $packageFile = Join-Path $cacheFixture 'data002.pak'
  $allocatedFile = Join-Path $cacheFixture 'preallocated.pak'
  $packageMeta = Join-Path $cacheFixture 'meta'
  [IO.File]::WriteAllBytes($packageFile, [byte[]]::new(8))
  [IO.File]::WriteAllBytes($allocatedFile, [byte[]]::new(10))
  '{"meta":{"selectedRev":0,"versions":[{"package":{"files":[{"name":"data002.pak","size":10},{"name":"preallocated.pak","size":10}]}}]}}' |
    Set-Content -LiteralPath $packageMeta
  $writing = Get-Status
  Check 'growing package output advances the row and batch without double-counting or preallocation' (
    $writing.active[0].b -eq 4 -and $writing.doneB -eq 4 -and $writing.pctF -eq 40)
  Remove-Item -LiteralPath $packageFile, $allocatedFile, $packageMeta -Force
  $encoding = [Text.UTF8Encoding]::new($false)
  [IO.File]::AppendAllText($transferLog, ("unrelated engine output" + [Environment]::NewLine) * 200, $encoding)
  [IO.File]::AppendAllText($transferLog, "$stamp BACKEND : Quiet mod: [====] 25% 1/4", $encoding)
  $script:modHigh = @{}
  $pendingLine = Get-Status
  Check 'unfinished log lines do not fabricate measurements' ($pendingLine.active[0].name -eq 'Quiet mod' -and $pendingLine.active[0].fromCache -and $pendingLine.active[0].b -eq 3)
  [IO.File]::AppendAllText($transferLog, " MB" + [Environment]::NewLine, $encoding)
  $script:modHigh = @{}
  $continued = Get-Status
  Check 'next poll consumes the completed line after more than 160 unrelated entries' ($continued.active[0].b -eq 1MB -and $continued.active[0].expB -eq 4MB)
  [IO.File]::AppendAllLines($transferLog, [string[]]@("$stamp BACKEND : Failed to fetch addon details", "$stamp BACKEND : Addon Download started ABCDEF0123456789 - Quiet mod"), $encoding)
  $retried = Get-Status
  Check 'a generic lookup failure and repeated start keep the active transfer and its progress' (
    $retried.active[0].id -eq 'ABCDEF0123456789' -and $retried.active[0].reportedB -eq 1MB -and $retried.active[0].age -lt 30)
  $stoppedLog = @("$stamp BACKEND : Addon Download started ABCDEF0123456789 - Active from log",
    "$stamp BACKEND : Server registered")
  $stoppedLog | Set-Content -LiteralPath $transferLog
  $script:modHigh = @{}
  $idle = Get-Status
  Check 'a server that has registered is no longer downloading' ($idle.running -and !$idle.active.Count -and $idle.speedB -eq 0)
  # the engine rewrites its log while it assembles a mod; a lower report must not
  # move the batch or the mod backwards
  Set-Content -LiteralPath $transferLog "$stamp BACKEND : Fixture: [====] 40% 4400/11000 MB"
  $script:modHigh = @{ 'ABCDEF0123456789' = [double]8680MB }
  $script:modSizes = @{ 'ABCDEF0123456789' = [double]11000MB }
  $back = Get-Status
  Check 'progress does not go backwards when the engine reports a smaller value' ($back.doneB -ge 8680MB -and $back.pctF -ge 78)
  Check 'an active mod keeps its highest measured bytes' ($back.active[0].b -ge 8680MB)
  Set-Content -LiteralPath $transferLog "$stamp BACKEND : Fixture: [====] 90% 7200/8000 MB"
  $corrected = Get-Status
  Check 'a corrected engine size replaces a larger stale batch estimate' (
    $corrected.totalB -eq 8000MB -and $corrected.doneB -eq 7200MB -and
    $corrected.queue[0].expB -eq 8000MB -and !$corrected.queue[0].estimated)
}
$script:fixtureComplete = $true
$status = Get-Status
Check 'progress resets when the last queued mod completes' ($status.totalB -eq 0 -and $status.doneB -eq 0 -and $status.pct -eq 0 -and !$status.queue.Count)
& {
  function Get-Log { Get-Item -LiteralPath $transferLog }
  Set-Content -LiteralPath $transferLog "$stamp SCRIPT (E): Can't compile `"Game`" script module!"
  $compileStatus = Get-Status
  Check 'compile failures remain visible after the downloaded mod leaves the queue' (
    $compileStatus.engineCompileFailed -and !$compileStatus.queue.Count)
  Set-Content -LiteralPath $transferLog "$stamp SCRIPT (W): Obsolete function"
  Check 'a clean engine log clears the compile warning' (!(Get-Status).engineCompileFailed)
}
$script:fixtureComplete = $false
& {
  . (Join-Path $PSScriptRoot 'state.ps1')
  $Addons = Join-Path $tmp 'finish-fast'
  $modDir = Join-Path $Addons 'Fixture_ABCDEF0123456789'
  $tempDir = Join-Path $modDir 'temp'
  [void][IO.Directory]::CreateDirectory($tempDir)
  $meta = Join-Path $modDir 'meta'
  [IO.File]::WriteAllBytes((Join-Path $modDir 'data.pak'), [byte[]]::new(4))
  [IO.File]::WriteAllText($meta, '{"meta":{"selectedRev":0,"versions":[{"version":"1.0.0","package":{"files":[{"name":"data.pak","size":4}]}}]}}')
  $script:inventory = @{ dirs = @{}; client = @(); installed = @{}; versions = @{}; recent = @(); bytes = 0 }
  function Get-StatusInventory { $script:inventory }
  function Get-DS { ,@([pscustomobject]@{ StartTime = $transferNow.AddMinutes(-1) }) }
  function Get-Log { Get-Item -LiteralPath $transferLog }
  Set-Content -LiteralPath $transferLog "$stamp BACKEND : Addon Download started ABCDEF0123456789 - Fixture"
  Update-Cfg {
    param($config)
    $config.game.mods = @(
      [pscustomobject]@{ modId = 'ABCDEF0123456789'; name = 'Fixture'; version = '2.0.0' },
      [pscustomobject]@{ modId = '0011223344556677'; name = 'Next'; size = 10 }
    )
  } $Cfg | Out-Null
  Check 'a full-sized transfer still in temp stays queued' ((Get-Status).queue.Count -eq 2)
  Remove-Item -LiteralPath $tempDir
  $script:inventory.recent = @(@{ id = 'ABCDEF0123456789'; name = 'Fixture'; b = 4; version = '1.0.0' })
  $completed = Get-Status
  Check 'the next status poll counts a complete mod even with a legacy version pin' (
    $completed.doneCount -eq 1 -and $completed.queue.Count -eq 1 -and
    $completed.queue[0].id -eq '0011223344556677' -and 'ABCDEF0123456789' -in $completed.installedIds)
  $recentDownloads = @(Get-RecentDownloads (Get-StatusInventory))
  Check 'recent downloads report the installed revision on the same poll' (
    $recentDownloads[0].id -eq 'ABCDEF0123456789' -and $recentDownloads[0].version -eq '1.0.0')
}
$null = Invoke-ClearQueue
$start = Invoke-StartQueue
Check 'Start leaves a cleared queue empty even when the partial still exists' ($start -match 'queue is empty' -and !@((Get-Cfg).game.mods).Count)
. (Join-Path $PSScriptRoot 'state.ps1')

Write-Host 'cancel removes tracked partials and preserves installed packages'
. (Join-Path $PSScriptRoot 'preset-manager.ps1')
& {
  $cancelRoot = Join-Path $tmp 'cancel-fixture'
  $Data = Join-Path $cancelRoot 'data'
  $DsProfile = Join-Path $cancelRoot 'serverprofile'
  $Addons = Join-Path $DsProfile 'addons'
  $Cfg = Join-Path $Data 'batch1-serverconfig.json'
  New-Item -ItemType Directory -Path $Data,$Addons -Force | Out-Null
  $partial = Join-Path $Addons 'Incomplete_AAAABBBBCCCCDDDD'
  $installed = Join-Path $Addons 'Installed_EEEEFFFF00001111'
  $external = Join-Path $Addons 'Untracked_1111222233334444'
  $patch = Join-Path $Addons 'Updating_2222333344445555'
  $patchTemp = Join-Path $patch 'temp'
  $older = Join-Path $Addons 'Older_3333444455556666'
  New-Item -ItemType Directory -Path $partial,$installed,$external,$patchTemp,$older -Force | Out-Null
  'half' | Set-Content -LiteralPath (Join-Path $partial 'partial.pak')
  'local' | Set-Content -LiteralPath (Join-Path $external 'partial.pak')
  'chunk' | Set-Content -LiteralPath (Join-Path $patchTemp 'chunk.pak')
  [IO.File]::WriteAllText((Join-Path $installed 'data.pak'), 'data')
  [IO.File]::WriteAllText((Join-Path $patch 'older.pak'), 'keep')
  [IO.File]::WriteAllText((Join-Path $older 'older.pak'), 'keep')
  '{"meta":{"selectedRev":0,"versions":[{"version":"1.0","package":{"files":[{"name":"older.pak","size":8}]}}]}}' |
    Set-Content -LiteralPath (Join-Path $older 'meta')
  '{"meta":{"selectedRev":0,"versions":[{"package":{"files":[{"name":"data.pak","size":4}]}}]}}' |
    Set-Content -LiteralPath (Join-Path $installed 'meta')
  '{"game":{"name":"Cancel","scenarioId":"fixture","mods":[{"modId":"AAAABBBBCCCCDDDD","name":"Incomplete","version":"1.0"},{"modId":"2222333344445555","name":"Updating","version":"2.0"},{"modId":"3333444455556666","name":"Older","version":"2.0"}]}}' |
    Set-Content -LiteralPath $Cfg
  Save-Json @{ retired = $true; updates = @(@{ modId = '2222333344445555'; version = '2.0' }) } (Join-Path $Data 'mod-update-batch.json')
  $sizeMap = @{ AAAABBBBCCCCDDDD = @{}; EEEEFFFF00001111 = @{} }
  $sizeMap['1111222233334444'] = @{}
  'project' | Set-Content -LiteralPath (Join-Path $external 'custom.gproj')
  function Stop-DS { 'paused' }
  function Get-Process {}
  function Get-EngineProcesses {}
  $result = Invoke-CancelDownloads
  Check 'cancel preserves a packed local project even with a tracked ID' (Test-Path (Join-Path $external 'custom.gproj'))
  Check 'cancel removes a first-time pinned download and preserves a package being updated' (
    $result -match 'Removed 2 partial downloads' -and !@((Get-Cfg).game.mods).Count -and
    !(Test-Path $partial) -and !(Test-Path $patchTemp) -and
    (Test-Path (Join-Path $patch 'older.pak')) -and (Test-Path (Join-Path $installed 'data.pak')) -and
    (Test-Path (Join-Path $external 'partial.pak')))
  Check 'cancel preserves files from a different installed version' (Test-Path (Join-Path $older 'older.pak'))
}

Write-Host 'item 13: braces in a mod name do not block the preset'
$bd = Join-Path $tmp 'preset-braces'
New-Item -ItemType Directory -Force (Join-Path $bd 'data'), (Join-Path $bd 'addons\Foo {Bar_AAAABBBBCCCCDDDD'), (Join-Path $bd 'addons\Baz}Qux_EEEEFFFF00001111') | Out-Null
[IO.File]::WriteAllText((Join-Path $bd 'addons\Foo {Bar_AAAABBBBCCCCDDDD\data.pak'), 'abc')
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "data.pak", "size": 3 } ] } } ] } }' | Set-Content (Join-Path $bd 'addons\Foo {Bar_AAAABBBBCCCCDDDD\meta')
[IO.File]::WriteAllText((Join-Path $bd 'addons\Baz}Qux_EEEEFFFF00001111\data.pak'), 'abcd')
'{ "meta": { "versions": [ { "package": { "files": [ { "name": "data.pak", "size": 4 } ] } } ] } }' | Set-Content (Join-Path $bd 'addons\Baz}Qux_EEEEFFFF00001111\meta')
@{ servers = @(@{ id = 'bbbbbbbb-0000-0000-0000-000000000000'; name = 'Brace Server'; mods = @(
  @{ id = 'AAAABBBBCCCCDDDD'; name = 'Foo {Bar' }, @{ id = 'EEEEFFFF00001111'; name = 'Baz}Qux' }) }) } |
  ConvertTo-Json -Depth 5 | Set-Content (Join-Path $bd 'data\batch1-servers.json')
$bconf = Join-Path $bd 'ReforgerGameSettings.conf'
"GameUserSettings {`r`n  SCR_WorkshopAddonManagerPresetStorage SCR_WorkshopAddonManagerPresetStorage `"{6AEA4081FE80EE32}`" {`r`n  }`r`n}" | Set-Content $bconf
$env:RFMM_DATA = Join-Path $bd 'data'
$bout = try { (& (Join-Path $PSScriptRoot 'make-preset.ps1') -ServerId 'bbbbbbbb-0000-0000-0000-000000000000' -ConfPath $bconf -AddonsDir (Join-Path $bd 'addons') 2>&1) -join ' ' } catch { "ERROR: $_" }
$env:RFMM_DATA = $oldData
$btext = Get-Content $bconf -Raw
Check 'a mod name with braces creates the preset' ($bout -match 'OK - preset')
Check 'the braces are replaced in the conf' ($btext -match 'm_sName "Foo \(Bar"' -and $btext -match 'm_sName "Baz\)Qux"')
Check 'the brace count still verifies' ($bout -match 'braces=[0-9]+/[0-9]+')

Write-Host 'item 11: the stop script targets only this folder''s helpers'
if ($IsLinux) {
  '  SKIP (windows only) the watchdog of that folder is stopped'
  '  SKIP (windows only) the addon mirror of that folder is stopped'
  '  SKIP (windows only) an unrelated process is left alone'
} else {
  $sr = Join-Path $tmp 'stop lab'
  $neighbor = Join-Path $tmp 'stop lab backup'
  New-Item -ItemType Directory -Force $sr,$neighbor | Out-Null
  $helpers = (Join-Path $sr 'watchdog.ps1'), (Join-Path $sr 'sync-addons.ps1'), (Join-Path $neighbor 'watchdog.ps1')
  $processes = @()
  try {
    foreach ($file in $helpers) {
      Set-Content -LiteralPath $file -Value 'Start-Sleep -Seconds 30'
      $processes += Start-Process powershell -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $file) -PassThru -WindowStyle Hidden
    }
    $processes += Start-Process powershell -ArgumentList '-NoProfile', '-Command', "Start-Sleep 30 # $($helpers[0])" -PassThru -WindowStyle Hidden
    $stopOut = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'stop.ps1') -Root $sr 2>&1
    Check 'the watchdog of that folder is stopped' ($processes[0].WaitForExit(3000))
    Check 'the addon mirror of that folder is stopped' ($processes[1].WaitForExit(3000))
    Check 'a similarly named checkout keeps its watchdog' (!$processes[2].HasExited)
    Check 'an unrelated process that mentions the helper is left alone' (!$processes[3].HasExited)
  } finally {
    foreach ($process in $processes) {
      if (!$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(3000) }
      $process.Dispose()
    }
  }
}

Write-Host 'engine lock (a held lock is never stolen)'
$hold = Start-Job -ArgumentList $tmp,$stateScript -ScriptBlock {
  param($d,$state)
  . $state
  $m = Lock-Engine 5000
  if (!$m) { throw 'Could not acquire the fixture lock.' }
  New-Item -ItemType File -Force (Join-Path $d 'held.lock') | Out-Null
  Start-Sleep -Milliseconds 4000
  $m.ReleaseMutex()
}
foreach ($i in 1..50) { if (Test-Path (Join-Path $tmp 'held.lock')) { break }; Start-Sleep -Milliseconds 100 }
$blocked = Lock-Engine 400
Check 'a held engine lock returns null instead of being stolen' ($null -eq $blocked)
$null = Wait-Job $hold -Timeout 20000
Remove-Job $hold -Force -ErrorAction SilentlyContinue
$free = Lock-Engine 5000
Check 'the lock is available again after the holder exits' ($null -ne $free)
if ($free) {
  $handle = if (!$IsLinux) { $free.SafeWaitHandle }
  Unlock-Engine $free
  if (!$IsLinux) { Check 'releasing a Windows engine lock disposes its handle' $handle.IsClosed }
}

Write-Host 'engine ownership (only the engine we started)'
$none = Get-OwnEngine (Join-Path $tmp 'no-such-config.json')
Check 'no match is an empty array, not $null' (($null -ne $none) -and (@($none).Count -eq 0))
if ($null -eq $none) { '       (the WMI query failed on this machine, so the check above cannot run)' }
Check 'no config path claims no engine'       ($null -eq (Get-OwnEngine ''))

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
""
Write-Host 'download progress without an engine report'
New-Item -ItemType Directory -Force $tmp | Out-Null
$snap1 = Resolve-TransferBytes $null 104857600 419430400
Check 'the measured cache counts as downloaded bytes' ($snap1.b -eq 104857600 -and $snap1.pct -eq 25 -and $snap1.fromCache)
$snap2 = Resolve-TransferBytes 209715200 104857600 419430400
Check 'a larger engine report wins over the cache' ($snap2.b -eq 209715200 -and -not $snap2.fromCache)
$snap3 = Resolve-TransferBytes $null 500 400
Check 'progress never exceeds the total' ($snap3.b -eq 400 -and $snap3.pct -eq 100)
Check 'no report and no cache is unknown' ($null -eq (Resolve-TransferBytes $null $null 400))

$tlog = Join-Path $tmp 'console.log'
$tnow = Get-Date
$tstamp = $tnow.ToString('HH:mm:ss.fff')
Set-Content $tlog "$tstamp BACKEND      : Addon Download started AAAABBBBCCCCDDDD - Huge Mod"
$tsnap = Get-TransferSnapshot ([IO.FileInfo]::new($tlog)) $tnow ($tnow.AddMinutes(-1))
Check 'the current mod is known before any progress line' ($tsnap.current.name -eq 'Huge Mod')
Check 'no byte report exists yet' ($tsnap.mods.Count -eq 0)
Add-Content $tlog "$tstamp BACKEND      : Huge Mod: [==] 50% 10/20 MB"
$tsnap2 = Get-TransferSnapshot ([IO.FileInfo]::new($tlog)) (Get-Date) ($tnow.AddMinutes(-1))
Check 'a progress line carries bytes' ($tsnap2.mods['Huge Mod'].b -eq 10MB -and $tsnap2.mods['Huge Mod'].expB -eq 20MB)

Write-Host 'installed version cache'
$vd = Join-Path $tmp 'versioned'
New-Item -ItemType Directory -Force $vd | Out-Null
Set-Content (Join-Path $vd 'meta') '{"meta":{"selectedRev":0,"versions":[{"version":"1.0.0"}]}}'
$iver1 = Get-InstalledVersion $vd
Check 'reads the selected version' ($iver1 -eq '1.0.0')
Set-Content (Join-Path $vd 'meta') '{"meta":{"selectedRev":0,"versions":[{"version":"1.0.1"}]}}'
$mfi = [IO.FileInfo]::new((Join-Path $vd 'meta')); $mfi.LastWriteTimeUtc = [datetime]::UtcNow.AddSeconds(1)
$iver2 = Get-InstalledVersion $vd
Check 'a rewritten meta invalidates the version cache' ($iver2 -eq '1.0.1')
Write-Host 'library scan reuses unchanged folders'
. (Join-Path $PSScriptRoot 'dashboard-core.ps1')   # a fixture above stubbed Get-DirMap
$lb = Join-Path $tmp 'library'
$modA = Join-Path $lb 'ModA_aaaabbbbccccdddd'
$modB = Join-Path $lb 'ModB_EEEEFFFF00001111'
New-Item -ItemType Directory -Force $modA, $modB | Out-Null
[IO.File]::WriteAllText((Join-Path $modA 'data.pak'), ('x' * 10))
[IO.File]::WriteAllText((Join-Path $modA 'meta'), 'm')
[IO.File]::WriteAllText((Join-Path $modB 'data.pak'), ('y' * 20))
$savedAddons = $Addons
$Addons = $lb
$script:dirCacheAt = [datetime]::MinValue
$script:dirFolderCache = @{}
$first = Get-DirMap
Check 'the first scan totals each mod folder regardless of ID casing' ($first['AAAABBBBCCCCDDDD'].bytes -eq 11 -and $first['EEEEFFFF00001111'].bytes -eq 20)
# a folder being written stays recent, so it is always re-read
$script:dirCacheAt = [datetime]::MinValue
$null = Get-DirMap
[IO.File]::WriteAllText((Join-Path $modA 'chunk.pak'), ('z' * 5))
$script:dirCacheAt = [datetime]::MinValue
$second = Get-DirMap
Check 'an appended chunk shows up after a rescan' ($second['AAAABBBBCCCCDDDD'].bytes -eq 16)
$oldFolderItem = Get-Item -LiteralPath $modB
$oldFolderItem.LastWriteTime = (Get-Date).AddMinutes(-10)
$script:dirCacheAt = [datetime]::MinValue
$null = Get-DirMap
[IO.File]::AppendAllText((Join-Path $modB 'data.pak'), 'grow')
$script:dirFolderCache[$oldFolderItem.Name].expires = [datetime]::MinValue
$script:dirCacheAt = [datetime]::MinValue
Check 'an old folder total is refreshed after an in-place change' ((Get-DirMap)['EEEEFFFF00001111'].bytes -eq 24)
$duplicate = Join-Path $lb 'Complete_aaaabbbbccccdddd'
New-Item -ItemType Directory -Force $duplicate | Out-Null
[IO.File]::WriteAllText((Join-Path $duplicate 'data.pak'), 'x')
[IO.File]::WriteAllText((Join-Path $duplicate 'meta'), '{"meta":{"versions":[{"package":{"files":[{"name":"data.pak","size":1}]}}]}}')
$script:dirCacheAt = [datetime]::MinValue
Check 'an incomplete duplicate cannot displace the installed folder in inventory' ((Get-DirMap)['AAAABBBBCCCCDDDD'].path -eq $duplicate)
Check 'folder lookup by ID includes differently cased suffixes' (@(Get-AddonDirectories $lb '*_AAAABBBBCCCCDDDD').Count -eq 2)
& {
  $savedGameProfile = $env:RFMM_GAME_PROFILE
  $env:RFMM_GAME_PROFILE = Join-Path $tmp 'library-default'
  try {
    [void][IO.Directory]::CreateDirectory((Join-Path $duplicate 'temp'))
    $defaultMod = Join-Path (Get-DefaultAddons $DsProfile) '2222222222222222'
    [void][IO.Directory]::CreateDirectory($defaultMod)
    [IO.File]::WriteAllText((Join-Path $defaultMod 'data.pak'), 'only in game folder')
    [IO.File]::WriteAllText((Join-Path $defaultMod 'meta'), '{"meta":{"versions":[{"version":"4.0.0","package":{"files":[{"name":"data.pak","size":19}]}}]}}')
    [IO.File]::WriteAllText((Join-Path $modB 'meta'), '{"meta":{"selectedRev":1,"versions":[{"version":"1.0.0","package":{"files":[{"name":"data.pak","size":24}]}},{"version":"2.0.0","package":{"files":[{"name":"new.pak","size":23}]}}]}}')
    $script:dirCacheAt = $script:clCacheAt = [datetime]::MinValue
    $library = Read-StatusInventory
    $alternate = $library.recent | Where-Object { $_.id -eq 'EEEEFFFF00001111' }
    Check 'the Library lists an older complete revision while the selected revision is incomplete' (
      $alternate.version -eq '1.0.0' -and !$library.installed.ContainsKey('EEEEFFFF00001111'))
    Check 'the Library includes complete game addons stored by ID alone alongside a custom download folder' (
      $library.libraryOnly['2222222222222222'].version -eq '4.0.0' -and !$library.installed.ContainsKey('2222222222222222'))
    Check 'a leftover temp folder does not hide a validated addon' ('AAAABBBBCCCCDDDD' -in $library.recent.id)
    $Data = Join-Path $tmp 'verify-library'
    [void][IO.Directory]::CreateDirectory($Data)
    $Cfg = Join-Path $Data 'batch1-serverconfig.json'
    $sizeMap = @{ 'EEEEFFFF00001111' = @{ bytes = 23 }; '2222222222222222' = @{ bytes = 19 }; '3333333333333333' = @{ bytes = 100 } }
    function Get-DS { $null }
    $null = Invoke-Verify
    $verified = Read-Json (Join-Path $Data 'verify.json') $null
    Check 'Verify uses complete alternate and default-folder copies from the Library' ($verified.ok -eq 2 -and $verified.partial -eq 0)
    Check 'Verify ignores historical Workshop entries with no local files' (
      $verified.ok -eq 2 -and $verified.partial -eq 0 -and !@($verified.suspects).Count -and !$verified.PSObject.Properties['pending'])
    $barePartial = Join-Path $lb '3333333333333333'
    [void][IO.Directory]::CreateDirectory($barePartial)
    [IO.File]::WriteAllText((Join-Path $barePartial 'data.pak'), 'half')
    $null = Invoke-Verify
    $verified = Read-Json (Join-Path $Data 'verify.json') $null
    Check 'Verify reports an incomplete download stored by ID alone' (
      $verified.partial -eq 1 -and $verified.suspects[0].id -eq '3333333333333333')
    [IO.File]::WriteAllText((Join-Path $barePartial 'addon.gproj'), 'local')
    $null = Invoke-Verify
    Check 'Verify does not recommend redownloading a local project' ((Read-Json (Join-Path $Data 'verify.json') $null).partial -eq 0)
    $Exe = Join-Path $Data 'fixture-engine'
    $UserAgent = 'arma-reforger-mod-downloader/1.0.0'
    $private = 'FixtureSecret_8b14719f'
    $fixtureLog = Join-Path $Data 'console.log'
    Set-Content -LiteralPath $fixtureLog -Value ('17:00:00.001 SCRIPT (E): Undefined function ' + $private)
    Set-Content -LiteralPath (Join-Path $Data 'actions.log') -Value ('/add-mod?id=1234567890ABCDEF <- 192.0.2.1: ' + $private)
    function Get-Log { Get-Item -LiteralPath $fixtureLog }
    $report = Get-IssueReport
    Check 'issue reports capture known errors without copying raw logs or identifiers' (
      $report -match 'Undefined script functions: 1' -and $report -match 'Last Verify: 2 complete' -and
      $report -notmatch "${private}|1234567890ABCDEF|192\.0\.2\.1")
  } finally { $env:RFMM_GAME_PROFILE = $savedGameProfile }
}
$Addons = $savedAddons
Write-Host 'server browser latency'
& {
  $ping = [Threading.Tasks.TaskCompletionSource[object]]::new()
  $script:regionLatency = $null
  $script:regionProbes = @{ timer = [Diagnostics.Stopwatch]::StartNew()
    pending = @{ london = $ping.Task } }
  $waiting = Measure-ServerRegions
  Check 'an unfinished regional ping returns control to the dashboard' ($waiting.pending -eq $true -and !$ping.Task.IsCompleted)
  $ping.SetResult([pscustomobject]@{ Status = 'Success'; RoundtripTime = 20 })
  $measured = Measure-ServerRegions
  Check 'the next request collects the same completed ping' ($measured.regions.london -eq 20 -and !$script:regionProbes)
  $script:regionLatency = @{ response = @{ regions = @{ london = 20; frankfurt = 45; tokyo = 180 } } }
  $script:directoryCache = @{}
  $script:browserServers = @{}
  $serversByLatency = @(foreach ($n in 1..27) {
    $region = if ($n -le 23) { 'london' } elseif ($n -le 25) { 'frankfurt' } elseif ($n -eq 26) { 'tokyo' } else { 'unmeasured' }
    @{ id = ('00000000-0000-0000-0000-{0:D12}' -f $n); name = "Server $n"; region = $region
       players = $n; maxPlayers = 40; online = $true }
  })
  function Get-DirectoryResponse([string]$Resource, [int]$Ttl, [switch]$Refresh) {
    $rows = @($serversByLatency | Sort-Object { $_.players } -Descending)
    if ($Resource -match '[&?]region=([^&]+)') {
      $region = $Matches[1]
      $rows = @($rows | Where-Object region -eq $region)
    }
    @{ data = $rows; meta = @{ totalServers = $rows.Count; totalPages = 1 } }
  }
  $firstPage = Get-Browse @{ sort = 'ping'; page = '1' }
  $lastPage = Get-Browse @{ sort = 'ping'; page = '2' }
  Check 'regional latency sorts the entire list before paging' (
    $firstPage.servers.Count -eq 24 -and $firstPage.servers[0].players -eq 23 -and
    $firstPage.servers[23].players -eq 25 -and $lastPage.pages -eq 2 -and $lastPage.total -eq 27 -and
    ($lastPage.servers.region -join ',') -eq 'frankfurt,tokyo,unmeasured')
  $limited = Get-Browse @{ sort = 'ping'; maxPing = '50'; page = '2' }
  Check 'a max latency includes every eligible region and excludes unknowns' (
    $limited.total -eq 25 -and $limited.servers.Count -eq 1 -and $limited.servers[0].region -eq 'frankfurt')
  $limitedPlayers = Get-Browse @{ sort = 'players'; maxPing = '50' }
  Check 'max latency keeps the selected ordering when sorting by players' (
    $limitedPlayers.total -eq 25 -and $limitedPlayers.servers[0].players -eq 25)
  $selected = Get-Browse @{ sort = 'ping'; region = 'tokyo'; maxPing = '50' }
  Check 'a selected region outside the latency limit returns no matches' ($selected.total -eq 0)
  $population = Get-Browse @{ sort = 'ping'; population = 'low'; maxPing = '50' }
  Check 'latency sorting works with population filters' (
    $population.total -eq 13 -and $population.servers[0].players -eq 13)
  $script:regionLatency = $null
  $fallback = Get-Browse @{ sort = 'ping' }
  Check 'missing ping measurements fall back to player order' ($fallback.servers[0].players -eq 27)
  $withoutLimit = Get-Browse @{ maxPing = '50' }
  Check 'an unavailable latency measurement shows servers and reports the skipped limit' (
    $withoutLimit.servers.Count -gt 0 -and $withoutLimit.latencyUnavailable)
}
Write-Host 'population discovery'
& {
  . (Join-Path $PSScriptRoot 'dashboard-core.ps1')
  $script:populationRequests = [Collections.Generic.List[int]]::new()
  $script:filteredBrowse = $null
  $script:directoryCache = @{}
  $populationHasUnknownTail = $false
  function Get-DirectoryResponse([string]$Resource, [int]$Ttl, [switch]$Refresh) {
    if ($Resource -notmatch 'perPage=100&page=([0-9]+)$') { throw "Unexpected request: $Resource" }
    $page = [int]$Matches[1]
    $script:populationRequests.Add($page)
    $rows = @(for ($i = 1; $i -le 30; $i++) {
      @{ id = ('00000000-0000-0000-{0:D4}-{1:D12}' -f $page,$i); online = $true; maxPlayers = 60
         players = if ($page -lt 37 -or ($page -eq 37 -and $i -le 3)) { 1 }
           elseif ($populationHasUnknownTail -and ($page -gt 37 -or $i -eq 30)) { $null }
           else { 0 } }
    })
    @{ data = $rows; meta = @{ totalPages = 45 } }
  }
  $query = @{ sort = 'players'; population = 'none'; page = 1 }
  $reply = Get-Browse $query
  if ($reply.pending) { $reply = Get-Browse $query }
  Check 'empty-only filtering seeks to the first empty server before paginating' (
    $reply.servers.Count -eq 24 -and $reply.servers[0].id -eq '00000000-0000-0000-0037-000000000004' -and
    $script:populationRequests.Count -le 9 -and 2 -notin $script:populationRequests)
  $query.page = 2
  $next = Get-Browse $query
  Check 'empty results keep their place across pages' ($next.page -eq 2 -and
    $next.servers[0].id -eq '00000000-0000-0000-0037-000000000028')
  $populationHasUnknownTail = $true
  $script:filteredBrowse = $null
  $query.page = 1
  $reply = Get-Browse $query
  for ($attempt = 0; $reply.pending -and $attempt -lt 10; $attempt++) { $reply = Get-Browse $query }
  Check 'empty-only filtering keeps zero-player servers before unreported population' (
    $reply.servers.Count -eq 24 -and $reply.servers[0].id -eq '00000000-0000-0000-0037-000000000004')
}
Write-Host 'mod protection and deletion'
& {
  $Data = Join-Path $tmp 'locked-server-lists'
  $Addons = Join-Path $Data 'addons'
  $Cfg = Join-Path $Data 'queue.json'
  $ServersPath = Join-Path $Data 'servers.json'
  $null = [IO.Directory]::CreateDirectory($Addons)
  $protected = 'ABCDEF0123456789'
  $exclusive = 'AAAABBBBCCCCDDDD'
  $unrelated = 'EEEEFFFF00001111'
  $individual = '6666777788889999'
  $presetMod = '9999AAAABBBBCCCC'
  $dependency = '1111222233334444'
  $queueOnly = 'ABCD111122223333'
  $lockedId = '11111111-1111-1111-1111-111111111111'
  $deleteId = '22222222-2222-2222-2222-222222222222'
  $savedList = $script:serverList
  try {
    function Get-EngineProcesses {}
    function Assert-ReforgerClientClosed {}
    function Get-ServerModsToQueue($Mods, [switch]$Fresh) { $Mods }
    function Get-DS { param([switch]$Fresh) ,@() }
    function Stop-DS {}
    function Get-StartNote {}
    foreach ($id in $protected,$exclusive,$unrelated,$individual,$presetMod,$dependency) {
      $null = [IO.Directory]::CreateDirectory((Join-Path $Addons "Mod_$id"))
    }
    Save-TrackedServers @(
      [pscustomobject]@{ id = $lockedId; name = 'Keep'; mods = @(@{ id = $protected; name = 'Shared' }) },
      [pscustomobject]@{ id = $deleteId; name = 'Delete'; mods = @(@{ id = $protected; name = 'Shared' }, @{ id = $exclusive; name = 'Exclusive' }) }
    )
    Save-Json @{ game = @{ mods = @(@{ modId = $unrelated }, @{ modId = $protected }, @{ modId = $exclusive }) } } $Cfg
    $before = Get-QueueRevision
    $null = Invoke-QueueServer $deleteId
    Check 'queue first invalidates old jobs even when it only reorders the queue' (
      (Get-QueueRevision) -ne $before -and ((Get-Cfg).game.mods.modId -join ',') -eq "$protected,$exclusive,$unrelated")
    $null = Set-ServerModListLock $lockedId $true
    Check 'the server lock survives a disk read' ([bool]((Read-TrackedServers | Where-Object id -eq $lockedId).modListLocked))
    $blocked = $false
    try { $null = Remove-UnprotectedMods $lockedId } catch { $blocked = $_.Exception.Message -match 'Unlock' }
    Check 'a locked server cannot be deleted directly' $blocked
    $blocked = try { $null = Get-LockedServerModIds @(@{ modListLocked = $true; mods = @(@{ id = 'broken' }) }); $false }
      catch { $_.Exception.Message -match 'locked server list' }
    Check 'malformed locked server data cannot silently drop protection' $blocked
    $null = Set-IndividualModLock $individual.ToLowerInvariant() $true
    $presetId = 'abcdef0123456789abcdef0123456789'
    Save-Json @{ presets = @(@{ id = $presetId; name = 'Protected preset'; revision = '0'; folder = ''; workshop = @();
      mods = @(@{ id = $presetMod; name = 'Root'; known = $true; dependencies = @($dependency) }) }) } (Join-Path $Data 'custom-presets.json') 8
    $preset = (Invoke-CustomPreset @{ id = $presetId; revision = '0'; action = 'lock'; locked = 'true' }).preset
    Check 'locking a preset stores the effective list, including dependencies' ($preset.locked -and $dependency -in (Get-PresetStore).presets[0].lockedModIds)
    & {
      function Get-PresetStore { @{ presets = @(@{ locked = $true; mods = @(); lockedModIds = @('broken') }) } }
      $blocked = try { $null = Get-ModProtection @(); $false } catch { $_.Exception.Message -match 'locked preset' }
      Check 'malformed locked preset data cannot silently drop protection' $blocked
    }
    $blocked = $false
    try { $null = Invoke-CustomPreset @{ id = $presetId; revision = $preset.revision; action = 'delete' } }
    catch { $blocked = $_.Exception.Message -match 'Unlock' }
    Check 'a locked preset cannot be deleted directly' $blocked
    $rows = @(Read-TrackedServers)
    $toDelete = $rows | Where-Object id -eq $deleteId
    $toDelete.mods += @(@{ id = $individual }, @{ id = $presetMod }, @{ id = $dependency })
    Save-TrackedServers $rows
    $plan = Remove-UnprotectedMods $deleteId -Preview
    Check 'server cleanup preview excludes shared locks and leaves the queue and files intact' (
      $plan.folders.Count -eq 1 -and $plan.folders[0] -eq "Mod_$exclusive" -and $plan.queue[0].modId -eq $exclusive -and
      (Get-Cfg).game.mods.Count -eq 3 -and @(Get-AddonDirectories $Addons).Count -eq 6)
    $null = Remove-UnprotectedMods $deleteId -Key $plan.key
    Check 'deletion keeps a shared locked mod and an unrelated mod on disk' (
      [IO.Directory]::Exists((Join-Path $Addons "Mod_$protected")) -and
      [IO.Directory]::Exists((Join-Path $Addons "Mod_$unrelated")) -and
      ![IO.Directory]::Exists((Join-Path $Addons "Mod_$exclusive")) -and
      @(Get-AddonDirectories $Addons).Count -eq 5)
    Check 'deletion removes only the unprotected mod from the queue and untracks the deleted list' (
      ((Get-Cfg).game.mods.modId -join ',') -eq "$protected,$unrelated" -and @(Read-TrackedServers).id -eq $lockedId)
    $sizeMap = @{}
    foreach ($id in $protected,$individual,$presetMod,$dependency) { $sizeMap[$id] = @{} }
    $null = Invoke-CancelDownloads
    Check 'cancelling downloads respects all three sources of file protection' (
      @(Get-AddonDirectories $Addons).Count -eq 4 -and ![IO.Directory]::Exists((Join-Path $Addons "Mod_$unrelated")))
    $bare = 'FEDC111122223333'
    $null = [IO.Directory]::CreateDirectory((Join-Path $Addons $bare))
    $null = [IO.Directory]::CreateDirectory((Join-Path $Addons "Mod_$unrelated"))
    $null = [IO.Directory]::CreateDirectory((Join-Path $Addons 'unrelated-folder'))
    Save-Json @{ game = @{ mods = @($protected,$individual,$presetMod,$dependency,$unrelated,$queueOnly | ForEach-Object { @{ modId = $_ } }) };
      rfmmPriority = @($queueOnly,$presetMod) } $Cfg
    $before = Get-QueueRevision
    $link = Join-Path (Join-Path $Addons $bare) 'linked-content'
    $linkType = if ($IsLinux) { 'SymbolicLink' } else { 'Junction' }
    $null = New-Item -ItemType $linkType -Path $link -Target (Join-Path $Addons 'unrelated-folder')
    $blocked = $false
    try { $null = Remove-UnprotectedMods -All } catch { $blocked = $_.Exception.Message -match 'contains a link' }
    Check 'a linked deletion target blocks cleanup before any files or queue entries change' (
      $blocked -and (Get-QueueRevision) -eq $before -and [IO.Directory]::Exists((Join-Path $Addons "Mod_$unrelated")))
    if ($IsLinux) { [IO.File]::Delete($link) } else { [IO.Directory]::Delete($link) }
    $plan = Remove-UnprotectedMods -All -Preview
    $result = Remove-UnprotectedMods -All -Key $plan.key
    Check 'bulk deletion removes only unprotected packages and queue entries, across folder name formats' (
      $result -match 'Removed 2 addon folders and 2 queue entries. Kept 4 protected mods' -and
      @(Get-AddonDirectories $Addons).Count -eq 5 -and [IO.Directory]::Exists((Join-Path $Addons 'unrelated-folder')) -and
      ((Get-Cfg).game.mods.modId -join ',') -eq "$protected,$individual,$presetMod,$dependency" -and
      ((Get-Cfg).rfmmPriority -join ',') -eq $presetMod -and (Get-QueueRevision) -ne $before)
    $null = Set-IndividualModLock $presetMod $true
    $null = Invoke-CustomPreset @{ id = $presetId; revision = $preset.revision; action = 'lock'; locked = 'false' }
    $plan = Remove-UnprotectedMods -All -Preview
    $null = Remove-UnprotectedMods -All -Key $plan.key
    Check 'unlocking a preset releases its dependency and keeps individually locked overlapping mods' (
      [IO.Directory]::Exists((Join-Path $Addons "Mod_$presetMod")) -and ![IO.Directory]::Exists((Join-Path $Addons "Mod_$dependency")) -and
      ((Get-Cfg).game.mods.modId -join ',') -eq "$protected,$individual,$presetMod")
    [IO.File]::WriteAllText((Join-Path $Data 'mod-locks.json'), '{')
    $before = Get-QueueRevision
    $blocked = $false
    try { $null = Remove-UnprotectedMods -All } catch { $blocked = $_.Exception.Message -match 'mod-locks.json' }
    Check 'an unreadable lock file blocks cleanup and preserves files and queue' (
      $blocked -and @(Get-AddonDirectories $Addons).Count -eq 4 -and (Get-QueueRevision) -eq $before)
  } finally {
    $script:serverList = $savedList
    Remove-Item -LiteralPath $Data -Recurse -Force
  }
}
$env:RFMM_GAME_PROFILE = $originalGameProfile
$env:RFMM_DOWNLOAD_ROOT = $originalDownloadRoot
if ($fail) { "units: $fail failed"; exit 1 } else { 'units: OK' }


