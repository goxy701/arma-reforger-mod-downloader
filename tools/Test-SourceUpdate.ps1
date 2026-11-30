# Exercise the source updater against a local release and an interrupted file copy.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$temp = Join-Path ([IO.Path]::GetTempPath()) ('rfmm-source-update-' + [guid]::NewGuid().ToString('N'))
$install = Join-Path $temp 'install'
$payload = Join-Path $temp 'release'
$archive = Join-Path $temp 'release.zip'
try {
  foreach ($folder in $install,$payload) { [void][IO.Directory]::CreateDirectory($folder) }
  foreach ($name in 'update.ps1','state.ps1','repository.txt') {
    Copy-Item -LiteralPath (Join-Path $repo $name) -Destination $install
  }
  $marker = Join-Path $install 'version.txt'
  $target = Join-Path $install 'workshop-api.ps1'
  [IO.File]::WriteAllText($marker, '1.0.0')
  [IO.File]::WriteAllText($target, '# old')
  [IO.File]::WriteAllText((Join-Path $payload 'version.txt'), '1.0.1')
  [IO.File]::WriteAllText((Join-Path $payload 'workshop-api.ps1'), '# updated')
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [IO.Compression.ZipFile]::CreateFromDirectory($payload, $archive)
  $fixtureProject, $repoId = Get-Content -LiteralPath (Join-Path $install 'repository.txt')
  $assetName = 'ReforgerModDownloader-scripts.zip'
  $fixtureAsset = @{ name = $assetName; state = 'uploaded'; size = (Get-Item $archive).Length
    browser_download_url = "https://github.com/$fixtureProject/releases/download/v1.0.1/$assetName"
    digest = 'sha256:' + (Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant() }
  function Invoke-RestMethod([string]$Uri) {
    if ($Uri.EndsWith('/releases/latest')) {
      return @{ tag_name = 'v1.0.1'; url = "https://api.github.com/repos/$fixtureProject/releases/1"; assets = @($fixtureAsset) }
    }
    @{ id = [long]$repoId; full_name = $fixtureProject }
  }
  function Invoke-WebRequest([string]$Uri, [string]$OutFile) { [IO.File]::Copy($archive, $OutFile) }
  function Copy-Item([string]$LiteralPath, [string]$Destination, [switch]$Recurse, [switch]$Force) {
    if ($interruptCopy -and [IO.Path]::GetFileName($LiteralPath) -eq 'workshop-api.ps1') { throw 'Fixture file is busy.' }
    Microsoft.PowerShell.Management\Copy-Item @PSBoundParameters
  }
  $interruptCopy = $true
  & (Join-Path $install 'update.ps1') -Install
  if ($LASTEXITCODE -ne 1 -or [IO.File]::ReadAllText($marker).Trim() -ne '1.0.0' -or
      [IO.File]::ReadAllText($target) -ne '# old') { throw 'An interrupted copy must leave the update available.' }
  $interruptCopy = $false
  & (Join-Path $install 'update.ps1') -Install
  if ($LASTEXITCODE -ne 0 -or [IO.File]::ReadAllText($marker).Trim() -ne '1.0.1' -or
      [IO.File]::ReadAllText($target) -ne '# updated') { throw 'Retry did not finish installing the same release.' }
  'PASS Interrupted source updates can be retried.'
} finally {
  if ([IO.Directory]::Exists($temp)) { [IO.Directory]::Delete($temp, $true) }
}
