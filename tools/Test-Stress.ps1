# Comprehensive local stress test for the downloader backend.
#
#   powershell -File tools\Test-Stress.ps1
#
# Runs in a throwaway install (temp folder, empty game profile, a stub engine that
# only sleeps) against a local mock Workshop API. No internet, no real addons, no
# engine download. Drives the real worker scripts over the desktop stdin protocol,
# including the read-only status worker, and checks the state files after every phase.
param([switch]$RunHttpSuites)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $repo 'state.ps1')
. (Join-Path $repo 'workshop-api.ps1')
$shell = Join-Path $PSHOME $(if ($IsLinux) { 'pwsh' } else { 'powershell.exe' })
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('rfmm-stress-' + [guid]::NewGuid().ToString('N'))
$installRoot = Join-Path $tmp 'home'
$data = Join-Path $installRoot 'data'
$game = Join-Path $tmp 'game'
$gameAddons = Join-Path $game 'addons'
$profile = Join-Path $installRoot 'serverprofile'
$engineDir = Join-Path $installRoot 'armar-server'
$configFile = Join-Path $data 'batch1-serverconfig.json'
$addonsDir = $gameAddons
function Get-FixturePort {
  $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
  try {
    $probe.Start()
    $probe.LocalEndpoint.Port
  } finally { $probe.Stop() }
}
$port = Get-FixturePort
$api = "http://localhost:$port/v2"
$script:checks = 0
$script:failed = 0
$script:main = $null
$script:read = $null
$script:mock = $null
$script:http = $null

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  $script:checks++
  if ($Ok) { "  ok   $Name" } else { "  FAIL $Name $(if ($Detail) { "- $Detail" })"; $script:failed++ }
}
function ReplyText($reply) { @($reply.json.msg) -join '' }
function Cleanup {
  foreach ($p in @($script:main, $script:read, $script:http, $script:mock)) {
    try { if ($p -and -not $p.HasExited) { $p.Kill() } } catch { }
  }
  Get-OwnEngine $configFile | ForEach-Object { $_ | Stop-Process -Force -ErrorAction SilentlyContinue }
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
trap { "STRESS ERROR: $($_.Exception.Message)"; Cleanup; exit 1 }

if (Get-EngineProcesses) { "A dedicated server is already running. Close it before the stress test."; exit 2 }
New-Item -ItemType Directory -Force $data, $profile, $engineDir, $gameAddons | Out-Null
$script:gameRunning = @(Get-Process -Name 'ArmaReforger*' -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -notlike 'ArmaReforgerSer*' }).Count -gt 0

