[CmdletBinding()]
param(
  [switch]$Undo,
  [switch]$Status,
  [string]$Socks = 'socks5://127.0.0.1:10808',
  [string]$TunName = 'HappGwTun',
  [string]$TunIp = '10.210.0.1',
  [string]$LanCidr = '192.168.1.0/24',
  [string]$LanAdapter = 'Ethernet'
)

$ErrorActionPreference = 'Stop'
$tun2proxy = (Join-Path $env:LOCALAPPDATA 'vpn\tun2proxy-bin.exe')
$fwName = 'Aegis TV gateway (LAN only)'
$logFile = Join-Path $PSScriptRoot 'tv-gateway.log'

# Google AS ranges that serve YouTube (web + video CDN).
$targets = @(
  '142.250.0.0/15',
  '172.217.0.0/16',
  '216.58.192.0/19',
  '74.125.0.0/16',
  '173.194.0.0/16',
  '64.233.160.0/19',
  '108.177.0.0/17'
)

function Say([string]$m) {
  $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
  Add-Content -Path $logFile -Value $line
  Write-Host $line
}

function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Show-Status {
  $ad = Get-NetAdapter -Name $TunName -ErrorAction SilentlyContinue
  if ($ad) { "adapter   : $($ad.Name) / $($ad.Status)" } else { "adapter   : absent" }
  $ip = Get-NetIPAddress -InterfaceAlias $TunName -AddressFamily IPv4 -ErrorAction SilentlyContinue
  if ($ip) { "tun ip    : $($ip.IPAddress)/$($ip.PrefixLength)" }
  "routes    : $((Get-NetRoute -InterfaceAlias $TunName -ErrorAction SilentlyContinue | Measure-Object).Count)"
  "forwarding: $((Get-NetIPInterface -InterfaceAlias $LanAdapter -AddressFamily IPv4 -ErrorAction SilentlyContinue).Forwarding)"
  "process   : $((Get-Process -Name 'tun2proxy-bin' -ErrorAction SilentlyContinue | Measure-Object).Count) running"
}

function Remove-All {
  Say 'undo: started'
  Get-Process -Name 'tun2proxy-bin' -ErrorAction SilentlyContinue | Stop-Process -Force
  Start-Sleep -Seconds 2
  foreach ($p in $targets) {
    Get-NetRoute -DestinationPrefix $p -InterfaceAlias $TunName -ErrorAction SilentlyContinue |
      Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
  }
  Remove-NetIPAddress -InterfaceAlias $TunName -Confirm:$false -ErrorAction SilentlyContinue
  Remove-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceAlias $TunName -Confirm:$false -ErrorAction SilentlyContinue
  Set-NetIPInterface -InterfaceAlias $TunName -Forwarding Disabled -AddressFamily IPv4 -ErrorAction SilentlyContinue
  Set-NetIPInterface -InterfaceAlias $LanAdapter -Forwarding Disabled -AddressFamily IPv4 -ErrorAction SilentlyContinue
  Get-NetFirewallRule -DisplayName $fwName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
  Get-NetAdapter -Name $TunName -ErrorAction SilentlyContinue | Disable-NetAdapter -Confirm:$false
  Say 'undo: done'
  Show-Status
}

function Start-All {
  if (-not (Test-Admin)) { throw 'Run elevated: powershell -Verb RunAs' }
  if (-not (Test-Path $tun2proxy)) { throw "not found: $tun2proxy" }
  if (-not (Get-NetTCPConnection -LocalPort 10808 -State Listen -ErrorAction SilentlyContinue)) {
    throw 'SOCKS 127.0.0.1:10808 is not listening - turn the VPN on first (vpn-toggle.ps1 on)'
  }

  Say "start: tun2proxy -> $Socks"
  $args = @('--tun', $TunName, '--proxy', $Socks, '--dns', 'direct', '-v', 'info')
  $proc = Start-Process -FilePath $tun2proxy -ArgumentList $args -WorkingDirectory (Split-Path $tun2proxy) -WindowStyle Hidden -PassThru
  Say "start: pid=$($proc.Id)"

  $ad = $null
  for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 500
    $ad = Get-NetAdapter -Name $TunName -ErrorAction SilentlyContinue
    if ($ad) { break }
  }
  if (-not $ad) { throw 'tun adapter did not appear; check tv-gateway.log and Happ VPN state' }
  Say "start: adapter up ($($ad.Status))"

  if (-not (Get-NetIPAddress -InterfaceAlias $TunName -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
    New-NetIPAddress -InterfaceAlias $TunName -IPAddress $TunIp -PrefixLength 24 -AddressFamily IPv4 | Out-Null
    Say "start: ip $TunIp/24 assigned"
  }

  Set-NetIPInterface -InterfaceAlias $TunName -Forwarding Enabled -AddressFamily IPv4 -ErrorAction SilentlyContinue
  Set-NetIPInterface -InterfaceAlias $LanAdapter -Forwarding Enabled -AddressFamily IPv4
  Say 'start: ip forwarding enabled'

  foreach ($p in $targets) {
    New-NetRoute -DestinationPrefix $p -InterfaceAlias $TunName -NextHop 0.0.0.0 -AddressFamily IPv4 -RouteMetric 5 -ErrorAction SilentlyContinue | Out-Null
  }
  Say "start: routes added ($($targets.Count))"

  if (-not (Get-NetFirewallRule -DisplayName $fwName -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName $fwName -Direction Inbound -Action Allow -Protocol Any `
      -RemoteAddress $LanCidr -InterfaceAlias $LanAdapter -Profile Any | Out-Null
    Say 'start: firewall allow rule added (LAN only)'
  }

  # Self-check: Google now must be reached through the tunnel. If it is not, the
  # VPN path got captured by our own routes - roll everything back immediately.
  $code = (& curl.exe -s -o NUL -w '%{http_code}' --max-time 15 https://www.google.com/generate_204) 2>&1
  $plain = (& curl.exe -s -o NUL -w '%{http_code}' --max-time 15 https://www.wikipedia.org) 2>&1
  Say "self-check: google=$code wikipedia=$plain"
  if ("$code" -ne '204') {
    Say 'self-check FAILED - undoing automatically'
    Remove-All
    throw 'tunnel path broken after applying routes; system restored to previous state'
  }

  Say 'start: done'
  Show-Status
}

if (-not (Test-Path $logFile)) { '' | Out-File $logFile }

if ($Status) { Show-Status; return }
if ($Undo) {
  if (-not (Test-Admin)) { throw 'undo also needs administrator rights' }
  Remove-All
  return
}
Start-All
