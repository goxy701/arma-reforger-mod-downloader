# Write a server or custom preset to the game's settings.
# The game reads presets from m_aPresets inside SCR_WorkshopAddonManagerPresetStorage.
[CmdletBinding(DefaultParameterSetName = 'Server')]
param(
  [Parameter(Mandatory = $true, ParameterSetName = 'Server')][string]$ServerId,
  [Parameter(Mandatory = $true, ParameterSetName = 'Custom')][AllowEmptyCollection()][object[]]$ModList,
  [Parameter(Mandatory = $true, ParameterSetName = 'Custom')][string]$PresetId,
  [Parameter(ParameterSetName = 'Custom')][AllowEmptyString()][string]$PreviousName,
  [Parameter(ParameterSetName = 'Custom')][hashtable]$ScenarioDirectories = @{},
  [string]$ConfPath,
  [string]$Name,                 # preset name (default: the server's short name)
  [string[]]$Exclude = @(),      # regex patterns: mods whose name matches are left out
  [string]$AddonsDir,            # client addons folder (default: the game's)
  [switch]$Summary
)
$ErrorActionPreference = 'Stop'
$Data = if ($env:RFMM_DATA) { $env:RFMM_DATA } else { Join-Path $PSScriptRoot 'data' }
# Use the same file and size checks as the downloader.
. (Join-Path $PSScriptRoot 'state.ps1')
. (Join-Path $PSScriptRoot 'preset-scenarios.ps1')
$custom = $PSCmdlet.ParameterSetName -eq 'Custom'

$conf = if ($ConfPath) { $ConfPath } else {
  # Use the newest settings file for this profile.
  $game = Get-GameProfile
  if (!$game) { throw 'Set RFMM_GAME_PROFILE to the game profile folder to make presets.' }
  $f = Get-ChildItem (Join-Path $game 'profile/.save') -Recurse -Filter ReforgerGameSettings.conf -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not $f) { throw 'Open Arma Reforger once and close it to create its settings before saving a preset.' }
  $f.FullName
}
if (!$ConfPath) { Assert-ReforgerClientClosed }

$originalText = [IO.File]::ReadAllText($conf)
$text = $originalText
$confTokenPattern = '"(?:[^"\\]|\\.)*"|[{}]'

function Find-ClosingConfBrace([string]$Contents, [int]$Opening) {
  if ($Opening -lt 0) { return -1 }
  $depth = 0
  foreach ($token in [regex]::Matches($Contents.Substring($Opening), $confTokenPattern)) {
    if ($token.Value -ceq '{') { $depth++ }
    elseif ($token.Value -ceq '}') {
      $depth--
      if ($depth -eq 0) { return ($Opening + $token.Index) }
    }
  }
  -1
}

