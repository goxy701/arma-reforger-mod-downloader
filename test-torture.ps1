# Stress test against a RUNNING dashboard: every route, wrong ids, wrong token,
# parallel polls, a server remove/re-add round trip, then the state files are
# checked for damage. It restarts the download at the end.
#
#   powershell -File test-torture.ps1          (exit 0 = everything survived)
#   powershell -File test-torture.ps1 -ServerRoundTrip
#
# It works on the live install: pause/start and one refresh hit the real queue.
# Nothing is deleted from disk. The remove/re-add round trip is opt-in because it
# needs the Workshop API: if that call fails, the server stays off your list.
param(
  [string]$Base = 'http://localhost:8123',
  [switch]$ServerRoundTrip
)
$ErrorActionPreference = 'Stop'
$Root = if ($env:RFMM_HOME) { $env:RFMM_HOME } else { $PSScriptRoot }
$Data = if ($env:RFMM_DATA) { $env:RFMM_DATA } else { Join-Path $Root 'data' }
. (Join-Path $PSScriptRoot 'state.ps1')
$script:checks = 0
$script:fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  $script:checks++
  if ($Ok) { "  ok   $Name" } else { "  FAIL $Name $(if ($Detail) { "- $Detail" })"; $script:fail++ }
}
function Call([string]$Path, [string]$Method = 'GET', [hashtable]$Headers = @{}) {
  try {
    $p = @{ Uri = "$Base$Path"; Method = $Method; Headers = $Headers; UseBasicParsing = $true; TimeoutSec = 90 }
    $r = Invoke-WebRequest @p
    $j = $null; try { $j = $r.Content | ConvertFrom-Json } catch { }
    @{ code = [int]$r.StatusCode; json = $j; content = $r.Content; headers = $r.Headers }
  } catch {
    $code = 0
    try { $code = [int]$_.Exception.Response.StatusCode } catch { }
    $body = ''
    if ($IsLinux -or $PSVersionTable.PSEdition -eq 'Core') { $body = $_.ErrorDetails.Message }
    else { try { $body = (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch { } }
    $j = $null; try { $j = $body | ConvertFrom-Json } catch { }
    @{ code = $code; json = $j; content = $body; headers = @{} }
  }
}
function Status {
  try { (Invoke-WebRequest "$Base/status" -UseBasicParsing -TimeoutSec 30).Content | ConvertFrom-Json } catch { $null }
}
function Action([string]$Path) {
  Call $Path 'POST' @{ 'X-RFMM-Token' = $tok }
}

"== the page and the read routes"
$page = Call '/'
Check 'serves the page' ($page.code -eq 200 -and $page.content -match 'Arma Reforger Mod Downloader')
foreach ($r in '/status', '/servers') {
  $x = Call $r
  Check "$r answers json" ($x.code -eq 200 -and $null -ne $x.json) "code $($x.code)"
}
$s = Status
Check 'status has the fields the page reads' ($null -ne $s -and $null -ne $s.running -and $null -ne $s.queue)
$tok = [regex]::Match($page.content, "let T='([0-9a-f]{32})'").Groups[1].Value
Check 'only the page carries the action token' ([bool]$tok -and !$s.PSObject.Properties['tok'])

"== wrong things are refused"
Check 'unknown route is 404'  ((Call '/definitely-not-a-route').code -eq 404)
$getMut = Call '/start'
Check 'GET on a mutating route is 405' ($getMut.code -eq 405) "code $($getMut.code)"
$pageResp = Call '/'
Check 'responses carry X-Frame-Options DENY' (($pageResp.headers['X-Frame-Options'] -join ',') -eq 'DENY')
Check 'responses carry nosniff' (($pageResp.headers['X-Content-Type-Options'] -join ',') -eq 'nosniff')
Check 'legacy JSON replies declare UTF-8' (((Call '/status').headers['Content-Type'] -join ',') -eq 'application/json; charset=utf-8')
Check 'responses carry the CSP' ([string]$pageResp.headers['Content-Security-Policy'] -match "frame-ancestors 'none'")
$nonce = [regex]::Match($pageResp.content, '<script nonce="([0-9a-f]{32})">').Groups[1].Value
Check 'script policy requires the nonce from the page' ([bool]$nonce -and (($pageResp.headers['Content-Security-Policy'] -join ',') -match "script-src 'nonce-$nonce';"))
$noTok = Call '/start' 'POST'
Check 'POST without the token is 403' ($noTok.code -eq 403)
$badTok = Call '/start' 'POST' @{ 'X-RFMM-Token' = 'deadbeef' }
Check 'POST with a wrong token is 403' ($badTok.code -eq 403)
Check 'a token in the URL does not authorize a request' ((Call "/start?t=$tok" 'POST').code -eq 403)
Check 'a different Origin is rejected' ((Call '/status' 'GET' @{ Origin = 'https://example.invalid' }).code -eq 403)

"== parallel polling (8 clients x 12 polls)"
$jobs = 1..8 | ForEach-Object {
  Start-Job -ScriptBlock {
    param($u)
    $ok = 0
    for ($i = 0; $i -lt 12; $i++) {
      try { if ((Invoke-WebRequest "$u/status" -UseBasicParsing -TimeoutSec 30).StatusCode -eq 200) { $ok++ } } catch { }
    }
    $ok
  } -ArgumentList $Base
}
# no total timeout: every request has its own, and a deadline here would report a
# busy machine as a failure
$null = Wait-Job $jobs
$parallelOk = @($jobs | Receive-Job) | Measure-Object -Sum
$jobs | Remove-Job -Force -ErrorAction SilentlyContinue
Check 'every parallel poll answered' ($parallelOk.Sum -eq 96) "$($parallelOk.Sum)/96"

"== hammering the buttons"
$startOk = $true
1..5 | ForEach-Object {
  $x = Action '/start'
  if ($x.code -ne 200 -or $x.json.ok -ne $true) { $startOk = $false }
}
Check 'five Start clicks in a row all succeed' $startOk
$p = Action '/pause'
Check 'Pause succeeds' ($p.code -eq 200 -and $p.json.ok -eq $true)
Check 'pause flag is written' (Test-Path (Join-Path $Data 'paused.flag'))
$r = Action '/start'
Check 'Start after Pause succeeds' ($r.code -eq 200 -and $r.json.ok -eq $true)
Check 'Start clears the pause flag' (-not (Test-Path (Join-Path $Data 'paused.flag')))
$v = Action '/verify'
Check 'Verify answers and publishes its result' ($v.code -eq 200 -and $v.json.ok -eq $true -and [bool](Status).verify)

"== unknown ids are rejected, not crashed on"
foreach ($route in 'refresh-server', 'remove-server', 'make-preset', 'add-server', 'add-mod', 'queue-server') {
  $x = Action "/$route?id=NOTAVALIDID"
  Check "$route rejects an unknown id" ($null -ne $x.json -and [bool]$x.json.error) "code $($x.code)"
}

"== one server: refresh, remove, add back"
$servers = (Call '/servers').json.servers
Check 'at least one server is tracked' (@($servers).Count -ge 1)
if ($ServerRoundTrip -and @($servers).Count -ge 1) {
  $victim = @($servers)[-1]
  $before = @($servers).Count
  $srvFile = Join-Path $Data 'batch1-servers.json'
  $srvBackup = if (Test-Path $srvFile) { Get-Content $srvFile -Raw } else { $null }
  try {
    $rf = Action "/refresh-server?id=$($victim.id)"
    Check 'Refresh on a server row answers' ($rf.code -eq 200 -or ($rf.json -and $rf.json.error)) "code $($rf.code)"
    $rm = Action "/remove-server?id=$($victim.id)"
    Check 'Remove answers' ($rm.code -eq 200 -and $rm.json.ok -eq $true)
    Check 'server is gone from the list' (@((Call '/servers').json.servers).Count -eq $before - 1)
    $ad = Action "/add-server?id=$($victim.id)"
    Check 'it can be added back' (@((Call '/servers').json.servers).Count -eq $before) "msg: $($ad.json.msg)"
  } finally {
    # the list lives in the dashboard's memory, so only the endpoint can put the
    # entry back; retry it, then restore the file for the next restart
    $listed = { @((Call '/servers').json.servers | Where-Object { $_.id -eq $victim.id }).Count -gt 0 }
    if (-not (& $listed)) {
      foreach ($attempt in 1..3) {
        $null = Action "/add-server?id=$($victim.id)"
        if (& $listed) { break }
        Start-Sleep 2
      }
    }
    if ($srvBackup -and -not (& $listed)) { Set-Content $srvFile $srvBackup -NoNewline }
  }
}

"== background refresh job"
$srvBefore = @((Call '/servers').json.servers).Count
$job = Action '/refresh-servers'
Check 'refresh returns a job id' ($job.code -eq 200 -and [bool]$job.json.job)
Check 'refresh returns a user-facing message' ([bool]$job.json.msg)
$done = $null
for ($i = 0; $i -lt 120; $i++) {
  Start-Sleep 1
  $st = Action "/job?id=$($job.json.job)"
  if ($st.json.state -ne 'running') { $done = $st.json; break }
}
Check 'the job finishes' ($done -and $done.state -eq 'done') "state: $($done.state) error: $($done.error)"
Check 'the job reports what it did' ([bool]$done.msg)
$polledAgain = Action "/job?id=$($job.json.job)"
Check 'another poll gets the same completed refresh result' (
  $polledAgain.json.state -eq 'done' -and $polledAgain.json.msg -eq $done.msg)
Check 'the server list survives the job' (@((Call '/servers').json.servers).Count -eq $srvBefore)

"== state files survived"
function Read-JsonFile($p) { try { Get-Content $p -Raw | ConvertFrom-Json } catch { $null } }
$cfg = Read-JsonFile (Join-Path $Data 'batch1-serverconfig.json')
Check 'engine config is valid json' ($null -ne $cfg -and $null -ne $cfg.game)
$ids = @($cfg.game.mods | ForEach-Object { $_.modId })
Check 'every queued id is well formed' (@($ids | Where-Object { $_ -notmatch '^[0-9A-F]{16}$' }).Count -eq 0)
Check 'no mod is queued twice' (@($ids).Count -eq @($ids | Select-Object -Unique).Count)
Check 'config still has name and scenario' ([bool]$cfg.game.name -and [bool]$cfg.game.scenarioId)
$sz = Read-JsonFile (Join-Path $Data 'batch1-sizes.json')
Check 'sizes file is valid json' ($null -ne $sz -and $null -ne $sz.mods)
$srv = Read-JsonFile (Join-Path $Data 'batch1-servers.json')
Check 'server list is valid json' ($null -ne $srv -and $null -ne $srv.servers)
$dupeServers = @($srv.servers | Where-Object {
  $m = @($_.mods | ForEach-Object { $_.id }); $m.Count -ne @($m | Select-Object -Unique).Count })
Check 'no server has a repeated mod' ($dupeServers.Count -eq 0)
$dupes = @(Get-ChildItem -LiteralPath (Get-ClientAddons (Join-Path $Root 'serverprofile')) -Directory -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -match '_[0-9A-F]{16}$' } |
  Group-Object { [regex]::Match($_.Name, '_([0-9A-F]{16})$').Groups[1].Value } | Where-Object { $_.Count -gt 1 })
Check 'no addon folder exists twice' ($dupes.Count -eq 0) "$($dupes.Count) duplicated id(s)"
$addons = Get-ClientAddons (Join-Path $Root 'serverprofile')
Check 'engine addons folder is available' ([IO.Directory]::Exists($addons))
$after = Status
Check 'dashboard still answers after the beating' ($null -ne $after)

"== leave the download running"
$end = Action '/start'
Check 'final Start succeeds' ($end.code -eq 200 -and $end.json.ok -eq $true)

""
"checks: $script:checks   failures: $script:fail"
if ($script:fail) { "TORTURE: FAIL"; exit 1 }
"TORTURE: OK"
exit 0