# --- stub engine: a process named ArmaReforgerServer.exe that only sleeps ----------
if ($IsLinux) {
  $stub = Join-Path $engineDir 'ArmaReforgerServer'
  $source = Join-Path $tmp 'stub.c'
  Set-Content -LiteralPath $source -Value "#include <unistd.h>`nint main(void) { for (;;) pause(); }"
  & cc -o $stub $source
} else {
  $stub = Join-Path $engineDir 'ArmaReforgerServer.exe'
  $source = Join-Path $tmp 'stub.cs'
  Set-Content -LiteralPath $source 'class P { static void Main() { System.Threading.Thread.Sleep(600000); } }'
  & (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo /target:exe /platform:x64 "/out:$stub" $source
}
if ($LASTEXITCODE -ne 0) { throw 'Could not build the stub engine.' }
foreach ($file in 'addons/core/core.gproj', 'addons/data/ArmaReforger.gproj', 'addons/data/data.pak') {
  $asset = Join-Path $engineDir $file
  [void][IO.Directory]::CreateDirectory((Split-Path $asset -Parent))
  [IO.File]::WriteAllText($asset, 'fixture')
}

# --- mock Workshop API -------------------------------------------------------------
$fixture = @{
  serverId = '11111111-1111-1111-1111-111111111111'
  serverName = 'Stress Server'
  vanillaId = '22222222-2222-2222-2222-222222222222'
  mods = @(
    @{ id = 'AAAAAAAAAAAAAAA1'; name = 'Alpha'; version = '2.0.0'; size = 1048576; sizeKnown = $true },
    @{ id = 'AAAAAAAAAAAAAAA2'; name = 'Beta'; version = '1.1.0'; size = 2097152; sizeKnown = $true },
    @{ id = 'AAAAAAAAAAAAAAA3'; name = 'Gamma'; version = '1.0.0'; size = 3145728; sizeKnown = $true }
  )
  serverVersion = @{ AAAAAAAAAAAAAAA2 = '1.0.0' }
  depsId = 'CCCCCCCCCCCCCCC1'
  presetDownloadId = 'DDDDDDDDDDDDDDD1'
  presetDependencyId = 'DDDDDDDDDDDDDDD2'
}
Set-Content (Join-Path $tmp 'fixture.json') ($fixture | ConvertTo-Json -Depth 6)
$mockCode = @'
param($port, $fixturePath, $readyPath)
$fx = Get-Content $fixturePath -Raw | ConvertFrom-Json
$listener = [Net.HttpListener]::new()
$listener.Prefixes.Add("http://localhost:$port/")
$listener.Start()
Set-Content $readyPath 'ready'
while ($listener.IsListening) {
  $ctx = $listener.GetContext()
  try {
    $path = $ctx.Request.Url.AbsolutePath
    $body = '{"error":"not found"}'
    $query = $ctx.Request.QueryString
    if ($path -eq '/v2/test-timeout') {
      Start-Sleep -Milliseconds 1800
    } elseif (($path -eq '/v2/mods' -and $query['search'] -eq 'grs team aio') -or $path -eq '/v2/mods/0123456789ABCDEF') {
      $ctx.Response.StatusCode = 404
      $body = '{"error":{"code":"NOT_FOUND","message":"No mods found."}}'
    } elseif ($path -eq '/v2/mods' -and $query['search'] -eq 'directory outage') {
      $ctx.Response.StatusCode = 503
      $body = '{"error":{"code":"UNAVAILABLE"}}'
    } elseif ($path -eq '/v2/mods' -and $query['search'] -eq 'catalog-only fixture') {
      $body = '{"meta":{"totalMods":1,"totalPages":1},"data":[{"id":"ABABABABABABA002","name":"Catalog-only addon","size":16384}]}'
    } elseif ($path -eq '/v2/mods/ABABABABABABA002') {
      $ctx.Response.StatusCode = 503
      $body = '{"error":{"code":"UNAVAILABLE"}}'
    } elseif ($path -eq '/v2/mods' -and $query['page'] -eq '2' -and $query['sort'] -eq 'largest' -and
        $query['search'] -eq 'Alpha & co' -and (($query.GetValues('tags') -join ',') -ceq 'WEAPONS,TERRAINS')) {
      $body = @{ meta = @{ totalMods = 17; totalPages = 2; currentPage = 2 }; data = @(
        @{ id = $fx.mods[0].id; name = $fx.mods[0].name; tags = @('WEAPONS','TERRAINS'); subscriberCount = 20 }
      ) } | ConvertTo-Json -Depth 5
    } elseif ($path -eq '/v2/mods' -or $path -eq '/v2/mods/') {
      $body = @{ meta = @{ totalMods = $fx.mods.Count; totalPages = 1 }; data = @($fx.mods) } | ConvertTo-Json -Depth 5
    } elseif ($path -eq "/v2/mods/$($fx.mods[0].id)/versions/2.0.0") {
      $body = '{"data":{"version":"2.0.0","changelog":"First line\nSecond line"}}'
    } elseif ($path -eq "/v2/mods/$($fx.mods[0].id)/versions") {
      $body = '{"data":{"versions":[{"version":"2.0.0","published":true},{"version":"3.0.0","published":false}]}}'
    } elseif ($path -match '^/v2/mods/([0-9A-Fa-f]{16})/dependencies$') {
      $id = $Matches[1].ToUpperInvariant()
      if ($id -eq $fx.depsId) {
        $deps = @(1..300 | ForEach-Object { @{ id = ('{0:X16}' -f $_); name = "Dep$_"; size = 1024 } })
        $body = @{ data = @{ dependencies = $deps } } | ConvertTo-Json -Depth 5
      } elseif ($id -eq $fx.presetDownloadId) {
        $body = @{ data = @{ dependencies = @(@{ id = $fx.presetDependencyId; name = 'Preset dependency' }) } } | ConvertTo-Json -Depth 5
      } else { $body = @{ data = @{ dependencies = @() } } | ConvertTo-Json -Depth 5 }
    } elseif ($path -match '^/v2/mods/([0-9A-Fa-f]{16})$') {
      $id = $Matches[1].ToUpperInvariant()
      $mod = $fx.mods | Where-Object { $_.id -eq $id } | Select-Object * -First 1
      if (!$mod) { $mod = @{ id = $id; name = "Mod $id"; version = '9.9.9'; size = 4096; sizeKnown = $true } }
      if ($id -eq $fx.presetDownloadId) { $mod.author = 'Preset author' }
      if ($id -eq $fx.mods[0].id) {
        $reportedVersion = (Get-Content -LiteralPath $fixturePath -Raw | ConvertFrom-Json).workshopVersion
        if ($reportedVersion) { $mod.version = [string]$reportedVersion }
        $mod | Add-Member -NotePropertyName description -NotePropertyValue 'Alpha description'
        $mod | Add-Member -NotePropertyName dependencies -NotePropertyValue @($fx.mods[1])
        $mod | Add-Member -NotePropertyName screenshots -NotePropertyValue @('https://ar-gcp-cdn.bistudio.com/image/mock/1.jpg')
      }
      $body = @{ mod = $mod } | ConvertTo-Json -Depth 5
    } elseif ($path -eq '/v2/servers/nitrado_17516005') {
      $body = '{"server":{"id":"nitrado_17516005","name":"Official Vanilla","online":true,"official":true,"modCount":0}}'
    } elseif ($path -eq "/v2/servers/$($fx.vanillaId)") {
      $body = @{ server = @{ id = $fx.vanillaId; name = 'Vanilla Server'; online = $true; modCount = 0 } } | ConvertTo-Json
    } elseif ($path -eq "/v2/servers/$($fx.serverId)/history" -and $query['range'] -eq '7d') {
      $body = '{"points":[{"t":1700000000,"avg":25,"min":20,"max":30,"cap":60}]}'
    } elseif ($path -match '^/v2/servers/([0-9a-fA-F-]{36})$') {
      $serverVersions = (Get-Content -LiteralPath $fixturePath -Raw | ConvertFrom-Json).serverVersion
      $mods = @($fx.mods | ForEach-Object {
        $v = if ($serverVersions.PSObject.Properties[$_.id]) { [string]$serverVersions.($_.id) } else { $_.version }
        @{ id = $_.id; name = $_.name; version = $v; size = $_.size; sizeKnown = $true } })
      $invite = @{ id = $fx.serverId; inviteToken = '' } | ConvertTo-Json -Compress
      $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($invite)).TrimEnd('=').Replace('+','-').Replace('/','_')
      $body = @{ server = @{ id = $fx.serverId; name = $fx.serverName; mods = $mods; online = $true; joinable = $true
        joinUrl = "steam://run/1874880//$encoded/"; host = '192.0.2.4'; port = 2401; directJoinCode = '0123456789' } } | ConvertTo-Json -Depth 6
    } elseif ($path -eq '/v2/servers' -and $query['page'] -eq '2' -and $query['sort'] -eq 'name' -and
        $query['region'] -eq 'new_york' -and $query['platform'] -eq 'psn' -and $query['includeOffline'] -eq 'true' -and
        $query['online'] -eq 'false' -and $query['locked'] -eq 'true' -and $query['official'] -eq 'false' -and
        $query['battleye'] -eq 'true' -and $query['hasMods'] -eq 'true' -and $query['search'] -eq 'Stress & Test') {
      $body = @{ meta = @{ totalPages = 3; totalServers = 60; currentPage = 2 }; data = @(
        @{ id = $fx.serverId; name = $fx.serverName; region = 'new_york'; platforms = @('pc','psn')
           online = $false; passwordProtected = $true; scenarioName = 'Test'; modCount = $fx.mods.Count }
      ) } | ConvertTo-Json -Depth 5
    } elseif ($path -eq '/v2/servers' -and $query['official'] -eq 'true' -and $query['hasMods'] -eq 'false') {
      $body = '{"meta":{"totalPages":1,"totalServers":1,"currentPage":1},"data":[{"id":"nitrado_17516005","name":"Official Vanilla","online":true,"official":true,"modCount":0,"players":48,"maxPlayers":48}]}'
    } elseif ($path -eq '/v2/servers' -and $query['search'] -eq 'Population totals' -and $query['perPage'] -eq '100') {
      $page = [int]$query['page']
      $count = @(25,12,12,4)[$page - 1]
      $players = if ($page -in 1,4) { 60 } else { 5 }
      $rows = @(foreach ($i in 1..$count) {
        @{ id = ('11111111-0000-0000-{0:D4}-{1:D12}' -f $page,$i); name = "Server $page-$i"
           players = $players; maxPlayers = 60; online = $true }
      })
      $body = @{ meta = @{ totalServers = 53; totalPages = 4; currentPage = $page }; data = $rows } | ConvertTo-Json -Depth 5
    } elseif ($path -eq '/v2/servers' -and $query['search'] -eq 'Population fixture' -and
        $query['perPage'] -eq '100' -and $query['online'] -eq 'true' -and $query['sort'] -eq 'name') {
      $page = [int]$query['page']
      $rows = @(if ($page -eq 6) {
        foreach ($index in 10..34) {
          @{ id = ('00000000-0000-0000-0000-{0:D12}' -f $index); name = "Full $index"; players = 60; maxPlayers = 60; online = $true }
        }
      } else {
        $players = @(0,20,40,59,$null)[$page-1]
        @{ id = ('00000000-0000-0000-0000-{0:D12}' -f $page); name = "Population $page"; players = $players; maxPlayers = 60; online = $true }
      })
      $body = @{ meta = @{ totalServers = 30; totalPages = 6; currentPage = $page }; data = $rows } | ConvertTo-Json -Depth 5
    } elseif ($path -eq '/v2/servers') {
      $body = @{ meta = @{ totalServers = 1; totalPages = 1; currentPage = 1 }; data = @(
        @{ id = $fx.serverId; name = $fx.serverName; players = 3; maxPlayers = 60; online = $true; modCount = $fx.mods.Count }
      ) } | ConvertTo-Json -Depth 5
    } elseif ($path -eq '/v2/tools/storage-plan') {
      $body = @{ data = @{ downloads = @($fx.mods) } } | ConvertTo-Json -Depth 5
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    $ctx.Response.ContentType = 'application/json'
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
  } catch { } finally { $ctx.Response.OutputStream.Close() }
}
'@
Set-Content (Join-Path $tmp 'mock.ps1') $mockCode
$mockArgs = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -port {1} -fixturePath "{2}" -readyPath "{3}"' -f
  (Join-Path $tmp 'mock.ps1'), $port, (Join-Path $tmp 'fixture.json'), (Join-Path $tmp 'ready')
$mockOptions = @{ FilePath = $shell; ArgumentList = $mockArgs; PassThru = $true }
if (!$IsLinux) { $mockOptions.WindowStyle = 'Hidden' }
$script:mock = Start-Process @mockOptions
foreach ($i in 1..50) { if (Test-Path (Join-Path $tmp 'ready')) { break }; Start-Sleep -Milliseconds 100 }
if (-not (Test-Path (Join-Path $tmp 'ready'))) { throw 'The mock API did not start.' }

$previousTestHttp = $env:RFMM_TEST_ALLOW_HTTP
try {
  $env:RFMM_TEST_ALLOW_HTTP = '1'
  $timedOut = $false
  try { $null = Invoke-WorkshopApi "$api/test-timeout" -TimeoutSec 1 }
  catch [TimeoutException] { $timedOut = $_.Exception.Message -match 'Workshop did not respond in time' }
  Check 'a timed-out Workshop request returns a readable error' $timedOut
  Check 'a canceled request does not prevent the next Workshop lookup' ((Invoke-WorkshopApi "$api/mods" -TimeoutSec 5).data.Count -eq $fixture.mods.Count)
} finally { $env:RFMM_TEST_ALLOW_HTTP = $previousTestHttp }

# --- workers -----------------------------------------------------------------------
function Start-Worker([string]$mode, [switch]$Http) {
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = $shell
  $flags = if ($Http) { "-NoHelpers -Port $httpPort" } else { "-Desktop -NoHelpers $mode" }
  $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" {1}' -f (Join-Path $repo 'download-web.ps1'), $flags
  $psi.WorkingDirectory = $repo
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
  $psi.EnvironmentVariables['RFMM_HOME'] = $installRoot
  $psi.EnvironmentVariables['RFMM_DATA'] = $data
  $psi.EnvironmentVariables['RFMM_GAME_PROFILE'] = $game
  $psi.EnvironmentVariables.Remove('RFMM_DOWNLOAD_ROOT')
  $psi.EnvironmentVariables['RFMM_API'] = $api
  $psi.EnvironmentVariables['RFMM_TEST_ALLOW_HTTP'] = '1'
  $psi.EnvironmentVariables['RFMM_ENGINE_EXE'] = $stub
  [Diagnostics.Process]::Start($psi)
}
function Ask($proc, [string]$path, [string]$method = 'GET') {
  $proc.StandardInput.WriteLine((@{ path = $path; method = $method } | ConvertTo-Json -Compress))
  while ($true) {
    $readLine = $proc.StandardOutput.ReadLineAsync()
    if (!$readLine.Wait(45000)) { throw "Worker timed out on $($path.Split('?')[0])." }
    $line = $readLine.Result
    if ($null -eq $line) { return @{ status = 0; body = ''; json = $null } }
    if ($line.StartsWith('RFMM ')) { break }
  }
  $reply = $line.Substring(5) | ConvertFrom-Json
  $json = $null
  try { $json = $reply.body | ConvertFrom-Json } catch { }
  @{ status = [int]$reply.status; body = [string]$reply.body; json = $json; type = $reply.type }
}
function Cfg { Get-Content (Join-Path $data 'batch1-serverconfig.json') -Raw | ConvertFrom-Json }
function Get-ServersData { @((Get-Content (Join-Path $data 'batch1-servers.json') -Raw | ConvertFrom-Json).servers) }
function QueueIds { @((Cfg).game.mods | ForEach-Object { $_.modId }) }

# a token from a previous run must be ignored by the read-only worker
Set-Content (Join-Path $data 'desktop-token.json') (@{ token = 'stale-token'; written = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 3600) } | ConvertTo-Json)
$legacyBatch = Join-Path $data 'mod-update-batch.json'
Save-Json @{ updates = @(@{ modId = '9999999999999999'; version = '2.0.0' }) } $legacyBatch
Save-Json @{ game = @{ name = 'Test'; scenarioId = 'Fixture'; mods = @(@{ modId = '9999999999999999'; name = 'Old update'; version = '2.0.0' }) } } $configFile
$oldJob = Join-Path $data 'job-0123abcd.json'
$recentJob = Join-Path $data 'job-4567abcd.json'
foreach ($jobFile in $oldJob,$recentJob) { [IO.File]::WriteAllText($jobFile, '{}') }
[IO.File]::SetLastWriteTimeUtc($oldJob, [datetime]::UtcNow.AddDays(-2))
$script:read = Start-Worker '-ReadOnly'
$script:main = Start-Worker ''   # started after the read-only worker on purpose: it must still share the token
Start-Sleep -Milliseconds 2000
$status = Ask $main '/status'
for ($i = 0; $i -lt 40; $i++) {
  if ($status.json -and -not $status.json.inventoryPending) { break }
  Start-Sleep -Milliseconds 250; $status = Ask $main '/status'
}
$tok = $status.json.tok
Check 'startup removes abandoned refresh output and leaves recent jobs alone' (
  ![IO.File]::Exists($oldJob) -and [IO.File]::Exists($recentJob))