function ConvertTo-PresetText([string]$Label) {
  (($Label.Replace('"', "'").Replace('{', '(').Replace('}', ')').Replace('\', '/')) -replace '[\x00-\x1F]', ' ')
}

# Presets must be enclosed by the storage declaration's m_aPresets block.
$declaration = '(?m)^[ \t]*SCR_WorkshopAddonManagerPresetStorage[ \t]+SCR_WorkshopAddonManagerPresetStorage[ \t]+'
# Restore a truncated storage ID from this profile's backups.
if ($text -match ($declaration + '"\{\s*"')) {
  $guid = $null
  foreach ($backup in (Get-ChildItem -LiteralPath (Split-Path $conf) -Filter 'ReforgerGameSettings.conf.bak-*' | Sort-Object LastWriteTime -Descending)) {
    $saved = [IO.File]::ReadAllText($backup.FullName)
    if ($saved -match ($declaration + '"\{([0-9A-Fa-f]{16})\}"') -or
        $saved -match ($declaration + '"\{\s+m_aPresets\s*\{[\s\S]*?\}\s*([0-9A-Fa-f]{16})\}"')) {
      $guid = $Matches[1]
      break
    }
  }
  if (-not $guid) { throw 'The preset storage ID is damaged. Restore a settings backup with its original ID.' }
  $text = [regex]::Replace($text, '(' + $declaration + ')"\{\s*"', ('$1"{' + $guid + '}"'))
}
$header = [regex]::Match($text, $declaration + '"\{[0-9A-Fa-f]{16}\}"\s*\{')
if (-not $header.Success) { throw 'Create a preset in the Reforger Workshop once, then close the game and try again.' }
$storageStart = $header.Index + $header.Length
$end = Find-ClosingConfBrace $text ($storageStart - 1)
if ($end -lt 0) { throw 'Unclosed preset storage block.' }
$storage = $text.Substring($storageStart, $end - $storageStart)
$presetDeclaration = 'SCR_WorkshopAddonPreset "\{([0-9A-Fa-f]{16})\}"'
$presetsBefore = ([regex]::Matches($storage, $presetDeclaration)).Count

# insert inside m_aPresets { }; create that container when the conf has none yet
$indent = '   '   # the game indents a preset by 3 spaces inside m_aPresets
$presetField = [regex]::Match($storage, '(?m)^[ \t]*m_aPresets\s*\{')
if ($presetField.Success) {
  $ins = $storageStart + $presetField.Index + $presetField.Length
  $wrapBefore = ''; $wrapAfter = ''
} else {
  # An empty storage block needs its own m_aPresets container.
  $ins = $storageStart
  $wrapBefore = "`r`n  m_aPresets {"
  $wrapAfter = "`r`n  }"
}

$installed = @{}
$directories = $ScenarioDirectories
if ($custom) {
  if ($PresetId -notmatch '\A[0-9a-f]{32}\z' -or !$Name) { throw 'A custom preset needs a name and a valid ID.' }
  $presetName = $Name
  $oldLabel = if ($PreviousName) { ConvertTo-PresetText $PreviousName } else { '' }
  $mods = @($ModList)
  foreach ($mod in $mods) {
    if (!(Test-ModId $mod.id) -or $installed.ContainsKey($mod.id)) {
      throw 'The custom preset contains a duplicate or invalid addon ID.'
    }
    $installed[$mod.id] = [string]$mod.name
  }
  $source = $PresetId
  $missingCount = 0
} else {
  $srvs = Get-Content -LiteralPath (Join-Path $Data 'batch1-servers.json') -Raw -Encoding UTF8 | ConvertFrom-Json
  $srv = $srvs.servers | Where-Object id -eq $ServerId | Select-Object -First 1
  if (!$srv) { throw "server $ServerId is not in batch1-servers.json" }
  $presetName = if ($Name) { $Name } elseif ($srv.key) { [string]$srv.key } else { ([string]$srv.name -split '\|')[0].Trim() }
  $source = $srv.id
  $root = if ($env:RFMM_HOME) { $env:RFMM_HOME } else { $PSScriptRoot }
  $profile = Join-Path $root 'serverprofile'
  $clAddons = if ($AddonsDir) { $AddonsDir } else { Get-ClientAddons $profile }
  $required = @{}
  foreach ($mod in $srv.mods) {
    $id = Test-ModId $mod.id
    if ($id) { $required[$id] = $true }
  }
  $addonRoots = if ($AddonsDir) { @($clAddons) } else { @($clAddons, (Get-DefaultAddons $profile)) | Select-Object -Unique }
  foreach ($directory in ($addonRoots | ForEach-Object { Get-AddonDirectories $_ })) {
    $match = [regex]::Match($directory.Name, '(?:^|_)([0-9A-Fa-f]{16})$')
    if (!$match.Success) { continue }
    $id = $match.Groups[1].Value
    if (!$required.ContainsKey($id) -or $installed.ContainsKey($id)) { continue }
    if (Test-QueuedAddonComplete $directory) {
      $directories[$id] = $directory.FullName
      $installed[$id] = $directory.Name -replace '_[0-9a-fA-F]{16}$', ''
    }
  }
  $mods = @($srv.mods | Where-Object { $installed.ContainsKey($_.id) })
  $installedCount = $mods.Count
  $missingCount = @($srv.mods).Count - $mods.Count
  if ($Exclude.Count) {
    $dropped = @($mods | Where-Object { $label = $_.name; @($Exclude | Where-Object { $label -match $_ }).Count })
    $mods = @($mods | Where-Object { $label = $_.name; !@($Exclude | Where-Object { $label -match $_ }).Count })
    if (!$Summary) { "excluded for this preset: $($dropped.Count) mod(s): $(($dropped | ForEach-Object { $_.name }) -join ', ')" }
  }
  if (!$Summary) {
    "server: $($srv.name)  mods=$(@($srv.mods).Count)  installed here: $installedCount  in this preset: $($mods.Count)"
    if ($missingCount) { "note: $missingCount mod(s) not installed yet - re-run this after the batch finishes" }
  }
  if (!$mods) { throw 'no installed mods for this preset yet' }
  if ($presetName.Length -gt 60) { $presetName = $presetName.Substring(0, 60).Trim() }
  $oldLabel = ($presetName.Replace('"', "'") -replace '[\x00-\x1F]', ' ')
}
$presetName = ConvertTo-PresetText $presetName

function Get-Hash16([string]$s) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($s))) -replace '-', '').Substring(0, 16) }
  finally { $sha.Dispose() }
}
$presetGuid = if ($custom) { Get-Hash16 "custom-preset:$source" } else { Get-Hash16 "preset:${source}:$presetName" }
# The game can regenerate object IDs. Keep track of the last exported name as well.
$existing = @(if ($presetField.Success) {
  $arrayEnd = Find-ClosingConfBrace $text ($ins - 1)
  $array = $text.Substring($ins, $arrayEnd - $ins)
  foreach ($entry in [regex]::Matches($array, '(?m)^[ \t]*' + $presetDeclaration + '\s*(?<opening>\{)')) {
    $opening = $ins + $entry.Groups['opening'].Index
    $closing = Find-ClosingConfBrace $text $opening
    if ($closing -lt 0 -or $closing -ge $arrayEnd) { throw 'The existing preset is incomplete. Restore a settings backup before saving.' }
    $label = ''
    $depth = 0
    $properties = $text.Substring($opening + 1, $closing - $opening - 1)
    foreach ($token in [regex]::Matches($properties, '\bm_sName[ \t]+"((?:[^"\\]|\\.)*)"|' + $confTokenPattern)) {
      if ($token.Value -ceq '{') { $depth++ }
      elseif ($token.Value -ceq '}') { $depth-- }
      elseif ($depth -eq 0 -and $token.Groups[1].Success) { $label = $token.Groups[1].Value; break }
    }
    [pscustomobject]@{ guid = $entry.Groups[1].Value; label = $label; start = $ins + $entry.Index; end = $closing }
  }
})
$previous = $existing | Where-Object guid -eq $presetGuid | Select-Object -First 1
if (!$previous -and $oldLabel) { $previous = $existing | Where-Object label -eq $oldLabel | Select-Object -First 1 }
$sameName = $existing | Where-Object label -eq $presetName | Select-Object -First 1
$target = if ($sameName) { $sameName } else { $previous }
if ($target) { $presetGuid = $target.guid }
$metas = foreach ($m in $mods) {
  $g = (Get-Hash16 "meta:$($m.id)").ToUpper()
  $n = ConvertTo-PresetText $installed[$m.id]
  $indent + '  SCR_WorkshopAddonPresetAddonMeta "{' + $g + '}" {' + "`r`n" +
  $indent + '   m_sGuid "' + $m.id + '"' + "`r`n" +
  $indent + '   m_sName "' + $n + '"' + "`r`n" +
  $indent + '  }'
}
$body = $indent + 'SCR_WorkshopAddonPreset "{' + $presetGuid + '}" {' + "`r`n" +
        $indent + ' m_sName "' + $presetName + '"' + "`r`n" +
        $indent + ' m_aAddonsMeta {' + "`r`n" +
        (($metas -join "`r`n") + "`r`n") +
        $indent + ' }' + "`r`n" +
        $indent + '}'

