# The dedicated server can install the mission payload without filling the
# client's scenario catalog. Only the selected mod revision may be repaired.
function Sync-PresetScenarios([string]$Directory, [string]$Id, [datetime]$Deadline) {
  $dbPath = Join-Path $Directory 'resourceDatabase.rdb'
  $path = Join-Path $Directory 'meta'
  if (![IO.File]::Exists($dbPath) -or ![IO.File]::Exists($path)) { return 0 }
  $dbTime = [IO.File]::GetLastWriteTimeUtc($dbPath)
  $bytes = [IO.File]::ReadAllBytes($dbPath)
  $index = [Text.Encoding]::ASCII.GetString($bytes)
  if ($index -notmatch '(?i)Missions/[^\x00\r\n]{1,512}\.conf\x00') { return 0 }

  $original = [IO.File]::ReadAllText($path)
  $doc = $original | ConvertFrom-Json
  $selected = [int]$doc.meta.selectedRev
  if (!$doc.meta.PSObject.Properties['selectedRev'] -or $selected -lt 0 -or $selected -ge @($doc.meta.versions).Count -or
      (Test-ModId $doc.meta.id) -ne $Id) { throw 'Invalid local revision metadata' }
  $revision = $doc.meta.versions[$selected]
  if (!$revision.version) { throw 'Invalid local revision metadata' }
  if ($revision.package -and !(Test-AddonFiles $Directory @($revision.package.files))) {
    throw 'The selected mod revision is still incomplete'
  }
  $known = @{}
  foreach ($row in $revision.scenarios) { if ($row.gameId) { $known[$row.gameId] = $true } }
  # Skip the remote lookup when every local mission path already has a record.
  $candidates = @([regex]::Matches($index, '(?i)Missions/[^\x00\r\n]{1,512}\.conf\x00') | ForEach-Object {
    $offset = $_.Index + $_.Length + 6
    if ($offset + 8 -le $bytes.Length) {
      '{' + [BitConverter]::ToUInt64($bytes,$offset).ToString('X16') + '}' + $_.Value.TrimEnd([char]0)
    }
  })
  if (!$candidates.Count) { throw 'The local mission index could not be read' }
  if (!@($candidates | Where-Object { !$known.ContainsKey($_) }).Count) { return $known.Count }

  $remaining = [int][Math]::Floor(($Deadline - [datetime]::UtcNow).TotalSeconds)
  if ($remaining -lt 1) { throw 'Workshop scenario lookup timed out' }
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $page = Invoke-WebRequest "https://reforger.armaplatform.com/workshop/$Id/scenarios" -UseBasicParsing -DisableKeepAlive -TimeoutSec ([Math]::Min(12, $remaining))
  $json = [regex]::Match($page.Content,'(?s)<script id="__NEXT_DATA__"[^>]*>(.*?)</script>')
  if (!$json.Success) { throw 'Workshop scenario catalog unavailable' }
  $catalog = ($json.Groups[1].Value | ConvertFrom-Json).props.pageProps
  if ($catalog.asset.id -ne $Id -or !$catalog.asset.currentVersionNumber) { throw 'Workshop returned an invalid scenario catalog' }
  $published = @($catalog.assetVersionDetail.scenarios | Where-Object gameId)
  $added = @(foreach ($mission in $published) {
    # A newer catalog can supply entries when their GUID and path match the installed mission.
    if ($mission.gameId -in $candidates -and !$known.ContainsKey($mission.gameId)) {
      $known[$mission.gameId] = $true
      [ordered]@{ name=$mission.name; description=$mission.description; authorName=$mission.authorName
        ownerId=$Id; image=@{}; gameId=$mission.gameId; playerCount=$mission.playerCount }
    }
  })
  if ($added.Count) {
    $revision | Add-Member -NotePropertyName scenarios -NotePropertyValue (@($revision.scenarios | Where-Object { $_ }) + $added) -Force
    $tmp = "$path.$([guid]::NewGuid()).tmp"
    $lock = Lock-WorkshopState $Directory -Scope game-settings
    try {
      Assert-ReforgerClientClosed
      [IO.File]::WriteAllText($tmp, ($doc | ConvertTo-Json -Depth 100 -Compress))
      if ([IO.File]::ReadAllText($path) -cne $original -or [IO.File]::GetLastWriteTimeUtc($dbPath) -ne $dbTime) {
        throw 'The installed mod changed during scenario repair'
      }
      [IO.File]::Replace($tmp,$path,"$path.before-preset-scenarios")
    } finally {
      try { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
      finally { Unlock-WorkshopState $lock }
    }
  }
  $expected = if ($catalog.asset.currentVersionNumber -ne $revision.version) { $candidates } else { $published.gameId }
  if ($expected | Where-Object { $_ -and !$known.ContainsKey($_) } | Select-Object -First 1) {
    throw 'Some missions could not be matched between the local files and the Workshop catalog'
  }
  return $known.Count
}

function Sync-PresetScenarioCatalogs($Mods, [hashtable]$Directories, [switch]$Summary) {
  $count = 0
  $failures = 0
  $deadline = [datetime]::UtcNow.AddSeconds(35)
  foreach ($mod in $Mods) {
    if (!$Directories[$mod.id]) { continue }
    try { $count += Sync-PresetScenarios $Directories[$mod.id] $mod.id $deadline }
    catch {
      $failures++
      $details = "Scenario check incomplete for $($mod.name): $($_.Exception.Message)"
      if ($Summary) { Add-Content -LiteralPath (Join-Path $Data 'preset-scenarios.log') -Value $details -Encoding UTF8 -ErrorAction SilentlyContinue }
      else { Write-Host $details }
    }
  }
  @{ count = $count; warning = if ($failures) { " Couldn't check scenarios for $failures mods." } else { '' } }
}