Remove-Item -LiteralPath $recentJob
$rs = Ask $read '/status'
for ($i = 0; $i -lt 60; $i++) { if ($rs.status -eq 200) { break }; Start-Sleep -Milliseconds 250; $rs = Ask $read '/status' }
if ($rs.status -ne 200) { "  [debug] read status=$($rs.status) exited=$($script:read.HasExited)" }

if (-not $status.json) { "  [debug] main exited=$($script:main.HasExited) err=$($script:main.StandardError.ReadToEnd())" }
"== surface"
Check 'the page is served' ((Ask $main '/').body -match 'Downloads')
Check 'status has the fields the page needs' ($status.status -eq 200 -and $null -ne $status.json.queue -and $status.json.recentRev)
Check 'opening the app retires old update entries before downloads start' (@(QueueIds).Count -eq 0 -and
  $status.json.queueRevision -and (Read-Json $legacyBatch $null).retired)
Check 'status does not ship the completed list' ($null -eq $status.json.PSObject.Properties['recent'])
$completed = Ask $read '/completed'
for ($i = 0; $i -lt 20; $i++) {
  if (@($completed.json.recent).Count -gt 0) { break }
  Start-Sleep -Milliseconds 250; $completed = Ask $read '/completed'
}
Check 'completed returns a revision and rows' ($completed.json.rev -and $null -ne $completed.json.recent)
$rs = Ask $read '/status'
Check 'the read-only worker shares the action token' ($rs.json.tok -and $rs.json.tok -eq $tok -and $rs.json.tok -ne 'stale-token')
Check 'the read-only worker refuses other routes' ((Ask $read '/servers').status -eq 403)
Check 'unknown routes are 404' ((Ask $main '/definitely-not-a-route').status -eq 404)
Check 'a mutating route needs the token' ((Ask $main '/start' 'POST').status -eq 403)

