param([switch]$Check, [switch]$Desktop, [switch]$DesktopStop, [switch]$ReadOnly, [switch]$NoHelpers,
      [ValidateRange(1,65535)][int]$Port = 8123)
# Serve the desktop dashboard over stdio or the browser dashboard at localhost:8123.
# RFMM_HOME sets the engine folder. RFMM_DATA sets the queue and log folder.
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
if ($Desktop -or $DesktopStop) {
  [Console]::InputEncoding = $utf8
  [Console]::OutputEncoding = $utf8
}
$Root    = if ($env:RFMM_HOME) { $env:RFMM_HOME } else { $PSScriptRoot }
$Data    = if ($env:RFMM_DATA) { $env:RFMM_DATA } else { Join-Path $PSScriptRoot 'data' }
$Cfg     = Join-Path $Data 'batch1-serverconfig.json'
$Sizes   = Join-Path $Data 'batch1-sizes.json'
$ServersPath = Join-Path $Data 'batch1-servers.json'
$DsProfile = Join-Path $Root 'serverprofile'
$Url     = "http://localhost:$Port/"
$JsonType = 'application/json; charset=utf-8'

. (Join-Path $PSScriptRoot 'state.ps1')
. (Join-Path $PSScriptRoot 'workshop-api.ps1')

. (Join-Path $PSScriptRoot 'dashboard-core.ps1')
. (Join-Path $PSScriptRoot 'preset-manager.ps1')
$project = Get-ProjectRepository
$DownloadFolderFile = Join-Path $Data 'download-folder.json'
$GameClientFile = Join-Path $Data 'game-client.json'
$script:localGameExecutable = [string](Read-Json $GameClientFile $null).executable
$ServerCollectionFile = Join-Path $Data 'server-collection.json'
$script:joinReceipts = @{}

# State changes require a per-session token.
$token = [guid]::NewGuid().ToString('N')
if ($Desktop) {
  if (-not (Test-Path $Data)) { New-Item -ItemType Directory -Force $Data | Out-Null }
  $tokenFile = Join-Path $Data 'desktop-token.json'
  $sessionToken = $env:RFMM_DESKTOP_SESSION_TOKEN
  if ($sessionToken) {
    if ($sessionToken -cnotmatch '^[0-9a-f]{32}$') { throw 'Invalid desktop session token.' }
    $token = $sessionToken
  }
  $saved = if ($sessionToken) { Read-Json $tokenFile $null }
  if ($ReadOnly -and !$sessionToken) {
    # The command-line read-only worker waits for a fresh action worker session.
    $startedUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $accepted = $false
    for ($i = 0; $i -lt 600; $i++) {
      $saved = Read-Json $tokenFile $null
      if ($saved.token -and [long]$saved.written -ge ($startedUnix - 2) -and $null -ne $saved.downloadRoot) {
        $token = [string]$saved.token
        $accepted = $true
        break
      }
      Start-Sleep -Milliseconds 100
    }
    if (-not $accepted) { throw 'The downloader token is not ready. Reopen the app.' }
  }
  # A worker restarted by the desktop host keeps the same session folder.
  if ($saved.token -ceq $token -and $null -ne $saved.downloadRoot) {
    $env:RFMM_DOWNLOAD_ROOT = [string]$saved.downloadRoot
  } else {
    $folder = Read-Json $DownloadFolderFile $null
    if ($folder) { $env:RFMM_DOWNLOAD_ROOT = [string]$folder.root }
  }
  if (!$ReadOnly) {
    Save-Json @{ token = $token; written = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
      downloadRoot = [string]$env:RFMM_DOWNLOAD_ROOT } $tokenFile
  }
}
$Exe = Get-EngineExecutable $Root
$Addons = Get-ClientAddons $DsProfile

if ($DesktopStop) {
  if (Test-Path -LiteralPath $Data) { Invoke-PauseQueue | Out-Null }
  exit 0
}

# Create first-run state files.
if (-not (Test-Path $Data)) { New-Item -ItemType Directory -Force $Data | Out-Null }
if ($ReadOnly) {
  # The action worker initializes shared state.
  for ($i = 0; $i -lt 100 -and -not (Test-Path $Cfg); $i++) { Start-Sleep -Milliseconds 100 }
  if (-not (Test-Path $Cfg)) { throw "The downloader state is not ready. Reopen the app." }
} else {
  if (-not (Test-Path $Cfg))         { Save-Json ($CfgStub | ConvertFrom-Json) $Cfg 5 }
  $workshopMutex = Lock-WorkshopState $Data
  try {
    if (-not (Test-Path -LiteralPath $Sizes)) { Save-Json ('{"totalBytes":0,"mods":{}}' | ConvertFrom-Json) $Sizes 4 }
    if (-not (Test-Path -LiteralPath $ServersPath)) { Save-Json @{ servers = @() } $ServersPath 5 }
  } finally { Unlock-WorkshopState $workshopMutex }
}


