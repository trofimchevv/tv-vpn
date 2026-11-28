$ErrorActionPreference = 'SilentlyContinue'
$dir = (Join-Path $env:LOCALAPPDATA 'vpn')
$sb  = "$dir\sing-box-1.14.3-windows-amd64\sing-box.exe"
if (-not (Test-Path -LiteralPath $sb)) {
  foreach ($c in @('sing-box.exe', 'sing-box-tv.exe')) {
    $p = Join-Path $dir $c
    if (Test-Path -LiteralPath $p) { $sb = $p; break }
  }
}
$dns = "$dir\dnsproxy\windows-amd64\dnsproxy.exe"
$cfg = "$dir\config.json"
$log = "$dir\watchdog.log"
$stateFile = "$dir\vpn-state.json"
$happConnect = "$dir\happ-connect.ps1"
$nodeExe = 'C:\Program Files\nodejs\node.exe'
$tvStatus = "$dir\tv-status.js"
$tvSetup = "$dir\tv-setup.js"
$keyFile = "$env:USERPROFILE\.ssh\lg_webos"
$tvStamp = "$dir\tv-check.txt"
$tvIp = '192.168.1.50'

$mutex = New-Object System.Threading.Mutex($false, 'Global\vpn-watchdog')
$mutexAcquired = $false
try { $mutexAcquired = $mutex.WaitOne(0) } catch { $mutexAcquired = $true }
if (-not $mutexAcquired) { exit 0 }

function Log($m) { Add-Content $log "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" }

function Get-VpnState {
  try {
    $j = Get-Content $stateFile -Raw | ConvertFrom-Json
    if ($j.state -in @('on','off','connecting')) { return $j }
  } catch {}
  return [pscustomobject]@{ state = 'off'; updated = '2000-01-01T00:00:00' }
}

function Set-VpnState($s, $reason) {
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, 'Local\tvvpn-vpn-state')
    try { [void]$m.WaitOne([TimeSpan]::FromSeconds(5)) } catch [System.Threading.AbandonedMutexException] { }
    $o = [ordered]@{ state = $s; updated = (Get-Date).ToString('o') }
    if ($reason) { $o['reason'] = $reason }
    $o | ConvertTo-Json -Compress | Set-Content $stateFile -Encoding UTF8
  } finally {
    if ($m) { try { [void]$m.ReleaseMutex() } catch {}; try { $m.Dispose() } catch {} }
  }
}

function Test-Port($port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try { $t = $c.ConnectAsync('127.0.0.1', $port); if ($t.Wait(1500) -and $c.Connected) { return $true } } catch {}
  finally { $c.Close() }
  return $false
}

function Test-Happ {
  try {
    $r = & curl.exe -s --socks5-hostname 127.0.0.1:10808 --connect-timeout 5 -m 12 -o NUL -w "%{http_code}" 'https://cp.cloudflare.com/generate_204'
    if ($r -eq '204') { return $true }
  } catch {}
  return $false
}

function Test-Proxy {
  try {
    $r = & curl.exe -s -x http://127.0.0.1:1080 --connect-timeout 5 -m 12 -o NUL -w "%{http_code}" 'https://cp.cloudflare.com/generate_204'
    if ($r -eq '204') { return $true }
  } catch {}
  return $false
}

function Test-Dns {
  try {
    $r = Resolve-DnsName -Name 'www.youtube.com' -Server 127.0.0.1 -Type A -QuickTimeout -ErrorAction Stop
    return [bool]($r | Where-Object { $_.IPAddress })
  } catch { return $false }
}

function Start-SingBox {
  Start-Process -FilePath $sb -ArgumentList 'run','-c',$cfg -WindowStyle Hidden
}

function Start-DnsProxy {
  Start-Process -FilePath $dns -ArgumentList '--listen=0.0.0.0','--port=53','--upstream=https://cloudflare-dns.com/dns-query','--upstream=https://dns.google/dns-query','--fallback=9.9.9.9' -WindowStyle Hidden
}

function Stop-VpnProcesses([switch]$IncludeHapp) {
  $n = 0
  # Happ может быть личным клиентом пользователя (Telegram/интернет).
  # При обычном state=off его не трогаем; закрываем только вместе с TV VPN,
  # когда он сам запустил Happ и операция зависла/сломалась.
  $names = @('sing-box')
  if ($IncludeHapp) { $names += @('Happ','xray') }
  foreach ($name in $names) {
    $ps = @(Get-Process $name -ErrorAction SilentlyContinue)
    if ($ps.Count -gt 0) {
      $n += $ps.Count
      $ps | Stop-Process -Force -ErrorAction SilentlyContinue
    }
  }
  if ($n -gt 0) { Start-Sleep 3 }
  return $n
}

function Invoke-HiddenPs1($file) {
  $out = Join-Path $env:TEMP ('tvvpn_wd_' + [Guid]::NewGuid().ToString('N') + '.txt')
  try {
    $null = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$file) -WindowStyle Hidden -PassThru -Wait -RedirectStandardOutput $out
    if (Test-Path $out) { return (Get-Content $out -Raw) }
    return ''
  } finally {
    Remove-Item $out -Force -ErrorAction SilentlyContinue
  }
}

function Remove-OrphanXray {
  $l = Get-NetTCPConnection -LocalPort 10808 -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $l) { return }
  $keep = $l.OwningProcess
  $xs = @(Get-Process xray -ErrorAction SilentlyContinue)
  if ($xs.Count -gt 1) {
    Log "orphan xray $($xs.Count) -> keep $keep"
    foreach ($x in $xs) { if ($x.Id -ne $keep) { Stop-Process -Id $x.Id -Force -ErrorAction SilentlyContinue } }
    Start-Sleep 1
  }
}

