param(
  [string]$Mode = 'auto',
  [int]$Limit = 0,
  [string]$OutFile = '',
  [int]$Port = 1080,
  [string]$Controller = '127.0.0.1:9090',
  [string]$Listen = '0.0.0.0',
  [switch]$NoGroup
)
$ErrorActionPreference = 'Stop'
$outDir = (Join-Path $env:LOCALAPPDATA 'vpn')
if (-not $OutFile) { $OutFile = "$outDir\config.json" }

function Q([string]$qs, [string]$k) {
  if ($qs -match ("(^|&)" + [regex]::Escape($k) + "=([^&]*)")) { return [Uri]::UnescapeDataString($Matches[2]) }
  return $null
}

if ($Mode -eq 'happ') {
  $cfg = [ordered]@{
    log = [ordered]@{ level = 'warn' }
    experimental = [ordered]@{
      clash_api = [ordered]@{ external_controller = $Controller }
      cache_file = [ordered]@{ enabled = $false }
    }
    inbounds = @(
      [ordered]@{ type = 'mixed'; tag = 'proxy-in'; listen = $Listen; listen_port = $Port }
    )
    outbounds = @(
      [ordered]@{ type = 'socks'; tag = 'happ'; server = '127.0.0.1'; server_port = 10808; version = '5' }
      [ordered]@{ type = 'direct'; tag = 'direct' }
    )
  }
  $json = $cfg | ConvertTo-Json -Depth 12
  [System.IO.File]::WriteAllText($OutFile, $json, [System.Text.UTF8Encoding]::new($false))
  Write-Output "happ config written: $OutFile"
  exit 0
}

$allLinks = @(Get-Content "$outDir\links.txt" | Where-Object { $_ -match '^vless://' } | Select-Object -Unique)

$links = @()
$useVerified = $false
if ($Mode -eq 'all') {
  $links = $allLinks
}
elseif ($Mode -in @('auto','verified') -and (Test-Path "$outDir\verified.txt")) {
  $ver = @(Get-Content "$outDir\verified.txt" | Where-Object { $_ -match "^[^`t]+`t\d+" })
  if ($ver.Count -ge 8) {
    $order = [ordered]@{}
    foreach ($line in $ver) { $t = ($line -split "`t")[0]; if (-not $order.Contains($t)) { $order[$t] = $true } }
    $map = @{}
    foreach ($l in $allLinks) {
      if ($l -match '^vless://[^@]+@([^:/?#]+):(\d+)') { $map["$($Matches[1]):$($Matches[2])"] = $l }
    }
    foreach ($t in $order.Keys) { if ($map.ContainsKey($t)) { $links += $map[$t] } }
    if ($links.Count -ge 8) { $useVerified = $true }
  }
}

if (-not $useVerified -and $Mode -ne 'all') {
  $links = @($allLinks | Sort-Object { Get-Random } | Select-Object -First 150)
}
if ($Limit -gt 0 -and $links.Count -gt $Limit) { $links = @($links | Select-Object -First $Limit) }

Write-Output "using: $($links.Count) (verified: $useVerified)"

$outbounds = @()
$seenTags = @{}
foreach ($l in $links) {
  if ($l -notmatch '^vless://([^@]+)@([^:/?#]+):(\d+)\?(.*)$') { continue }
  $uuid = $Matches[1]; $host_ = $Matches[2]; $port = [int]$Matches[3]; $qs = $Matches[4]
  $tag = "$host_`:$port"
  if ($seenTags.ContainsKey($tag)) { continue }
  $qs2 = ($qs -split '#')[0]
  $sec = Q $qs2 'security'
  if ($sec -notin @('reality','tls','none')) { continue }
  $type = Q $qs2 'type'; if (-not $type) { $type = 'tcp' }
  if ($type -notin @('tcp','ws','grpc','http')) { continue }
  $sni = Q $qs2 'sni'; if (-not $sni) { $sni = Q $qs2 'peer' }
  $fp = Q $qs2 'fp'
  $pbk = Q $qs2 'pbk'
  $sid = Q $qs2 'sid'
  $flow = Q $qs2 'flow'
  $path = Q $qs2 'path'
  $host2 = Q $qs2 'host'
  $svc = Q $qs2 'serviceName'
  $ob = [ordered]@{
    type = 'vless'; tag = $tag
    server = $host_; server_port = $port; uuid = $uuid
  }
  if ($flow -and $flow -notin @('xtls-rprx-vision')) { $flow = $null }
  if ($flow) { $ob.flow = $flow }
  if ($sec -in @('reality','tls')) {
    $tls = [ordered]@{ enabled = $true; server_name = $(if ($sni) { $sni } else { $host_ }) }
    if ($sec -eq 'reality') {
      $tls.reality = [ordered]@{ enabled = $true; public_key = $pbk; short_id = $(if ($sid) { $sid } else { '' }) }
      $tls.utls = [ordered]@{ enabled = $true; fingerprint = $(if ($fp) { $fp } else { 'chrome' }) }
    } else {
      if ($fp) { $tls.utls = [ordered]@{ enabled = $true; fingerprint = $fp } }
    }
    $ob.tls = $tls
  }
  if ($type -ne 'tcp') {
    $tr = [ordered]@{ type = $type }
    if ($type -eq 'ws') {
      if ($path) { $tr.path = $path }
      if ($host2) { $tr.headers = [ordered]@{ Host = $host2 } }
    } elseif ($type -eq 'grpc') {
      if ($svc) { $tr.service_name = $svc }
    } elseif ($type -eq 'http') {
      $tr.method = 'GET'
      if ($path) { $tr.path = $path }
      if ($host2) { $tr.headers = [ordered]@{ Host = $host2 } }
    }
    $ob.transport = $tr
  }
  $seenTags[$tag] = $true
  $outbounds += [pscustomobject]$ob
}
Write-Output "usable outbounds: $($outbounds.Count)"

if ($outbounds.Count -eq 0) { Write-Output "ABORT: no outbounds"; exit 1 }

$allOutbounds = @()
$allOutbounds += [ordered]@{ type = 'http'; tag = 'happ'; server = '127.0.0.1'; server_port = 10809 }
$allOutbounds += $outbounds
if ($NoGroup) {
  $finalOutbounds = $allOutbounds
} else {
  $finalOutbounds = @(
    [ordered]@{ type = 'urltest'; tag = 'auto'; outbounds = @($allOutbounds | ForEach-Object { $_.tag }); url = 'https://cp.cloudflare.com/generate_204'; interval = '3m' }
    [ordered]@{ type = 'direct'; tag = 'direct' }
  ) + $allOutbounds
}

$cfg = [ordered]@{
  log = [ordered]@{ level = 'warn' }
  experimental = [ordered]@{
    clash_api = [ordered]@{ external_controller = $Controller }
    cache_file = [ordered]@{ enabled = $false }
  }
  inbounds = @(
    [ordered]@{
      type = 'mixed'; tag = 'proxy-in'
      listen = $Listen; listen_port = $Port
    }
  )
  outbounds = $finalOutbounds
}
$json = $cfg | ConvertTo-Json -Depth 12
[System.IO.File]::WriteAllText($OutFile, $json, [System.Text.UTF8Encoding]::new($false))
Write-Output "config written: $OutFile ($((Get-Item $OutFile).Length) bytes)"