$j = Read-Json $Sizes ('{"totalBytes":0,"mods":{}}' | ConvertFrom-Json)
$sizeMap = @{}
foreach ($p in $j.mods.PSObject.Properties) { $sizeMap[$p.Name] = $p.Value }
$TotalBytes = $j.totalBytes

$serverList = @(Read-TrackedServers)
foreach ($sv in $serverList) { foreach ($m in $sv.mods) {
  $sm = $sizeMap[$m.id]
  $m | Add-Member -NotePropertyName e -NotePropertyValue ([double]($(if ($sm) { $sm.bytes } else { 0 }))) -Force
} }

$script:backgroundInventory = $true
$verify = $null   # last verify result shown on the page
$script:maxDone = [double]0; $script:progressBatch = ''   # high-water progress: the DS deletes temp files, so raw bytes dip
$script:skipped = @(); $script:skippedAt = (Get-Date).AddMinutes(-10)
$script:rateSamples = @()                                      # rolling byte-rate for a live speed
$script:activeMax = @{}                                        # per-mod high-water progress
$script:exactCache = @{}                                       # path -> exact package check
$script:logCache = $null; $script:logCacheAt = (Get-Date).AddMinutes(-1)
$script:dsCache = $null; $script:dsAt = (Get-Date).AddMinutes(-1)
$script:speedCache = @{ b = 0; age = 999 }; $script:speedCacheAt = (Get-Date).AddMinutes(-5)

$ApiBase = if ($env:RFMM_API) { (Get-WorkshopUri $env:RFMM_API).AbsoluteUri.TrimEnd('/') } else { 'https://api.reforgermods.net/v2' }
# one user agent for every API call, versioned from version.txt
$UserAgent = 'arma-reforger-mod-downloader/' + (((Get-Content (Join-Path $PSScriptRoot 'version.txt') -Raw -ErrorAction SilentlyContinue) -replace '\s', ''))
if ($UserAgent -match '/$') { $UserAgent = 'arma-reforger-mod-downloader/dev' }
$ApiH = @{ 'User-Agent' = $UserAgent }
$script:directoryCache = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
$script:browserServers = @{}
$script:regionLatency = $null




$script:dirCache = $null; $script:dirCacheAt = (Get-Date).AddMinutes(-10)
$script:clCache = @(); $script:clCacheAt = (Get-Date).AddMinutes(-10)
$script:clBytes = [double]0; $script:clBytesAt = (Get-Date).AddMinutes(-10)
$script:haveCache = @{}; $script:haveAt = (Get-Date).AddMinutes(-10)







if (!$ReadOnly -and !$Check) { Remove-LegacyModUpdates }

if ($Check) {
  try { Get-Status | ConvertTo-Json -Depth 5 | Out-String -Width 300 }
  catch {
    "GET-STATUS FAILED: $($_.Exception.Message)"
    "at: $($_.InvocationInfo.PositionMessage)"
    exit 1
  }
  exit 0
}

$mutating = '/start','/pause','/verify','/queue-server','/resume-all','/clear-queue','/cancel-downloads','/remove-queued-mod','/requeue-partial-mod','/make-preset','/edit-preset','/choose-preset-folder','/add-server','/refresh-servers','/refresh-server','/job','/remove-server','/lock-server-mod-list','/lock-mod','/delete-server-mod-list','/delete-unprotected-mods','/add-mod','/open-addons-folder','/join-server','/measure-ping','/choose-download-folder','/save-download-folder','/favorite-server','/record-server-join','/check-app-update','/uninstall-app','/uninstall-app-and-engine'
$mutating += '/report-issue','/install-engine','/choose-game-client','/save-game-client'
$CanUninstall = $Desktop -and ((Test-Path -LiteralPath (Join-Path $PSScriptRoot '.package-files') -PathType Leaf) -or
  (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'Uninstall.ps1') -PathType Leaf))