"== server and Workshop discovery"
$browserJoin = "/join-server?id=$($fixture.serverId)&source=browser&t=$tok"
Check 'browser join requires a discovered server' ((Ask $main $browserJoin 'POST').status -ne 200)
$browse = Ask $main '/browse?q=Stress%20%26%20Test&page=2&sort=name&region=new_york&platform=psn&online=false&locked=true&official=false&battleye=true&hasMods=true'
Check 'server filtering preserves scope, escaping and page metadata' ($browse.status -eq 200 -and $browse.json.page -eq 2 -and $browse.json.pages -eq 3 -and
  !$browse.json.servers[0].online -and $browse.json.servers[0].locked -and $browse.json.servers[0].platforms -contains 'psn') $browse.body
Check 'server browse omits upstream join payloads' ($null -eq $browse.json.servers[0].PSObject.Properties['joinUrl'])
$null = Ask $main '/browse'
Check 'browser join resolves an invite without tracking the server' ((Ask $main $browserJoin 'POST').json.url -match '^steam://run/1874880//')
$serverDetails = Ask $main "/browse-server?id=$($fixture.serverId)"
Check 'server details preserve reported mod versions and bytes' ($serverDetails.json.mods[1].version -ceq '1.0.0' -and $serverDetails.json.mods[1].expB -eq 2097152)
$history = Ask $main "/server-history?id=$($fixture.serverId)&range=7d"
Check 'server history returns the requested range' ($history.status -eq 200 -and $history.json.points[0].avg -eq 25)
$vanilla = Ask $main "/browse-server?id=$($fixture.vanillaId)"
Check 'a vanilla server has an empty public mod list' ($vanilla.status -eq 200 -and $vanilla.json.hasModList -and $vanilla.json.mods.Count -eq 0)
$officialPath = '/browse?sort=players&online=true&official=true&hasMods=false'
foreach ($filter in '', '&population=full') {
  $officialVanilla = Ask $main ($officialPath + $filter)
  Check "official vanilla servers with Nitrado IDs are visible $filter" (
    $officialVanilla.json.total -eq 1 -and $officialVanilla.json.servers[0].id -eq 'nitrado_17516005') $officialVanilla.body
}
$officialDetail = Ask $main '/browse-server?id=nitrado_17516005'
Check 'official servers with Nitrado IDs can be opened' (
  $officialDetail.status -eq 200 -and $officialDetail.json.id -eq 'nitrado_17516005') $officialDetail.body
Check 'malformed Nitrado IDs are refused' ((Ask $main '/browse-server?id=nitrado_17516005%2Fhistory').status -ne 200)
Check 'regional ping requires the action token' ((Ask $main '/measure-ping' 'POST').status -eq 403)
$population = '/browse?q=Population%20fixture&sort=name&population=none&population=full'
Check 'population filtering yields between batches when matches are on later pages' ((Ask $main $population).json.pending -eq $true)
$populationFirst = Ask $main $population
Check 'multiple population bands are applied before pagination' ($populationFirst.json.total -eq 26 -and
  $populationFirst.json.pages -eq 2 -and $populationFirst.json.servers.Count -eq 24 -and $populationFirst.json.servers[0].players -eq 0) $populationFirst.body
$populationNext = Ask $main ($population+'&page=2')
Check 'a second filtered page includes only remaining matches' ($populationNext.json.page -eq 2 -and
  $populationNext.json.servers.Count -eq 2 -and @($populationNext.json.servers | Where-Object players -ne 60).Count -eq 0) $populationNext.body
foreach ($band in 'low','medium','high') {
  $number = @{low=20; medium=40; high=59}[$band]
  $filter = "/browse?q=Population%20fixture&sort=name&population=$band"
  $null = Ask $main $filter
  $bandResult = Ask $main $filter
  Check "population classifies $number of 60 as $band" ($bandResult.json.total -eq 1 -and $bandResult.json.servers[0].players -eq $number) $bandResult.body
}
$filteredPopulation = '/browse?q=Population%20totals&sort=name&population=full'
$firstPopulation = Ask $main $filteredPopulation
Check 'population results appear before their entire directory has been counted' (
  $firstPopulation.json.servers.Count -eq 24 -and $null -eq $firstPopulation.json.pages) $firstPopulation.body
$countPath = "$filteredPopulation&countMatches=1"
Check 'counting all population matches yields between directory batches' ((Ask $main $countPath).json.pending -eq $true)
$exactCount = Ask $main $countPath
Check 'the completed population count includes matches beyond the first page' (
  $exactCount.json.total -eq 29 -and $exactCount.json.pages -eq 2) $exactCount.body
$mixedPopulation = "$filteredPopulation,low"
$null = Ask $main $mixedPopulation
$null = Ask $main "$mixedPopulation&countMatches=1"
$mixedCount = Ask $main "$mixedPopulation&countMatches=1"
Check 'changing the selected population bands produces a different full count' (
  $mixedCount.json.total -eq 53 -and $mixedCount.json.pages -eq 3) $mixedCount.body
$catalog = Ask $main '/search-mods'
Check 'Workshop opens a populated catalogue without a search query' ($catalog.status -eq 200 -and $catalog.json.mods.Count -eq 3)
$filtered = Ask $main '/search-mods?q=Alpha+%26+co&tags=WEAPONS,TERRAINS&page=2&sort=largest'
Check 'Workshop sends repeated tags, sort and page without mixing caches' ($filtered.status -eq 200 -and $filtered.json.page -eq 2 -and
  $filtered.json.total -eq 17 -and $filtered.json.mods[0].tags.Count -eq 2 -and $filtered.json.mods[0].subscribers -eq 20) $filtered.body
$alpha = $fixture.mods[0].id
$noMatches = Ask $main '/search-mods?q=grs+team+aio'
Check 'Workshop no-match responses become empty search results' ($noMatches.status -eq 200 -and $noMatches.json.total -eq 0 -and $noMatches.json.mods.Count -eq 0)
$missingId = Ask $main '/search-mods?q=0123456789abcdef'
Check 'an unknown Workshop ID is an empty search result with readable item details' ($missingId.status -eq 200 -and $missingId.json.mods.Count -eq 0 -and
  (Ask $main '/mod-details?id=0123456789abcdef').json.error -match 'item is unavailable')