if ($target) {
  $replaced = @($target)
  # A rename onto an existing name keeps that game's preset ID and removes the old export.
  if ($custom -and $previous -and $previous.start -ne $target.start) { $replaced += $previous }
  $newText = $text
  foreach ($entry in ($replaced | Sort-Object start -Descending)) {
    $newText = $newText.Remove($entry.start, $entry.end - $entry.start + 1)
    if ($entry.start -eq $target.start) { $newText = $newText.Insert($entry.start, $body) }
  }
  $action = 'updated'
  $expected = $presetsBefore - $replaced.Count + 1
} else {
  $newText = $text.Insert($ins, $wrapBefore + "`r`n" + $body + $wrapAfter)
  $action = 'created'
  $expected = $presetsBefore + 1
}
# Validate the preset before replacing the settings file.
$check = $newText
$open = 0; $close = 0
foreach ($token in [regex]::Matches($check, $confTokenPattern)) {
  if ($token.Value -ceq '{') { $open++ }
  elseif ($token.Value -ceq '}') { $close++ }
}
$newStorageEnd = Find-ClosingConfBrace $check ($storageStart - 1)
if ($newStorageEnd -lt 0) { throw 'The new preset storage block is incomplete.' }
$presets = ([regex]::Matches($check.Substring($storageStart, $newStorageEnd - $storageStart), $presetDeclaration)).Count
# the preset must sit INSIDE m_aPresets, otherwise the game drops it on save
$newField = [regex]::Match($check.Substring($storageStart, $newStorageEnd - $storageStart), '(?m)^[ \t]*m_aPresets\s*\{')
$mpAfter = if ($newField.Success) { $storageStart + $newField.Index + $newField.Length - 1 } else { -1 }
$mpEnd = Find-ClosingConfBrace $check $mpAfter
$newAt = $check.IndexOf('SCR_WorkshopAddonPreset "{' + $presetGuid + '}"', [StringComparison]::Ordinal)
$inside = $mpAfter -ge 0 -and $newAt -gt $mpAfter -and $newAt -lt $mpEnd
if (!$Summary) { "verification: presets=$presets (expected $expected) inside m_aPresets=$inside meta=$($mods.Count) braces=$open/$close" }
if ($presets -ne $expected -or $open -ne $close -or -not $inside) { throw 'verification failed - the settings file was not changed' }