function Start-DownloadHelpers {
  if ($Desktop) {
    if (!$env:RFMM_DESKTOP_OWNER_PID) { $env:RFMM_DESKTOP_OWNER_PID = [string]$PID }
    $env:RFMM_DESKTOP_OWNER_TOKEN = [guid]::NewGuid().ToString('N')
    $ctl = Lock-Engine
    if (!$ctl) { throw 'Could not register the downloader window.' }
    try {
      Save-Json @{ token = $env:RFMM_DESKTOP_OWNER_TOKEN } (Join-Path $Data 'desktop-owner.json')
    } finally { Unlock-Engine $ctl }
  }
  if ($IsLinux) {
    $helper = Join-Path $PSScriptRoot 'watchdog.ps1'
    Start-Process (Join-Path $PSHOME 'pwsh') -ArgumentList ('-NoProfile -File "{0}"' -f $helper) -RedirectStandardInput '/dev/null' -RedirectStandardOutput (Join-Path $Data 'watchdog-output.log') -RedirectStandardError (Join-Path $Data 'watchdog-error.log')
    return
  }
  $shell = Join-Path $PSHOME 'powershell.exe'
  if (!(Test-Path $shell)) { $shell = Join-Path $PSHOME 'pwsh.exe' }
  Start-Process $shell -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $PSScriptRoot 'watchdog.ps1'))
}
function Test-ActionToken([string]$Provided, [string]$Expected) {
  if ($Provided.Length -ne $Expected.Length) { return $false }
  $difference = 0
  for ($index = 0; $index -lt $Expected.Length; $index++) {
    $difference = $difference -bor ([int]$Provided[$index] -bxor [int]$Expected[$index])
  }
  $difference -eq 0
}
function Test-LocalDashboardRequest($Request) {
  $address = $Request.RemoteEndPoint.Address
  if ($address.IsIPv4MappedToIPv6) { $address = $address.MapToIPv4() }
  $hostHeader = [string]$Request.Headers['Host']
  $origin = [string]$Request.Headers['Origin']
  [Net.IPAddress]::IsLoopback($address) -and
    $hostHeader -in "localhost:$Port","127.0.0.1:$Port" -and
    (!$origin -or $origin -eq "http://$hostHeader")
}
function Write-DashboardError($Response, [int]$Status, [string]$Message) {
  $Response.StatusCode = $Status
  $Response.ContentType = $JsonType
  $bytes = [Text.Encoding]::UTF8.GetBytes((@{ error = $Message } | ConvertTo-Json -Compress))
  $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}
function Write-DirectoryJson($Response, $Value) {
  $Response.ContentType = $JsonType
  $bytes = [Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Depth 6 -Compress))
  $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}