$outage = Ask $main '/search-mods?q=directory+outage'
Check 'a Workshop outage remains an actionable error' ($outage.status -ne 200 -and $outage.json.error -match 'HTTP 503' -and $outage.json.error -notmatch 'EnsureSuccessStatusCode')
$exact = Ask $main "/search-mods?q=$($alpha.ToLowerInvariant())"
Check 'exact Workshop ID search returns one normalized result' ($exact.status -eq 200 -and $exact.json.mods.Count -eq 1 -and $exact.json.mods[0].id -ceq $alpha)
$modDetails = Ask $main "/mod-details?id=$alpha"
Check 'Workshop detail returns description, dependencies and media' ($modDetails.status -eq 200 -and $modDetails.json.description -eq 'Alpha description' -and
  $modDetails.json.dependencies[0].id -eq $fixture.mods[1].id -and $modDetails.json.images.Count -eq 1) $modDetails.body
$fixture.workshopVersion = '2.0.1'
Save-Json $fixture (Join-Path $tmp 'fixture.json') 6
$comparison = Ask $main "/mod-details?id=$alpha&refresh=1"
Check 'an explicit local version check bypasses cached Workshop details' (
  $comparison.status -eq 200 -and $modDetails.json.version -ceq '2.0.0' -and $comparison.json.version -ceq '2.0.1')
$fixture.Remove('workshopVersion')
Save-Json $fixture (Join-Path $tmp 'fixture.json') 6
$versions = Ask $main "/mod-versions?id=$alpha"
Check 'Workshop version history excludes unpublished releases' ($versions.status -eq 200 -and $versions.json.versions.Count -eq 1 -and $versions.json.versions[0].version -eq '2.0.0')
Check 'Workshop release notes preserve newlines' ((Ask $main "/mod-versions?id=$alpha&version=2.0.0").json.changelog -ceq "First line$([char]10)Second line")
Check 'Workshop paths reject non-IDs and invalid version segments' ((Ask $main '/mod-details?id=bad').status -ne 200 -and
  (Ask $main "/mod-versions?id=$alpha&version=%2e%2e").status -ne 200)

"== favorites and recent servers"
$favoriteId = $fixture.serverId
Check 'saving a favorite requires the action token' ((Ask $main "/favorite-server?id=$favoriteId" 'POST').status -eq 403)
$favorite = Ask $main "/favorite-server?id=$favoriteId&t=$tok" 'POST'
Check 'favoriting a server leaves the download queue alone' ($favorite.status -eq 200 -and $favorite.json.favorites -is [array] -and $favorite.json.favorites[0].id -eq $favoriteId -and @(QueueIds).Count -eq 0) $favorite.body
Check 'the favorite is persisted' ((Ask $main '/server-collection').json.favorites[0].id -eq $favoriteId)
$openInvite = Ask $main "/join-server?id=$favoriteId&t=$tok" 'POST'
Check 'a favorite can be joined without tracking a mod list' ($openInvite.status -eq 200 -and $openInvite.json.receipt -match '^[0-9a-f]{32}$') $openInvite.body
Check 'an unresolved Steam launch does not appear in recent servers' (@((Ask $main '/server-collection').json.recent).Count -eq 0)
$receipt = $openInvite.json.receipt
$played = Ask $main "/record-server-join?receipt=$receipt&t=$tok" 'POST'
Check 'a confirmed Steam launch becomes a recent server' ($played.status -eq 200 -and $played.json.recent -is [array] -and $played.json.recent[0].id -eq $favoriteId -and $played.json.recent[0].joinedAt) $played.body
Check 'a launch receipt can only be recorded once' ((Ask $main "/record-server-join?receipt=$receipt&t=$tok" 'POST').status -ne 200)
$removedFavorite = Ask $main "/favorite-server?id=$favoriteId&remove=1&t=$tok" 'POST'
Check 'removing a favorite preserves its recent entry' ($removedFavorite.json.favorites -is [array] -and $removedFavorite.json.favorites.Count -eq 0 -and $removedFavorite.json.recent.Count -eq 1) $removedFavorite.body