$stamp = "$(Get-Date -f yyyyMMdd-HHmmss)-$([guid]::NewGuid().ToString('N'))"
$tmpConf = "$conf.$stamp.tmp"
$lock = Lock-WorkshopState (Split-Path $conf -Parent) -Scope game-settings
try {
  if (!$ConfPath) { Assert-ReforgerClientClosed }
  if ([IO.File]::ReadAllText($conf) -cne $originalText) { throw 'The game settings changed. Try saving the preset again.' }
  [IO.File]::WriteAllText($tmpConf, $newText, [Text.UTF8Encoding]::new($false))
  [IO.File]::Replace($tmpConf, $conf, "$conf.bak-$stamp")
} finally {
  try { if ([IO.File]::Exists($tmpConf)) { [IO.File]::Delete($tmpConf) } }
  finally { Unlock-WorkshopState $lock }
}
# Keep the five most recent backups.
Get-ChildItem (Split-Path $conf -Parent) -Filter "$([IO.Path]::GetFileName($conf)).bak-*" -ErrorAction SilentlyContinue |
  Sort-Object LastWriteTime -Descending | Select-Object -Skip 5 |
  Remove-Item -Force -ErrorAction SilentlyContinue
if (!$Summary) { "OK - preset '$presetName' $action with $($mods.Count) installed mods" }

$scenarios = Sync-PresetScenarioCatalogs $mods $directories -Summary:$Summary
if ($Summary) {
  $message = "Preset '$presetName' $action ($($mods.Count) mods)."
  if ($missingCount) { $message += " $missingCount required mods are still missing." }
  $message + $scenarios.warning
} else { "Local scenarios confirmed: $($scenarios.count)" }