function Read-DashboardAsset([string]$Path) {
  try { [Convert]::ToBase64String([Convert]::FromBase64String([IO.File]::ReadAllText($Path))) }
  catch {
    Write-Host "Could not load $([IO.Path]::GetFileName($Path)): $($_.Exception.Message)"
    ''
  }
}
function Invoke-DashboardRequest($ctx) {
  try {
    $msg = $null   # must reset per request or it leaks into the next response body
    $jobId = $null
    $path = $ctx.Request.Url.AbsolutePath
    $nonce = if ($path -eq '/') { [guid]::NewGuid().ToString('N') } else { $null }
    $scriptPolicy = if ($nonce) { "'nonce-$nonce'" } else { "'none'" }
    if ($Desktop) { $ctx.Response.Nonce = $nonce }
    $ctx.Response.Headers.Add('Cache-Control', 'no-store')
    $ctx.Response.Headers.Add('X-Frame-Options', 'DENY')
    $ctx.Response.Headers.Add('X-Content-Type-Options', 'nosniff')
    $ctx.Response.Headers.Add('Content-Security-Policy',
      "default-src 'self'; script-src $scriptPolicy; style-src 'self' 'unsafe-inline'; img-src data: https://ar-gcp-cdn.bistudio.com/image/ https://reforger.armaplatform.com/_next/static/media/; frame-ancestors 'none'; base-uri 'none'")
    if (!$Desktop -and !(Test-LocalDashboardRequest $ctx.Request)) {
      Write-DashboardError $ctx.Response 403 'This dashboard accepts local, same-origin requests only.'
      return
    }
    if ($path -in $mutating -and $ctx.Request.HttpMethod -ne 'POST') {
      Write-DashboardError $ctx.Response 405 'use POST'
      return
    }
    if ($path -in $mutating) {
      $provided = if ($Desktop) { $ctx.Request.QueryString['t'] } else { $ctx.Request.Headers['X-RFMM-Token'] }
      if (!(Test-ActionToken $provided $token)) {
        $message = if ($Desktop) { 'bad or missing token' } else { 'Dashboard session changed. Reload the page and try again.' }
        Write-DashboardError $ctx.Response 403 $message
        return
      }
    }
    switch ($path) {
      '/install-engine' {
        if (!$Desktop) { Write-DashboardError $ctx.Response 403 'Open the desktop app to install the engine.'; return }
        $msg = 'Engine setup opened.'
      }
      '/report-issue' {
        if (!$Desktop) { Write-DashboardError $ctx.Response 403 'Open the desktop app to use this action.'; return }
        $report = Get-IssueReport
        $issue = "https://github.com/$($project.name)/issues/new"
        $draftUrl = $issue
        if ($report.Length -lt 6000) {
          $urlWithReport = "${issue}?title=Downloader%20bug%20report&body=$([uri]::EscapeDataString($report))"
          if ($urlWithReport.Length -le 6000) { $draftUrl = $urlWithReport }
        }
        Write-DirectoryJson $ctx.Response @{ report = $report; draftUrl = $draftUrl }
      }
      { $_ -in '/open-addons-folder','/join-server' } {
        if (!$Desktop) { Write-DashboardError $ctx.Response 403 'Open the desktop app to use this action.'; return }
        $payload = if ($path -eq '/join-server') {
          $browser = $ctx.Request.QueryString['source'] -eq 'browser'
          $join = Get-LibraryJoin $ctx.Request.QueryString['id'] -Browser:$browser -Local:([bool]$script:localGameExecutable)
          if ($join.directJoin -and !(Get-ReforgerClientProcess)) {
            try { Start-LocalReforger @(Get-GameDownloadArguments -Local) }
            catch { $join.directJoin.launchError = $_.Exception.Message }
          }
          $receipt = [guid]::NewGuid().ToString('N')
          if ($script:joinReceipts.Count -ge 25) { $script:joinReceipts.Clear() }
          $script:joinReceipts[$receipt] = @{ server = $join.server; until = [datetime]::UtcNow.AddMinutes(2) }
          if ($join.directJoin) {
            @{ directJoin = $join.directJoin; receipt = $receipt; msg = 'Opened Direct Join details for Arma Reforger.' }
          } else {
            @{ url = $join.url; receipt = $receipt; msg = 'Opening Arma Reforger through Steam...' }
          }
        } else {
          if ($env:RFMM_DOWNLOAD_ROOT -and ![IO.Directory]::Exists($env:RFMM_DOWNLOAD_ROOT)) { throw 'The selected download folder is unavailable.' }
          [void][IO.Directory]::CreateDirectory($Addons)
          @{ folder = $Addons; msg = 'Opened the addons folder.' }
        }
        $b = [Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Compress))
        $ctx.Response.ContentType = $JsonType
        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
      }
      { $_ -in '/download-location','/choose-download-folder','/save-download-folder' } {
        if (!$Desktop) { Write-DashboardError $ctx.Response 403 'Open the desktop app to change the download location.'; return }
        if ($path -eq '/save-download-folder') {
          if ($ctx.Request.QueryString['default'] -eq '1') { Save-Json @{ root = '' } $DownloadFolderFile }
          else { Set-DownloadLocation $ctx.Request.QueryString['folder'] }
        }
        Write-DirectoryJson $ctx.Response (Get-DownloadLocation)
      }
      { $_ -in '/game-client','/choose-game-client','/save-game-client' } {
        if (!$Desktop) { Write-DashboardError $ctx.Response 403 'Open the desktop app to configure the local game.'; return }
        if ($path -eq '/save-game-client') {
          if ($ctx.Request.QueryString['default'] -eq '1') { Set-GameClient '' }
          elseif ($ctx.Request.QueryString['folder']) { Set-GameClient $ctx.Request.QueryString['folder'] }
          else { throw 'Choose the Arma Reforger game folder.' }
        }
        Write-DirectoryJson $ctx.Response @{
          folder = if ($script:localGameExecutable) { Split-Path -Parent $script:localGameExecutable } else { '' }
        }
      }
      '/server-collection' { Write-DirectoryJson $ctx.Response (Get-ServerCollection) }
      '/favorite-server' {
        $id = $ctx.Request.QueryString['id']
        if (!(Test-DirectoryServerId $id)) { throw 'Invalid server ID.' }
        $entry = if ($ctx.Request.QueryString['remove'] -ne '1') { Get-ServerPreview (Get-Detail $id -AllowEmpty) }
        Write-DirectoryJson $ctx.Response (Save-ServerCollectionEntry $entry $id)
      }
      '/record-server-join' {
        if (!$Desktop) { Write-DashboardError $ctx.Response 403 'Desktop only.'; return }
        $receipt = [string]$ctx.Request.QueryString['receipt']
        $record = $script:joinReceipts[$receipt]
        if (!$record -or $record.until -lt [datetime]::UtcNow) { throw 'This server join has expired.' }
        $script:joinReceipts.Remove($receipt)
        $record.server.joinedAt = [datetime]::UtcNow.ToString('o')
        Write-DirectoryJson $ctx.Response (Save-ServerCollectionEntry $record.server $record.server.id -Recent)
      }
      '/' {
        $html = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'page.html'))
        $logo = Read-DashboardAsset (Join-Path $PSScriptRoot 'kofi-base64.txt')
        $transport = if ($Desktop) { 'true' } else { 'false' }
        $canRemove = if ($CanUninstall) { 'true' } else { 'false' }
        $terrainCover = Read-DashboardAsset (Join-Path $PSScriptRoot 'terrain-cover-base64.txt')
        $html = $html.Replace('__CAN_UNINSTALL__', $canRemove).Replace('__TERRAIN_COVER__', $terrainCover)
        $b = [Text.Encoding]::UTF8.GetBytes($html.Replace('__VERSION__', [Net.WebUtility]::HtmlEncode($UserAgent.Split('/')[-1])).Replace('__REPO__', $project.name).Replace('__T__', $token).Replace('__DESKTOP__', $transport).Replace('__NONCE__', $nonce).Replace('__KOFI_PNG__', $logo))
        $ctx.Response.ContentType = 'text/html; charset=utf-8'
        $ctx.Response.ContentLength64 = $b.Length
        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
      }
      '/status' {
        $status = Get-Status
        if (!$Desktop) { $status.Remove('tok') }
        $b = [Text.Encoding]::UTF8.GetBytes(($status | ConvertTo-Json -Depth 5 -Compress))
        $ctx.Response.ContentType = $JsonType
        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
      }
      '/completed' {
        # completed mods for the page, fetched only when recentRev changes
        $inv = Get-StatusInventory
        $recent = @(Get-RecentDownloads $inv)
        $rev = Get-RecentRevision $recent
        $b = [Text.Encoding]::UTF8.GetBytes((@{ rev = $rev; recent = $recent } | ConvertTo-Json -Depth 4 -Compress))
        $ctx.Response.ContentType = $JsonType
        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
      }
      '/servers' {
        # Library counts complete copies by mod ID.
        $have = Get-UiHaveIds
        $rows = @($serverList | ForEach-Object {
          $s = $_
          $mods = @(foreach ($mod in $s.mods) {
            $id = Test-ModId $mod.id
            if (!$id -or $id -in $script:builtInAddonIds) { continue }
            $installed = $have.ContainsKey($id)
            @{ id = $id; name = $mod.name; version = $mod.version; e = $mod.e; onDisk = $installed; have = $installed }
          })
          [PSCustomObject]@{ id = $s.id; name = $s.name; mods = $mods
                             changed = $s.changed; modListLocked = ($s.modListLocked -eq $true); haveCount = @($mods | Where-Object { $_.have }).Count } })
        $protection = Get-ModProtection $serverList
        $b = [Text.Encoding]::UTF8.GetBytes((@{ servers = $rows; lockedMods = $protection.individual; listProtectedMods = @($protection.lists.Keys) } | ConvertTo-Json -Depth 6 -Compress))
        $ctx.Response.ContentType = $JsonType
        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
      }
      '/browse' {
        $result = Get-Browse $ctx.Request.QueryString
        if ($result.pending) { Write-DirectoryJson $ctx.Response $result; return }
        $tracked = @($serverList.id)
        foreach ($row in $result.servers) { $row.tracked = $row.id -in $tracked }
        Write-DirectoryJson $ctx.Response $result
      }
      '/browse-server' {
        $s = Get-Detail $ctx.Request.QueryString['id'] -AllowEmpty
        $have = Get-UiHaveIds
        $rows = @(foreach ($mod in $s.mods) {
          $id = Test-ModId $mod.id
          if (!$id -or $id -in $script:builtInAddonIds) { continue }
          $exp = if ($mod.size -gt 0) { [double]$mod.size }
                 elseif ($sizeMap.ContainsKey($id)) { [double]$sizeMap[$id].bytes } else { 0 }
          $installed = $have.ContainsKey($id)
          @{ id = $id; name = $mod.name; version = $mod.version; expB = $exp; onDisk = $installed; have = $installed }
        })
        $missing = @($rows | Where-Object { -not $_.have })
        $out = Get-ServerPreview $s
        $out.mods = $rows
        $out.hasModList = [bool]($rows.Count -or ($s.online -and !$s.passwordProtected -and $null -ne $s.modCount -and $s.modCount -eq 0))
        $out.tracked = $s.id -in $serverList.id
        $out.haveCount = $rows.Count - $missing.Count
        $out.onDiskCount = $out.haveCount
        $out.unknownSizes = @($missing | Where-Object { $_.expB -le 0 }).Count
        $out.missingBytes = [double]($missing | ForEach-Object { $_.expB } | Measure-Object -Sum).Sum
        Write-DirectoryJson $ctx.Response $out
      }
      '/server-history' { Write-DirectoryJson $ctx.Response (Get-ServerHistory $ctx.Request.QueryString['id'] $ctx.Request.QueryString['range']) }
      '/measure-ping' { Write-DirectoryJson $ctx.Response (Measure-ServerRegions) }
      '/start'  { $msg = Invoke-StartQueue;  Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Green }
      '/pause'  { $msg = Invoke-PauseQueue; Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Yellow }
      '/verify' { Write-Host (Invoke-Verify); $msg = 'Mods checked.' }
      '/queue-server' { $msg = Invoke-QueueServer $ctx.Request.QueryString['id']; Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Green }
      '/resume-all'   { $msg = Invoke-ResumeAll;   Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Green }
      '/clear-queue'  { $msg = Invoke-ClearQueue;  Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Yellow }
      '/remove-queued-mod' { $msg = Invoke-RemoveQueuedMod $ctx.Request.QueryString['id'] }
      '/requeue-partial-mod' { $msg = Invoke-RequeuePartialMod $ctx.Request.QueryString['id'] -Repair:($ctx.Request.QueryString['repair'] -eq '1') }
      '/make-preset' {
        $id = $ctx.Request.QueryString['id']
        if ($ctx.Request.QueryString['background'] -eq '1') {
          $r = Start-PresetJob $id
          $msg = $r.msg; $jobId = $r.job
        } else { $msg = Invoke-MakePreset $id }
      }
      '/custom-presets' { Write-DirectoryJson $ctx.Response (Invoke-CustomPreset $ctx.Request.QueryString -Read) }
      '/check-app-update' {
        if (!$Desktop) { Write-DashboardError $ctx.Response 403 'Open the desktop app to check for app updates.'; return }
        Write-DirectoryJson $ctx.Response @{ ok = $true }
      }
      { $_ -in '/uninstall-app','/uninstall-app-and-engine' } {
        if (!$CanUninstall) { Write-DashboardError $ctx.Response 403 'Uninstall is available in the packaged desktop app.'; return }
        Write-DirectoryJson $ctx.Response @{ ok = $true }
      }
      '/choose-preset-folder' {
        if (!$Desktop) { Write-DashboardError $ctx.Response 403 'Open the desktop app to choose an addons folder.'; return }
        $presetId = $ctx.Request.QueryString['id']
        if ($presetId -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Invalid preset ID.' }
        $preset = (Get-PresetStore).presets | Where-Object id -eq $presetId | Select-Object -First 1
        if (!$preset -or $preset.revision -ne $ctx.Request.QueryString['revision']) { throw 'Reload the preset before choosing a folder.' }
        if ($preset.locked -eq $true) { throw 'Unlock this preset before moving its addons.' }
        Write-DirectoryJson $ctx.Response @{ folder = if ($preset.folder) { $preset.folder } else { Get-ClientAddons $DsProfile } }
      }
      '/edit-preset' {
        $query = $ctx.Request.QueryString
        if (!$Desktop -and $query['action'] -in 'play','folder') {
          Write-DashboardError $ctx.Response 403 'Open the desktop app to use this action.'
          return
        }
        if ($query['action'] -in 'queue','play','launch-options','remove-preview','sync-preview') {
          $result = Invoke-CustomPreset $query
        } else {
          $lock = Lock-WorkshopState $Data -Scope preset
          try { $result = Invoke-CustomPreset $query }
          finally { Unlock-WorkshopState $lock }
        }
        Write-DirectoryJson $ctx.Response $result
      }
      '/search-mods' { Write-DirectoryJson $ctx.Response (Search-Mods $ctx.Request.QueryString) }
      '/mod-details' {
        Write-DirectoryJson $ctx.Response (Get-WorkshopDetails $ctx.Request.QueryString['id'] -Refresh:($ctx.Request.QueryString['refresh'] -eq '1'))
      }
      '/mod-versions' { Write-DirectoryJson $ctx.Response (Get-WorkshopVersions $ctx.Request.QueryString['id'] $ctx.Request.QueryString['version']) }
      '/add-mod' { $msg = Invoke-AddMod $ctx.Request.QueryString['id']; Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Green }
      '/add-server'   { $msg = Invoke-AddServer $ctx.Request.QueryString['id'];   Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Green }
      '/cancel-downloads' { $msg = Invoke-CancelDownloads }
      '/refresh-servers' {
        $r = Start-RefreshJob @($serverList | ForEach-Object { $_.id })
        $msg = $r.msg; $jobId = $r.job
        Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Cyan
      }
      '/refresh-server' {
        $sid = [string]$ctx.Request.QueryString['id']
        if (-not @($serverList | Where-Object { $_.id -eq $sid }).Count) { throw 'server is not in the list' }
        $r = Start-RefreshJob @($sid)
        $msg = $r.msg; $jobId = $r.job
        Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Cyan
      }
      '/job' {
        # collects a background refresh: applies the result once, then reports it
        $id = [string]$ctx.Request.QueryString['id']
        $r = if ($id.StartsWith('preset-')) { Complete-PresetJob $id } else { Complete-RefreshJob $id }
        $b = [Text.Encoding]::UTF8.GetBytes(($r | ConvertTo-Json -Compress))
        $ctx.Response.ContentType = $JsonType
        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
      }
      { $_ -in '/lock-server-mod-list','/lock-mod' } {
        $locked = $ctx.Request.QueryString['locked']
        if ($locked -notin 'true','false') { throw 'Choose whether to lock or unlock.' }
        $id = $ctx.Request.QueryString['id']
        $msg = if ($path -eq '/lock-mod') { Set-IndividualModLock $id ($locked -eq 'true') }
          else { Set-ServerModListLock $id ($locked -eq 'true') }
      }
      { $_ -in '/delete-server-mod-list','/delete-unprotected-mods' } {
        $query = $ctx.Request.QueryString
        $preview = $query['preview'] -eq '1'
        $result = Remove-UnprotectedMods $query['id'] -All:($path -eq '/delete-unprotected-mods') -Preview:$preview -Key $query['key']
        if ($preview) { Write-DirectoryJson $ctx.Response $result }
        else { $msg = $result }
      }
      '/remove-server'   { $msg = Invoke-RemoveServer  $ctx.Request.QueryString['id']; Write-Host "[$(Get-Date -f HH:mm:ss)] $msg" -ForegroundColor Yellow }
      default   {
        $ctx.Response.StatusCode = 404
        $b = [Text.Encoding]::UTF8.GetBytes('{"error":"no such route"}')
        $ctx.Response.ContentType = $JsonType
        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
      }
    }
    if ($null -ne $msg) {
      # Log each state-changing request and its source.
      try {
        $src = if ($Desktop) { 'desktop' } elseif ($ctx.Request.UserAgent -match 'PowerShell') { 'api' } else { 'browser' }
        # never write the request token: it is the CSRF guard for these routes
        $what = $path
        $id = [string]$ctx.Request.QueryString['id']
        if ($id -match '\A(?:[a-fA-F0-9]{16}|[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12})\z') { $what += '?id=' + $id }
        Add-Content -LiteralPath (Join-Path $Data 'actions.log') -Encoding UTF8 -Value ("[{0:yyyy-MM-dd HH:mm:ss}] {1,7} {2} <- {3}: {4}" -f
          (Get-Date), $src, $what, $ctx.Request.RemoteEndPoint, ($msg -replace '\s+', ' '))
      } catch { }
      $resp = @{ ok = $true; msg = [string]$msg }
      if ($jobId) { $resp.job = [string]$jobId }
      $b = [Text.Encoding]::UTF8.GetBytes(($resp | ConvertTo-Json -Compress))
      $ctx.Response.ContentType = $JsonType
      $ctx.Response.OutputStream.Write($b, 0, $b.Length)
    }
  } catch {
    if ($path -in $mutating -and $path -ne '/report-issue') {
      try { Add-Content -LiteralPath (Join-Path $Data 'actions.log') -Encoding UTF8 -Value "[$(Get-Date -f 'yyyy-MM-dd HH:mm:ss')] request failed $path" } catch { }
    }
    Write-Host ("{0}: {1}" -f $path, $_.Exception.Message) -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor Red
    $problem = $_.Exception.Message
    try { Write-DashboardError $ctx.Response 500 $problem }
    catch { Write-Host "Could not return the error for $path because the response is closed." }
  }
  finally {
    try { $ctx.Response.OutputStream.Close() } catch { }
  }
}