"== download location"
$customRoot = Join-Path $tmp 'Chosen storage'
$customAddons = Join-Path $customRoot 'addons'
[void][IO.Directory]::CreateDirectory($customAddons)
$encodedFolder = [uri]::EscapeDataString($customAddons)
Check 'download folder changes require the action token' ((Ask $main "/save-download-folder?folder=$encodedFolder" 'POST').status -eq 403)
$chosen = Ask $main "/save-download-folder?folder=$encodedFolder&t=$tok" 'POST'
$steamRoot = if ($IsLinux) { 'Z:' + $customRoot.Replace('/','\') } else { $customRoot }
Check 'choosing an addons folder stages that exact path for the next launch' ($chosen.status -eq 200 -and
  $chosen.json.current -eq $gameAddons -and $chosen.json.next -eq $customAddons -and
  $chosen.json.steamOption -ceq ('-addonDownloadDir "'+$steamRoot+'"')) $chosen.body
Check 'a managed downloader folder cannot become the add-on destination' ((Ask $main "/save-download-folder?folder=$([uri]::EscapeDataString($data))&t=$tok" 'POST').status -ne 200)
Check 'the engine folder cannot become the add-on destination' ((Ask $main "/save-download-folder?folder=$([uri]::EscapeDataString($engineDir))&t=$tok" 'POST').status -ne 200)
Check 'the current session keeps its original download location' ((Ask $main "/open-addons-folder?t=$tok" 'POST').json.folder -eq $gameAddons)
$restored = Ask $main "/save-download-folder?default=1&t=$tok" 'POST'
Check 'restoring the default cancels a staged folder change' ($restored.json.next -eq $gameAddons -and !$restored.json.custom)

"== add server, auto-start, no duplicates"
$add = Ask $main "/add-server?id=$($fixture.serverId)&t=$tok" 'POST'
Check 'adding a server queues its missing mods' (@(QueueIds).Count -eq 3 -and @((Get-Content (Join-Path $data 'batch1-servers.json') -Raw | ConvertFrom-Json).servers).Count -eq 1) "status=$($add.status) queue=$(@(QueueIds).Count) raw=$((Get-Content (Join-Path $data 'batch1-servers.json') -Raw))"
Check 'the queue sends Workshop IDs without version pins' (
  'AAAAAAAAAAAAAAA2' -in (QueueIds) -and !((Cfg).game.mods | Where-Object version))
Check 'adding a server starts the download' ((ReplyText $add) -match 'Downloads started') (ReplyText $add)
$null = Ask $main "/add-server?id=$($fixture.serverId)&t=$tok" 'POST'
Check 'adding the same server again keeps one entry' (@((Get-Content (Join-Path $data 'batch1-servers.json') -Raw | ConvertFrom-Json).servers).Count -eq 1) "raw=$((Get-Content (Join-Path $data 'batch1-servers.json') -Raw))"
Check 'join requires the desktop action token' ((Ask $main "/join-server?id=$($fixture.serverId)" 'POST').status -eq 403)
$join = Ask $main "/join-server?id=$($fixture.serverId)&t=$tok" 'POST'
Check 'join resolves a Steam invite for a tracked server' ($join.json.url -match '^steam://run/1874880//')
Check 'join reports readable status text' ($join.json.msg -ceq 'Opening Arma Reforger through Steam...')
Check 'desktop JSON replies declare UTF-8' ($join.type -eq 'application/json; charset=utf-8')
Check 'join rejects servers outside the Library' ((Ask $main "/join-server?id=99999999-9999-9999-9999-999999999999&t=$tok" 'POST').status -ne 200)
Check 'open addons returns the same game folder used for downloads' ((Ask $main "/open-addons-folder?t=$tok" 'POST').json.folder -eq $gameAddons)
Check 'the queue has no duplicates' (@(QueueIds).Count -eq @(QueueIds | Select-Object -Unique).Count)
$trackedVanilla = Ask $main "/add-server?id=$($fixture.vanillaId)&t=$tok" 'POST'
$trackedRows = (Ask $main '/servers').json.servers
Check 'tracking a vanilla server adds no mods to the queue' ($trackedVanilla.status -eq 200 -and @(QueueIds).Count -eq 3 -and
  @($trackedRows | Where-Object id -eq $fixture.vanillaId).Count -eq 1)
"== add mod"
$newMod = $fixture.presetDownloadId
$m1 = Ask $main "/add-mod?id=$newMod&t=$tok" 'POST'
Check 'adding a mod queues it' ((QueueIds) -contains $newMod)
Check 'adding a mod starts the download' ((ReplyText $m1) -match 'Downloads started')
Check 'adding the same mod is a no-op' ((ReplyText (Ask $main "/add-mod?id=$newMod&t=$tok" 'POST')) -match 'already queued')
Check 'an invalid mod id is refused' ([bool](Ask $main '/add-mod?id=not-an-id&t='$tok 'POST').json.error)
$deps = Ask $main "/add-mod?id=$($fixture.depsId)&t=$tok" 'POST'
Check 'a huge dependency list is capped' ((ReplyText $deps) -match 'limit' -and @(QueueIds).Count -le 210)

"== queue controls"
$q = Ask $main "/queue-server?id=$($fixture.serverId)&t=$tok" 'POST'
Check 'queue first puts the server mods in front' ((QueueIds)[0] -in @($fixture.mods.id))
Check 'queue first reports the download started' ((ReplyText $q) -match 'Downloads started')
$batch = Get-Queued "$configFile.priority.json"
Check 'the engine receives only the selected server batch while unrelated queued mods wait' (
  $batch.Count -eq $fixture.mods.Count -and @($batch.modId | Where-Object { $_ -notin $fixture.mods.id }).Count -eq 0 -and
  !($batch | Where-Object version) -and
  $newMod -in (QueueIds) -and $newMod -notin $batch.modId)
$priorityEngine = Get-OwnEngine $configFile
$priorityPid = ($priorityEngine | Select-Object -First 1).Id
$lateMod = 'ABABABABABABA001'
$late = Ask $main "/add-mod?id=$lateMod&t=$tok" 'POST'
$priorityEngine = Get-OwnEngine $configFile
Check 'adding another mod leaves the active priority engine running' (
  $late.status -eq 200 -and $lateMod -in (QueueIds) -and $lateMod -notin (Get-Queued "$configFile.priority.json").modId -and
  $priorityPid -and ($priorityEngine | Select-Object -First 1).Id -eq $priorityPid)
Check 'clear queue empties it' ((Ask $main "/clear-queue?t=$tok" 'POST').status -eq 200 -and @(QueueIds).Count -eq 0)
Check 'resume all requeues missing mods' ((Ask $main "/resume-all?t=$tok" 'POST').status -eq 200 -and @(QueueIds).Count -gt 0)

"== refresh and server management"
$copied = (Ask $main "/edit-preset?action=create&server=$($fixture.serverId)&t=$tok" 'POST').json.preset
Check 'copying a server preset does not change the download queue' ($copied.serverId -eq $fixture.serverId -and
  @($copied.mods | Where-Object source -eq 'server').Count -eq @($fixture.mods).Count -and @(QueueIds).Count -eq 3)
$edit = "/edit-preset?id=$($copied.id)&t=$tok"
Check 'queueing a preset shares existing downloads by Workshop ID' (
  (Ask $main "$edit&action=queue&revision=$($copied.revision)" 'POST').status -eq 200 -and @(QueueIds).Count -eq 3 -and
  !((Cfg).game.mods | Where-Object version))
$gamma = $fixture.mods[2].id
$presetRemoval = (Ask $main "$edit&action=remove-preview&mod=$gamma" 'POST').json
$copied = (Ask $main "$edit&action=remove&mod=$gamma&key=$($presetRemoval.key)&revision=$($copied.revision)" 'POST').json.preset
Check 'the preset download fixture is absent before adding it' ($newMod -notin (QueueIds) -and $fixture.presetDependencyId -notin (QueueIds))
$added = Ask $main "$edit&action=add&mod=$newMod&revision=$($copied.revision)" 'POST'
$copied = $added.json.preset
Check 'adding a public Workshop mod enables it and automatically queues it with its dependency' (
  $added.status -eq 200 -and $added.json.msg -match 'Queued 2 preset mods' -and $newMod -in (QueueIds) -and
  $fixture.presetDependencyId -in (QueueIds) -and $fixture.presetDependencyId -in $copied.mods.id -and
  ($copied.mods | Where-Object id -eq $newMod).author -eq 'Preset author') $added.body
$listed = Ask $main '/search-mods?q=catalog-only+fixture'
$destination = (Ask $main '/custom-presets').json.presets | Where-Object id -eq $copied.id
$listedId = $listed.json.mods[0].id
$copied = (Ask $main "$edit&action=add&mod=$listedId&revision=$($destination.revision)" 'POST').json.preset
Check 'the preset picker uses the listed revision and queues a catalog item during a detail outage' (
  $listedId -in $copied.mods.id -and $listedId -in (QueueIds) -and
  (Ask $main "$edit&action=add&mod=$listedId&revision=$($destination.revision)" 'POST').json.error -match 'preset changed')
$trackedSizes = Read-Json (Join-Path $data 'batch1-sizes.json') $null
Check 'preset downloads carry the catalog size into the queue and verification history' (
  ((Cfg).game.mods | Where-Object modId -eq $listedId).size -eq 16384 -and
  $trackedSizes.mods.$listedId.bytes -eq 16384 -and $trackedSizes.mods.$listedId.name -eq 'Catalog-only addon')
$fixture.serverVersion.AAAAAAAAAAAAAAA2 = '1.0.1'
Save-Json $fixture (Join-Path $tmp 'fixture.json') 6
$presetSync = (Ask $main "$edit&action=sync-preview" 'POST').json
Check 'server sync ignores a version-only change' ($presetSync.changes.Count -eq 0)
Check 'server sync rejects an outdated preview' ((Ask $main "$edit&action=sync&key=old&revision=$($copied.revision)" 'POST').status -ne 200)
$copied = (Ask $main "$edit&action=sync&key=$($presetSync.key)&revision=$($copied.revision)" 'POST').json.preset
Check 'server sync preserves manual additions and excluded mods' ($newMod -in $copied.mods.id -and $gamma -notin $copied.mods.id -and
  'AAAAAAAAAAAAAAA2' -in $copied.mods.id)
$queueBeforeRefresh = (Get-Content $configFile -Raw)
$job = Ask $main "/refresh-servers?t=$tok" 'POST'
$done = $null
for ($i = 0; $i -lt 60; $i++) {
  Start-Sleep -Milliseconds 500
  $st = Ask $main "/job?id=$($job.json.job)&t=$tok" 'POST'
  if ($st.json.state -ne 'running') { $done = $st.json; break }
}
Check 'the refresh job completes' ($done -and $done.state -eq 'done')
Check 'refresh includes a vanilla server whose mod list was omitted' ($done.msg -match 'Refreshed 2 of 2 servers')
Check 'refresh keeps the reported version in the saved server list' (
  ((Get-ServersData).mods | Where-Object id -eq 'AAAAAAAAAAAAAAA2').version -eq '1.0.1')
Check 'refresh leaves the queue unchanged when only the reported version changes' (
  (Get-Content $configFile -Raw) -ceq $queueBeforeRefresh -and $done.msg -notmatch 'Queued')
$null = Ask $main "/remove-server?id=$($fixture.vanillaId)&t=$tok" 'POST'
$fixture.serverVersion.AAAAAAAAAAAAAAA2 = '1.0.0'
Save-Json $fixture (Join-Path $tmp 'fixture.json') 6
$rem = Ask $main "/remove-server?id=$($fixture.serverId)&t=$tok" 'POST'
Check 'removing a server keeps its mods' ($rem.status -eq 200 -and @(Get-ServersData).Count -eq 0 -and @(QueueIds).Count -gt 0)
$back = Ask $main "/add-server?id=$($fixture.serverId)&t=$tok" 'POST'
Check 'the server can be added back' (@(Get-ServersData).Count -eq 1 -and $back.status -eq 200) "status=$($back.status) msg=$(ReplyText $back)"

"== verify and presets"
$v = Ask $main "/verify?t=$tok" 'POST'
$vs = Ask $read '/status'
Check 'verify reports a result through the read-only worker' ($v.status -eq 200 -and $vs.json.verify) "status=$($v.status) verify=$([bool]$vs.json.verify) readStatus=$($vs.status)"
$conf = Join-Path $tmp 'ReforgerGameSettings.conf'
"GameUserSettings {`r`n  SCR_WorkshopAddonManagerPresetStorage SCR_WorkshopAddonManagerPresetStorage `"{6AEA4081FE80EE32}`" {`r`n  }`r`n}" | Set-Content $conf
foreach ($m in $fixture.mods) {
  $dir = Join-Path $gameAddons ("$($m.name)_$($m.id)")
  New-Item -ItemType Directory -Force $dir | Out-Null
  [IO.File]::WriteAllText((Join-Path $dir 'data.pak'), 'x')
  $ver = if ($m.id -eq 'AAAAAAAAAAAAAAA2') { '1.0.0' } else { $m.version }
  ('{ "meta": { "selectedRev": 0, "versions": [ { "version": "' + $ver + '", "package": { "files": [ { "name": "data.pak", "size": 1 } ] } } ] } }') | Set-Content (Join-Path $dir 'meta')
}
$oldData = $env:RFMM_DATA; $oldHome2 = $env:RFMM_HOME; $env:RFMM_DATA = $data; $env:RFMM_HOME = $installRoot
$pout = & $shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'make-preset.ps1') -ServerId $fixture.serverId -ConfPath $conf -AddonsDir $addonsDir 2>&1
$env:RFMM_DATA = $oldData; $env:RFMM_HOME = $oldHome2
$confText = try { Get-Content $conf -Raw } catch { '' }
Check 'a preset is created from installed mods' ((($pout -join ' ') -match 'OK - preset') -and $confText -match 'SCR_WorkshopAddonPreset "\{') "out=$(($pout -join ' '))"
$betaMeta = Join-Path (Join-Path $gameAddons 'Beta_AAAAAAAAAAAAAAA2') 'meta'
$originalBeta = [IO.File]::ReadAllText($betaMeta)
[IO.File]::WriteAllText($betaMeta, $originalBeta.Replace('1.0.0', '1.1.0'))
try {
  $tracked = Ask $main '/servers'
  for ($i = 0; $i -lt 24 -and $tracked.json.servers[0].haveCount -ne 3; $i++) {
    Start-Sleep -Milliseconds 250
    $tracked = Ask $main '/servers'
  }
  Check 'tracked server counts include a complete mod at another Workshop version' (
    $tracked.json.servers[0].haveCount -eq 3 -and ($tracked.json.servers[0].mods | Where-Object id -eq 'AAAAAAAAAAAAAAA2').have)
  $live = (Ask $main "/browse-server?id=$($fixture.serverId)").json
  Check 'live server readiness counts a complete mod at any Workshop version' (
    $live.onDiskCount -eq 3 -and $live.haveCount -eq 3) "ready=$($live.haveCount) installed=$($live.onDiskCount)"
} finally { [IO.File]::WriteAllText($betaMeta, $originalBeta) }

"== retired mod update actions"
foreach ($route in 'update-mods','apply-mod-updates','cancel-mod-updates','available-mod-updates') {
  Check "the retired mod update route /$route is unavailable" ((Ask $main "/${route}?t=$tok" 'POST').status -eq 404)
}

"== cancel downloads"
$partialId = 'AAAAAAAAAAAAAAA3'
$partial = Join-Path $gameAddons "Gamma_$partialId"
[IO.File]::WriteAllText((Join-Path $partial 'data.pak'), 'half')
Remove-Item (Join-Path $partial 'meta') -Force -ErrorAction SilentlyContinue
$keep = Join-Path $gameAddons 'Alpha_AAAAAAAAAAAAAAA1'
$cd = Ask $main "/cancel-downloads?t=$tok" 'POST'
$gameNow = @(Get-Process -Name 'ArmaReforger*' -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -notlike 'ArmaReforgerSer*' }).Count -gt 0
if ($gameNow) {
  Check 'cancel downloads refuses while the game is open' ($cd.status -eq 500 -and $cd.body -match 'Close Arma Reforger') "status=$($cd.status) body=$($cd.body)"
} else {
  Check 'cancel downloads clears the queue' (@(QueueIds).Count -eq 0) "queue=$(@(QueueIds).Count) status=$($cd.status) body=$($cd.body)"
  Check 'cancel removes the tracked partial and keeps installed mods' ((-not (Test-Path $partial)) -and (Test-Path $keep)) "status=$($cd.status) body=$($cd.body)"
  Check 'cancelling downloads clears the previous verification report' (-not (Ask $read '/status').json.verify)

  $null = Ask $main "/verify?t=$tok" 'POST'
  $beforeVersion = (Ask $read '/status').json.verify
  Update-Cfg {
    param($config)
    $config.game.mods = @([pscustomobject]@{ modId = 'AAAAAAAAAAAAAAA2'; name = 'Beta'; version = '2.0.0' })
  } $configFile | Out-Null
  $null = Ask $main "/verify?t=$tok" 'POST'
  $afterVersion = (Ask $read '/status').json.verify
  Check 'Verify counts an installed mod even with an old pin in the saved queue' (
    $afterVersion.ok -eq $beforeVersion.ok -and $afterVersion.partial -eq $beforeVersion.partial)
  $migrated = Ask $main "/start?t=$tok" 'POST'
  Check 'starting a legacy queue skips the installed ID and does not start a download' (
    (ReplyText $migrated) -match 'queue is empty' -and @(QueueIds).Count -eq 0)

  [void][IO.Directory]::CreateDirectory($partial)
  [IO.File]::WriteAllText((Join-Path $partial 'addon.gproj'), 'marker')
  [IO.File]::WriteAllText((Join-Path $partial 'data.pak'), 'half')
  [IO.File]::WriteAllText((Join-Path $partial 'meta'), '{"meta":{"selectedRev":0,"versions":[{"version":"1.0.0","package":{"files":[{"name":"data.pak","size":10}]}}]}}')
  $repair = Ask $main "/requeue-partial-mod?repair=1&id=$partialId&t=$tok" 'POST'
  $backupRoot = Join-Path (Split-Path -Parent $gameAddons) 'incomplete-addons'
  $backup = Get-ChildItem -LiteralPath $backupRoot -Directory -Filter "Gamma_$partialId-*" -ErrorAction SilentlyContinue | Select-Object -First 1
  $repairStatus = (Ask $read '/status').json
  Check 'repair of an unqueued partial backs up the payload and leaves the download paused' (
    $repair.status -eq 200 -and $repairStatus.paused -and !$repairStatus.running -and $partialId -in (QueueIds) -and
    !$([IO.Directory]::Exists($partial)) -and $backup -and
    [IO.File]::ReadAllText((Join-Path $backup.FullName 'data.pak')) -eq 'half') $repair.body
}

"== transport robustness"
$main.StandardInput.WriteLine('{not json')
$raw = $main.StandardOutput.ReadLine()
while ($raw -and -not $raw.StartsWith('RFMM ')) { $raw = $main.StandardOutput.ReadLine() }
Check 'a malformed request gets an error, not a crash' ([bool]$raw -and (($raw.Substring(5) | ConvertFrom-Json).status -ge 400))
Check 'the worker still answers after a malformed request' ((Ask $main '/status').status -eq 200)
for ($i = 0; $i -lt 30; $i++) { $null = Ask $read '/status'; $null = Ask $main '/status' }
Check 'both workers survive 30 alternating polls' ((Ask $main '/status').status -eq 200 -and (Ask $read '/status').status -eq 200)

"== invariants"
$cfg = Cfg
$ids = @($cfg.game.mods | ForEach-Object { $_.modId })
Check 'the config has name and scenario' ([bool]$cfg.game.name -and [bool]$cfg.game.scenarioId)
Check 'queued ids are unique and well formed' (@($ids).Count -eq @($ids | Select-Object -Unique).Count -and @($ids | Where-Object { $_ -notmatch '^[0-9A-F]{16}$' }).Count -eq 0)
Check 'server ids are unique' (@(Get-ServersData | ForEach-Object { $_.id } | Select-Object -Unique).Count -eq @(Get-ServersData).Count)
Check 'no job result files are left behind' (@(Get-ChildItem $data -Filter 'job-*.json' -ErrorAction SilentlyContinue).Count -eq 0)
Check 'the action token did not change' ((Ask $read '/status').json.tok -eq $tok)

"== local game join"
$gameClientFile = Join-Path $data 'game-client.json'
Save-Json @{ executable = (Join-Path $tmp 'Removed Game/ArmaReforger.exe') } $gameClientFile
$local = Start-Worker ''
try {
  $localToken = (Ask $local '/status').json.tok
  $direct = Ask $local "/join-server?id=$($fixture.serverId)&t=$localToken" 'POST'
  Check 'the local worker returns Direct Join details without a Steam URL' ($direct.status -eq 200 -and !$direct.json.url -and
    $direct.json.directJoin.code -ceq '0123456789' -and $direct.json.directJoin.address -eq '192.0.2.4' -and
    $direct.json.directJoin.port -ceq '2401') $direct.body
  if (!$script:gameRunning) {
    Check 'Direct Join remains available when the configured game cannot launch' ($direct.json.directJoin.launchError -match 'selected game is unavailable') $direct.body
  }
} finally {
  $local.StandardInput.Close()
  if (!$local.WaitForExit(3000)) { $local.Kill() }
  $local.Dispose()
  Remove-Item -LiteralPath $gameClientFile -ErrorAction SilentlyContinue
}

if ($RunHttpSuites) {
  $null = Ask $main "/pause?t=$tok" 'POST'
  foreach ($worker in $main, $read) {
    $worker.StandardInput.Close()
    if (!$worker.WaitForExit(10000)) { throw 'The stdio worker did not close.' }
  }
  Update-Cfg {
    param($config)
    $config.game.mods = @(
      [pscustomobject]@{ modId = 'AAAAAAAAAAAAAAA2'; name = 'Beta'; version = '1.1.0'; size = 2097152 },
      [pscustomobject]@{ modId = $newMod; name = 'Missing Workshop mod' }
    )
  } $configFile | Out-Null
  foreach ($file in Get-ChildItem -LiteralPath $keep -File) { $file.LastWriteTime = (Get-Date).AddMinutes(-5) }
  $httpPort = Get-FixturePort
  $base = "http://localhost:$httpPort"
  $http = Start-Worker -Http
  # Only the child that successfully bound the port may authorize the HTTP suites.
  $deadline = [datetime]::UtcNow.AddSeconds(20)
  do {
    $line = $http.StandardOutput.ReadLineAsync()
    $remaining = $deadline - [datetime]::UtcNow
    if ($remaining.TotalMilliseconds -le 0 -or !$line.Wait($remaining) -or $null -eq $line.Result) {
      throw 'The fixture HTTP dashboard did not start.'
    }
  } until ($line.Result.StartsWith("open: $base/ "))
  $saveEnvironment = @{}
  foreach ($key in 'RFMM_HOME', 'RFMM_DATA', 'RFMM_GAME_PROFILE', 'RFMM_DOWNLOAD_ROOT') { $saveEnvironment[$key] = [Environment]::GetEnvironmentVariable($key) }
  try {
    $env:RFMM_HOME = $installRoot
    $env:RFMM_DATA = $data
    $env:RFMM_GAME_PROFILE = $game
    $env:RFMM_DOWNLOAD_ROOT = $null
    & $shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'test-rules.ps1') -Base $base
    Check 'live completion and integrity suite passed' ($LASTEXITCODE -eq 0)
    & $shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'test-torture.ps1') -Base $base -ServerRoundTrip
    Check 'legacy dashboard torture suite passed' ($LASTEXITCODE -eq 0)
  } finally {
    foreach ($key in $saveEnvironment.Keys) { [Environment]::SetEnvironmentVariable($key, $saveEnvironment[$key]) }
  }
}

""
"checks: $checks   failures: $failed"
if ($failed) { Cleanup; "STRESS: FAIL"; exit 1 }
Cleanup
"STRESS: OK"
exit 0
