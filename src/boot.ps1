param([switch]$ShowGui)

$ErrorActionPreference = 'SilentlyContinue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'watchdog.log'
$stateFile = Join-Path $dir 'vpn-state.json'
$dns = Join-Path $dir 'dnsproxy\windows-amd64\dnsproxy.exe'

function Log($m) { Add-Content $log "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" }

[pscustomobject]@{ state = 'off'; updated = (Get-Date).ToString('o') } | ConvertTo-Json -Compress | Set-Content $stateFile -Encoding UTF8

foreach ($name in @('sing-box')) {
  Get-Process $name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}
Remove-Item (Join-Path $dir 'aegis-started-happ.json') -Force -ErrorAction SilentlyContinue
Start-Sleep 2
Log 'boot: VPN forced off'

# Если прошлая сессия умерла, оставив системный прокси на мёртвом локальном
# порту, браузеры остаются без интернета. Убираем только такой прокси;
# живой Happ (10808/10809) не трогаем.
try {
  $reg = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
  $pi = Get-ItemProperty $reg -ErrorAction SilentlyContinue
  if ($pi -and $pi.ProxyEnable -eq 1 -and $pi.ProxyServer) {
    $dead = $false
    $alive = $false
    foreach ($e in ([string]$pi.ProxyServer -split ';')) {
      if ($e.Trim() -match '(?i)^(?:https?=|socks=)?(?:127\.0\.0\.1|localhost):(\d+)$') {
        $c = New-Object System.Net.Sockets.TcpClient
        try {
          $t = $c.ConnectAsync('127.0.0.1', [int]$Matches[1])
          if ($t.Wait(800) -and $c.Connected) { $alive = $true } else { $dead = $true }
        } catch { $dead = $true } finally { $c.Close() }
      }
    }
    if ($dead -and -not $alive) {
      Set-ItemProperty $reg -Name ProxyEnable -Value 0
      Log 'boot: stale system proxy disabled'
    }
  }
} catch { }

if ((Test-Path -LiteralPath $dns) -and -not (Get-Process dnsproxy -ErrorAction SilentlyContinue)) {
  Start-Process -FilePath $dns -ArgumentList '--listen=0.0.0.0','--port=53','--upstream=https://cloudflare-dns.com/dns-query','--upstream=https://dns.google/dns-query','--fallback=9.9.9.9' -WindowStyle Hidden
}

$loop = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine -like '*watchdog-loop.ps1*' }
if (-not $loop) {
  Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',(Join-Path $dir 'watchdog-loop.ps1')) -WindowStyle Hidden
}

$gui = Get-Process powershell -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle -eq 'Aegis VPN' }
if (-not $gui) {
  $guiArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',(Join-Path $dir 'VPNControl.ps1'))
  if (-not $ShowGui) { $guiArgs += '-StartHidden' }
  Start-Process -FilePath 'powershell.exe' -ArgumentList $guiArgs -WindowStyle Hidden
}