function Test-TvOnline {
  $ping = New-Object System.Net.NetworkInformation.Ping
  try { return ($ping.Send($tvIp, 900).Status -eq 'Success') } catch { return $false }
  finally { $ping.Dispose() }
}

function Ensure-TvProxy {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $last = 0
  if (Test-Path $tvStamp) { [void][int64]::TryParse((Get-Content $tvStamp -Raw).Trim(), [ref]$last) }
  if (($now - $last) -lt 240) { return }
  Set-Content $tvStamp $now -Encoding ASCII
  if (-not (Test-TvOnline)) { return }
  if (-not (Test-Path $keyFile)) {
    Log 'TV online, no key -> setup attempt'
    $env:TV_WAIT_MIN = '0'
    $out = & $nodeExe $tvSetup 2>&1 | Out-String
    $lastLine = ($out -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
    Log ('tv-setup: ' + $lastLine)
    return
  }
  $raw = & $nodeExe $tvStatus 2>&1 | Out-String
  $line = ($raw -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1)
  if (-not $line) { Log 'TV status unavailable'; return }
  try { $t = $line | ConvertFrom-Json } catch { Log 'TV status parse failed'; return }
  if (-not $t.ok) { Log 'TV status not ok'; return }
  $srv = ''
  if ($t.proxy.servers) { $srv = ($t.proxy.servers -join ',') }
  if ($t.proxy.method -eq 'manual' -and $srv -like '*192.168.1.2:1080*') {
    Log 'TV proxy OK'
    return
  }
  Log "TV proxy missing ($($t.proxy.method) $srv) -> apply"
  $env:TV_WAIT_MIN = '0'
  $out = & $nodeExe $tvSetup 2>&1 | Out-String
  $lastLine = ($out -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
  Log ('tv-setup: ' + $lastLine)
}

try {
  if ((Test-Path $log) -and ((Get-Item $log).Length -gt 1MB)) {
    $tail = Get-Content $log -Tail 1500
    Set-Content $log $tail -Encoding UTF8
  }

  if (-not (Test-Path $cfg)) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "$dir\build-config.ps1" -Mode happ | Out-Null
  }

  $st = Get-VpnState

  if ($st.state -eq 'connecting') {
    $age = ((Get-Date) - [datetime]$st.updated).TotalMinutes
    if ($age -gt 5) {
      Log 'connecting stuck > 5m -> force off'
      Set-VpnState 'off' 'stalled'
      Remove-Item (Join-Path $dir 'tvvpn-started-happ.json') -Force -ErrorAction SilentlyContinue
      $null = Stop-VpnProcesses -IncludeHapp
    } else {
      exit 0
    }
  }

  $st = Get-VpnState
  if ($st.state -ne 'on') {
    # state=off означает «TV VPN не нужен». Личный Happ пользователя
    # оставляем работать, иначе пропадает Telegram и интернет.
    Remove-Item (Join-Path $dir 'tvvpn-started-happ.json') -Force -ErrorAction SilentlyContinue
    $n = Stop-VpnProcesses
    if ($n -gt 0) { Log "state=off -> stopped $n VPN processes" }
    $dp = Get-Process dnsproxy -ErrorAction SilentlyContinue
    if (-not $dp) { Start-DnsProxy; Start-Sleep 4 }
    exit 0
  }

  # VPN enabled: maintain Happ
  $happWasDown = $false
  if (-not (Test-Happ)) {
    $happWasDown = $true
    if (Test-Port 10808) {
      Log 'Happ port open but uplink dead -> restart Happ'
      Stop-VpnProcesses -IncludeHapp | Out-Null
    } else {
      Log 'Happ offline -> auto-connect'
    }
    $out = Invoke-HiddenPs1 $happConnect
    $last = (($out -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1)
    Log ('happ-connect: ' + $last)
    if (Test-Happ) { Log 'Happ recovered' } else { Log 'Happ still down' }
  }
  Remove-OrphanXray

  $proc = Get-Process sing-box -ErrorAction SilentlyContinue | Select-Object -First 1
  $restarted = $false
  if (-not $proc) {
    Log 'sing-box not running -> start'
    Start-SingBox
    Start-Sleep 10
    $restarted = $true
  } elseif ((Get-Item $cfg).LastWriteTime -gt $proc.StartTime.AddSeconds(2)) {
    Log 'config newer than process -> restart'
    Stop-Process -Name sing-box -Force -ErrorAction SilentlyContinue
    Start-Sleep 3
    Start-SingBox
    Start-Sleep 10
    $restarted = $true
  }

  if (-not (Test-Proxy)) {
    if (Test-Happ) {
      Log 'proxy not alive -> restart sing-box'
      Stop-Process -Name sing-box -Force -ErrorAction SilentlyContinue
      Start-Sleep 3
      Start-SingBox
      Start-Sleep 12
      if (Test-Proxy) { Log 'proxy recovered after restart' } else { Log 'proxy still down after restart' }
    } else {
      Log 'proxy down (Happ unavailable)'
    }
  } elseif (-not $restarted -and -not $happWasDown) {
    Log 'proxy OK'
  }

  $dp = Get-Process dnsproxy -ErrorAction SilentlyContinue
  if (-not $dp) {
    Log 'dnsproxy not running -> start'
    Start-DnsProxy
    Start-Sleep 5
  }
  if (-not (Test-Dns)) {
    Log 'dns not answering -> restart dnsproxy'
    Stop-Process -Name dnsproxy -Force -ErrorAction SilentlyContinue
    Start-Sleep 2
    Start-DnsProxy
    Start-Sleep 5
    if (Test-Dns) { Log 'dns recovered' } else { Log 'dns still down' }
  }

  Ensure-TvProxy
} finally {
  $mutex.ReleaseMutex()
  $mutex.Dispose()
}
