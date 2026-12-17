function Get-WorkshopUri([string]$Value) {
  $uri = $null
  if (![uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$uri) -or $uri.UserInfo) {
    throw 'Invalid Workshop API URL.'
  }
  if ($uri.Scheme -eq 'https' -or ($uri.Scheme -eq 'http' -and $uri.IsLoopback -and $env:RFMM_TEST_ALLOW_HTTP -eq '1')) {
    return $uri
  }
  throw 'The Workshop API requires HTTPS.'
}

function Read-WorkshopJson([IO.Stream]$Stream, [long]$Limit, [Threading.CancellationToken]$Cancellation) {
  $body = [IO.MemoryStream]::new()
  $buffer = [byte[]]::new(65536)
  try {
    while (($count = $Stream.ReadAsync($buffer, 0, $buffer.Length, $Cancellation).GetAwaiter().GetResult()) -gt 0) {
      if ($body.Length + $count -gt $Limit) { throw 'The Workshop response is too large.' }
      $body.Write($buffer, 0, $count)
    }
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    try { $json = $utf8.GetString($body.ToArray()).TrimStart([char]0xFEFF) }
    catch [Text.DecoderFallbackException] { throw 'The Workshop response was not valid UTF-8.' }
    ConvertFrom-Json $json -ErrorAction Stop
  } finally { $body.Dispose() }
}

function Invoke-WorkshopApi {
  param(
    [Parameter(Mandatory)][string]$Uri, [hashtable]$Headers, [string]$UserAgent,
    [string]$Method = 'GET', [string]$Body, [string]$ContentType = 'application/json',
    [ValidateRange(1, 300)][int]$TimeoutSec = 30, [switch]$AllowMissing
  )
  $target = Get-WorkshopUri $Uri
  if (!$script:workshopHttp) {
    Add-Type -AssemblyName System.Net.Http
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    $handler.AutomaticDecompression = [Net.DecompressionMethods]'GZip,Deflate'
    $script:workshopHttp = [Net.Http.HttpClient]::new($handler)
  }
  $timeout = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSec))
  $limit = 8MB
  try {
    for ($redirect = 0; $redirect -le 2; $redirect++) {
      $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method.ToUpperInvariant()), $target)
      $response = $null
      try {
        foreach ($header in $Headers.Keys) { $null = $request.Headers.TryAddWithoutValidation($header, [string]$Headers[$header]) }
        if ($UserAgent) { $null = $request.Headers.TryAddWithoutValidation('User-Agent', $UserAgent) }
        if ($PSBoundParameters.ContainsKey('Body')) {
          $request.Content = [Net.Http.StringContent]::new($Body, [Text.Encoding]::UTF8, $ContentType)
        }
        $response = $script:workshopHttp.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $timeout.Token).GetAwaiter().GetResult()
        $status = [int]$response.StatusCode
        if ($status -in 301,302,303,307,308 -and $response.Headers.Location) {
          if ($redirect -eq 2 -or ($Method -ne 'GET' -and $status -notin 307,308)) { throw 'Unexpected Workshop API redirect.' }
          $next = Get-WorkshopUri ([uri]::new($target, $response.Headers.Location).AbsoluteUri)
          if ($next.Authority -ne $target.Authority) { throw 'The Workshop API redirected to another host.' }
          $target = $next
          continue
        }
        $missing = $AllowMissing -and $status -eq 404 -and $response.Content.Headers.ContentType.MediaType -match 'json$'
        if (!$response.IsSuccessStatusCode -and !$missing) {
          if ($status -eq 429) { throw 'Workshop received too many requests. Wait a moment and try again.' }
          throw "Workshop returned HTTP $status. Try again."
        }
        if ($response.Content.Headers.ContentLength -gt $limit) { throw 'The Workshop response is too large.' }
        $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        try { $result = Read-WorkshopJson $stream $limit $timeout.Token } finally { $stream.Dispose() }
        if (!$missing) { return $result }
        if ($result.error.code -eq 'NOT_FOUND') { return $null }
        throw 'Workshop returned HTTP 404. Try again.'
      } finally {
        if ($response) { $response.Dispose() }
        $request.Dispose()
      }
    }
  } catch [OperationCanceledException] {
    throw [TimeoutException]::new('Workshop did not respond in time. Try again.', $_.Exception)
  } finally {
    $timeout.Dispose()
  }
}