if (!$ReadOnly -and !$DesktopStop) {
  $cutoff = [datetime]::UtcNow.AddDays(-1)
  foreach ($jobFile in Get-ChildItem -LiteralPath $Data -Filter 'job-*.json' -File -ErrorAction SilentlyContinue) {
    if ($jobFile.Name -cmatch '\Ajob-[0-9a-f]{8}\.json\z' -and $jobFile.LastWriteTimeUtc -lt $cutoff -and
        !($jobFile.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      Remove-Item -LiteralPath $jobFile.FullName -ErrorAction SilentlyContinue
    }
  }
}

if ($Desktop) {
  if ($IsLinux) { Add-Type -AssemblyName System.Web.HttpUtility }
  else { Add-Type -AssemblyName System.Web }
  if ($ReadOnly) { $script:inventoryEvery = 15 } elseif (-not $NoHelpers) { Start-DownloadHelpers }
  # One request and one reply per line. Other output is diagnostic text.
  while ($null -ne ($line = [Console]::ReadLine())) {
    try {
      $request = ConvertFrom-Json ($line.TrimStart([char]0xFEFF))
      $url = [uri]::new([uri]'https://reforger.local/', [string]$request.path)
      if ($url.Scheme -ne 'https' -or $url.Authority -ne 'reforger.local') { throw 'Invalid dashboard path.' }
      if ($ReadOnly -and ($request.method -ne 'GET' -or $url.AbsolutePath -notin '/status','/completed')) {
        [Console]::WriteLine('RFMM ' + (@{ status = 403; type = $JsonType; body = '{"error":"read-only worker"}' } | ConvertTo-Json -Compress))
        continue
      }
      $stream = [IO.MemoryStream]::new()
      $reply = [pscustomobject]@{
        Headers = [Net.WebHeaderCollection]::new()
        StatusCode = 200
        ContentType = $JsonType
        ContentLength64 = 0
        Nonce = $null
        OutputStream = $stream
      }
      $ctx = [pscustomobject]@{
        Request = [pscustomobject]@{
          Url = $url
          QueryString = [Web.HttpUtility]::ParseQueryString($url.Query, $utf8)
          HttpMethod = [string]$request.method
          UserAgent = 'Reforger Desktop'
          RemoteEndPoint = 'desktop'
        }
        Response = $reply
      }
      Invoke-DashboardRequest $ctx
      $result = @{
        status = $reply.StatusCode
        type = $reply.ContentType
        body = $utf8.GetString($stream.ToArray())
        nonce = $reply.Nonce
      }
    } catch {
      $result = @{ status = 500; type = $JsonType; body = (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress) }
    }
    [Console]::WriteLine('RFMM ' + ($result | ConvertTo-Json -Compress))
  }
  exit 0
}

function New-LocalDashboardListener {
  $listener = [Net.HttpListener]::new()
  $listener.Prefixes.Add($Url)
  $listener.Prefixes.Add("http://127.0.0.1:$Port/")
  $listener
}
$l = New-LocalDashboardListener
try { $l.Start() }
catch {
  # Retry the bind once to allow sockets from a previous dashboard to close.
  Start-Sleep 5
  try { $l.Close(); $l = New-LocalDashboardListener; $l.Start() }
  catch {
    if ($NoHelpers) { throw }
    Write-Host 'dashboard already running - opening browser' -ForegroundColor Cyan
    Start-Process $Url
    exit 0
  }
}
Write-Host '=== Arma Reforger Mods - web dashboard ===' -ForegroundColor White
Write-Host "open: $Url   (keep this window open; closing it only stops the UI, not the download)" -ForegroundColor Cyan
if (-not $NoHelpers) {
  Start-DownloadHelpers
  Start-Process $Url
}
while ($l.IsListening) {
  try { Invoke-DashboardRequest ($l.GetContext()) }
  catch {
    if (!$l.IsListening) { break }
    Write-Host "Dashboard request stopped: $($_.Exception.Message)"
    Start-Sleep -Milliseconds 100
  }
}
