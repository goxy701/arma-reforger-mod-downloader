# The dedicated server can install the mission payload without filling the
# client's scenario catalog. Only the selected mod revision may be repaired.
function Get-LocalMissionIds([string]$Path, [datetime]$Deadline) {
  $stream = [IO.File]::Open($Path, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try {
    $bytes = [byte[]]::new(65536)
    $carry = 0
    while ($true) {
      if ([datetime]::UtcNow -ge $Deadline) { throw 'Reading the local mission index timed out' }
      $read = $stream.Read($bytes, $carry, $bytes.Length - $carry)
      $length = $carry + $read
      $last = $read -eq 0 -or $stream.Position -ge $stream.Length
      # Keep enough bytes for a path and its ID when either crosses a chunk boundary.
      $limit = if ($last) { $length } else { [Math]::Max(0,$length - 550) }
      $advance = $limit
      $index = [Text.Encoding]::ASCII.GetString($bytes, 0, $length)
      foreach ($match in [regex]::Matches($index, '(?i)Missions/[^\x00\r\n]{1,512}\.conf\x00')) {
        if ($match.Index -ge $limit) { break }
        $end = $match.Index + $match.Length
        $offset = $end + 6
        if ($offset + 8 -le $length) {
          '{' + [BitConverter]::ToUInt64($bytes,$offset).ToString('X16') + '}' + $match.Value.TrimEnd([char]0)
        }
        $advance = [Math]::Max($advance,$end)
      }
      if ($last) { break }
      $carry = $length - $advance
      [Array]::Copy($bytes, $advance, $bytes, 0, $carry)
    }
  } finally { $stream.Dispose() }
}

function Sync-PresetScenarios([string]$Directory, [string]$Id, [datetime]$Deadline) {
  $dbPath = Join-Path $Directory 'resourceDatabase.rdb'
  $path = Join-Path $Directory 'meta'
  if (![IO.File]::Exists($dbPath) -or ![IO.File]::Exists($path)) { return 0 }
  $db = [IO.FileInfo]::new($dbPath)
  $dbTime = $db.LastWriteTimeUtc
  $dbSize = $db.Length
  $candidates = @(Get-LocalMissionIds $dbPath $Deadline)
  if (!$candidates.Count) { return 0 }

  $original = [IO.File]::ReadAllText($path)
  $parse = @{ ErrorAction = 'Stop' }
  if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $parse.DateKind = 'String' }
  $doc = $original | ConvertFrom-Json @parse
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
  if (!@($candidates | Where-Object { !$known.ContainsKey($_) }).Count) { return $known.Count }

  $remaining = [int][Math]::Floor(($Deadline - [datetime]::UtcNow).TotalSeconds)
  if ($remaining -lt 1) { throw 'Workshop scenario lookup timed out' }
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $agent = if ($UserAgent) { $UserAgent } else {
    'arma-reforger-mod-downloader/' + ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'version.txt'))).Trim()
  }
  $page = Invoke-WebRequest "https://reforger.armaplatform.com/workshop/$Id/scenarios" -UseBasicParsing -DisableKeepAlive `
    -UserAgent $agent -TimeoutSec ([Math]::Min(12, $remaining))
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
    if ($PSVersionTable.PSEdition -eq 'Core' -and !$parse.DateKind -and $original -match '"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}') {
      throw 'The installed metadata contains dates. Scenario repair needs PowerShell 7.5 or newer for this mod.'
    }
    $revision | Add-Member -NotePropertyName scenarios -NotePropertyValue (@($revision.scenarios | Where-Object { $_ }) + $added) -Force
    $tmp = "$path.$([guid]::NewGuid()).tmp"
    $lock = Lock-WorkshopState $Directory -Scope game-settings
    try {
      Assert-ReforgerClientClosed
      [IO.File]::WriteAllText($tmp, ($doc | ConvertTo-Json -Depth 100 -Compress))
      $db.Refresh()
      if ([IO.File]::ReadAllText($path) -cne $original -or $db.LastWriteTimeUtc -ne $dbTime -or $db.Length -ne $dbSize) {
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
