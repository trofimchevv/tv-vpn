param(
  [Parameter(Mandatory=$true)][ValidateSet('on','off','select')][string]$Action,
  [string]$RequestedAt
)

$ErrorActionPreference = 'Stop'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'vpn-op.log'
$stateFile = Join-Path $dir 'vpn-state.json'
$happExe = if (Test-Path 'C:\Program Files\FlyFrogLLC\Happ\Happ.exe') { 'C:\Program Files\FlyFrogLLC\Happ\Happ.exe' } else { (Join-Path $env:LOCALAPPDATA 'Happ\Happ.exe') }
$sb = Join-Path $dir 'sing-box-1.14.3-windows-amd64\sing-box.exe'
if (-not (Test-Path -LiteralPath $sb)) {
  foreach ($c in @('sing-box.exe', 'sing-box-tv.exe')) {
    $p = Join-Path $dir $c
    if (Test-Path -LiteralPath $p) { $sb = $p; break }
  }
}
$cfg = Join-Path $dir 'config.json'
$selector = Join-Path $dir 'vpn-select-youtube.ps1'

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class TVVPNFg {
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
}
"@
$prevFg = [TVVPNFg]::GetForegroundWindow()

function Log($m) {
  try { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Action] $m" | Add-Content -Path $log -Encoding UTF8 } catch {}
}

$script:runId = [Guid]::NewGuid().ToString('N')

# Время, когда пользователь/движок попросил включить. Если после этого
# пришло "выключить", этот on уже не имеет права что-либо запускать.
$script:requestedAt = [DateTimeOffset]::MinValue
if ($RequestedAt) {
  try { $script:requestedAt = [DateTimeOffset]::Parse($RequestedAt) } catch { }
}
if ($script:requestedAt -eq [DateTimeOffset]::MinValue) {
  $script:requestedAt = [DateTimeOffset]::Now
}

function Get-UpdatedAt($j) {
  try { return [DateTimeOffset]::Parse([string]$j.updated) } catch { return [DateTimeOffset]::MinValue }
}

function Get-StateObj {
  try {
    $j = Get-Content $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json
    if ($j.state -in @('on', 'off', 'connecting')) { return $j }
  } catch {}
  return $null
}

function Set-State($s, $reason) {
  $o = [ordered]@{ state = $s; updated = (Get-Date).ToString('o') }
  if ($reason) { $o['reason'] = $reason }
  if ($s -eq 'connecting') {
    # Владелец текущей операции. По смене runId старый "on" понимает,
    # что его отменили, и больше ничего не включает.
    $o['runId'] = $script:runId
    $o['pid'] = $PID
  }
  $o | ConvertTo-Json -Compress | Set-Content $stateFile -Encoding UTF8
}

# Проверка и запись состояния должны быть одной атомарной операцией:
# иначе "выключить" может вклиниться между проверкой и Set-State, и
# включение перезапишет решение пользователя.
function Invoke-StateLock {
  param([scriptblock]$Body)
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, 'Local\tvvpn-vpn-state')
    try { [void]$m.WaitOne([TimeSpan]::FromSeconds(5)) } catch [System.Threading.AbandonedMutexException] { }
    return (& $Body)
  } finally {
    if ($m) {
      try { [void]$m.ReleaseMutex() } catch {}
      try { $m.Dispose() } catch {}
    }
  }
}

function Test-Cancelled {
  $j = Get-StateObj
  if (-not $j) { return $false }
  if ($j.state -eq 'off') { return $true }
  if ($j.state -eq 'connecting' -and $j.runId -and ([string]$j.runId -ne $script:runId)) { return $true }
  return $false
}

function Exit-IfCancelled {
  if (-not (Test-Cancelled)) { return }
  Log 'cancelled by user'
  $j = Get-StateObj
  # Останавливаем процессы только если это именно "выключено", а не
  # новая операция "включить", которая уже сменила runId.
  if ($j -and $j.state -eq 'off') { Stop-Vpn }
  exit 2
}

function Test-Port($port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try { $t = $c.ConnectAsync('127.0.0.1', $port); if ($t.Wait(1200) -and $c.Connected) { return $true } } catch {}
  finally { $c.Close() }
  return $false
}

function Test-Proxy {
  try {
    $r = & curl.exe -s -x http://127.0.0.1:1080 --connect-timeout 5 -m 12 -o NUL -w "%{http_code}" 'https://cp.cloudflare.com/generate_204'
    return ($r -eq '204')
  } catch { return $false }
}

function Test-Happ {
  try {
    $r = & curl.exe -s --socks5-hostname 127.0.0.1:10808 --connect-timeout 2 -m 6 -o NUL -w "%{http_code}" 'https://cp.cloudflare.com/generate_204'
    return ($r -eq '204')
  } catch { return $false }
}

function Hide-Happ {
  try {
    Add-Type @"
using System;
using System.Runtime.InteropServices;
public class TVVPNWin { [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c); }
"@
    Get-Process Happ -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | ForEach-Object { [void][TVVPNWin]::ShowWindow($_.MainWindowHandle, 6) }
  } catch {}
}

function Restore-FgIfHapp {
  try {
    $hp = Get-Process Happ -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if (-not $hp) { return }
    $fg = [TVVPNFg]::GetForegroundWindow()
    if ($fg -eq $hp.MainWindowHandle -and $prevFg -ne [IntPtr]::Zero -and $prevFg -ne $hp.MainWindowHandle) {
      $fgPid = 0
      [void][TVVPNFg]::GetWindowThreadProcessId($fg, [ref]$fgPid)
      [void][TVVPNFg]::AttachThreadInput([uint32]$PID, $fgPid, $true)
      [void][TVVPNFg]::SetForegroundWindow($prevFg)
      [void][TVVPNFg]::AttachThreadInput([uint32]$PID, $fgPid, $false)
    }
  } catch {}
}

function Clear-StaleSystemProxy {
  # Если системный прокси указывает на локальный порт, который уже никто
  # не слушает, браузеры и приложения остаются без интернета. Гасим такой
  # прокси. Живой локальный прокси (например, собственный Happ) не трогаем.
  try {
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $p = Get-ItemProperty $k -ErrorAction SilentlyContinue
    if (-not $p -or $p.ProxyEnable -ne 1 -or -not $p.ProxyServer) { return }
    $dead = $false
    $alive = $false
    foreach ($e in ([string]$p.ProxyServer -split ';')) {
      if ($e.Trim() -match '(?i)^(?:https?=|socks=)?(?:127\.0\.0\.1|localhost):(\d+)$') {
        if (Test-Port ([int]$Matches[1])) { $alive = $true } else { $dead = $true }
      }
    }
    if ($dead -and -not $alive) {
      Set-ItemProperty $k -Name ProxyEnable -Value 0
      Log 'stale system proxy disabled'
    }
  } catch { Log ('proxy cleanup failed: ' + $_.Exception.Message) }
}

$happMarker = Join-Path $dir 'tvvpn-started-happ.json'

function Stop-Vpn {
  Get-Process sing-box -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  # Happ закрываем только если его запустил сам TV VPN. Если Happ уже был
  # запущен пользователем, оставляем его и его прокси работать.
  $killHapp = $false
  if (Test-Path $happMarker) {
    try {
      $m = Get-Content $happMarker -Raw -ErrorAction Stop | ConvertFrom-Json
      $killHapp = -not [bool]$m.preexisting
    } catch { $killHapp = $false }
    Remove-Item $happMarker -Force -ErrorAction SilentlyContinue
  }
  if ($killHapp) {
    Get-Process Happ,xray -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  }
  Start-Sleep 3
  Clear-StaleSystemProxy
}

function Start-SingBox {
  if (Get-Process sing-box -ErrorAction SilentlyContinue) { return }
  Start-Process -FilePath $sb -ArgumentList 'run','-c',$cfg -WindowStyle Hidden
  Start-Sleep 6
}

function Run-Selector {
  $out = Join-Path $env:TEMP ('tvvpn_sel_' + [Guid]::NewGuid().ToString('N') + '.txt')
  try {
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$selector) -WindowStyle Hidden -PassThru -RedirectStandardOutput $out
    # Не ждём селектор слепо: при "выключить" убиваем его вместе с детьми,
    # иначе он может доработать и включить сервер уже после закрытия.
    while (-not $p.HasExited) {
      if (Test-Cancelled) {
        Log 'selector cancelled'
        try { & taskkill.exe /PID $p.Id /T /F 2>$null | Out-Null } catch {}
        return ''
      }
      Start-Sleep -Milliseconds 500
    }
    $text = ''
    if (Test-Path $out) { $text = (Get-Content $out -Raw -Encoding UTF8 -ErrorAction SilentlyContinue) }
    return $text
  } finally {
    Remove-Item $out -Force -ErrorAction SilentlyContinue
  }
}

Log "started (state=$(try { ((Get-Content $stateFile -Raw) | ConvertFrom-Json).state } catch { '?' }))"

try {
  if ($Action -eq 'off') {
    # Сначала фиксируем намерение "выключено": любой параллельный "on"
    # увидит это на следующей проверке и не включит прокси обратно.
    # Запись под мьютексом, чтобы не проиграть гонку с финальным Set-State on.
    $prev = Invoke-StateLock {
      $p = Get-StateObj
      Set-State 'off' 'user'
      return $p
    }

    # Если сейчас выполняется "on" — гасим его вместе с дочерними
    # процессами (selector, happ-connect). Это best-effort: если процесс
    # запущен с другими правами, он всё равно остановится сам по state.
    if ($prev -and $prev.state -eq 'connecting' -and $prev.pid) {
      $onPid = 0
      if ([int]::TryParse([string]$prev.pid, [ref]$onPid) -and $onPid -ne $PID) {
        $ci = Get-CimInstance Win32_Process -Filter ("ProcessId=$onPid") -ErrorAction SilentlyContinue
        if ($ci -and $ci.CommandLine -match 'vpn-toggle\.ps1' -and $ci.CommandLine -match '-Action\s+on') {
          Log ('cancelling active on pid=' + $onPid)
          & taskkill.exe /PID $onPid /T /F 2>$null | Out-Null
          Start-Sleep 1
        }
      }
    }

    Stop-Vpn
    Start-Sleep 2
    # 10808 может остаться живым намеренно: если Happ был запущен пользователем,
    # TV VPN его не закрывает. Признак успеха — погас собственный прокси 1080.
    $ok = -not (Test-Port 1080)
    Log ('disabled: proxy1080={0} happ10808={1}' -f (Test-Port 1080), (Test-Port 10808))
    if ($ok) { 'off' } else { 'off-partial' }
    exit 0
  }

  if ($Action -eq 'on') {
    $start = Invoke-StateLock {
      $prev = Get-StateObj
      if ($prev -and $prev.state -eq 'off' -and $prev.reason -eq 'user' -and (Get-UpdatedAt $prev) -gt $script:requestedAt) {
        return 'cancelled'
      }
      Set-State 'connecting'
      return 'ok'
    }
    if ($start -eq 'cancelled') {
      Log 'not starting: user turned VPN off after this request'
      exit 2
    }
    Exit-IfCancelled
  }
  if ($Action -eq 'select') {
    # Выбор сервера тоже не должен работать после явного "выключить".
    Exit-IfCancelled
  }

  # Запоминаем, был ли Happ запущен до TV VPN: при выключении не закрываем
  # чужой Happ, иначе у пользователя пропадут Telegram и интернет через Happ.
  if (-not (Test-Path $happMarker)) {
    try {
      @{ preexisting = [bool](Get-Process Happ -ErrorAction SilentlyContinue) } |
        ConvertTo-Json -Compress | Set-Content $happMarker -Encoding UTF8
    } catch { }
  }

  if (-not (Get-Process Happ -ErrorAction SilentlyContinue)) {
    Exit-IfCancelled
    Log 'starting Happ'
    if (-not (Test-Path $happExe)) { throw 'Happ.exe not found' }
    Start-Process -FilePath $happExe -WindowStyle Minimized
    for ($i = 0; $i -lt 45; $i++) {
      Start-Sleep 1
      Exit-IfCancelled
      if (Get-Process Happ -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 }) { break }
    }
  }
  Start-Sleep 4
  Exit-IfCancelled

  Log 'selecting YouTube server'
  Exit-IfCancelled
  $sel = Run-Selector
  Log ('selector: ' + (($sel -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1))
  Exit-IfCancelled

  if (-not (Test-Happ)) {
    Log 'Happ uplink not ready, trying connect helper'
    $hc = Join-Path $dir 'happ-connect.ps1'
    $out = Join-Path $env:TEMP ('tvvpn_hc_' + [Guid]::NewGuid().ToString('N') + '.txt')
    $null = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$hc) -WindowStyle Hidden -PassThru -Wait -RedirectStandardOutput $out
    Remove-Item $out -Force -ErrorAction SilentlyContinue
    Exit-IfCancelled
  }

  if (-not (Test-Happ)) {
    Exit-IfCancelled
    Log 'failed: Happ did not connect'
    throw 'Happ did not connect'
  }

  Exit-IfCancelled
  Start-SingBox
  Exit-IfCancelled
  $proxy = $false
  for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep 1
    Exit-IfCancelled
    if (Test-Proxy) { $proxy = $true; break }
  }
  if (-not $proxy) {
    Exit-IfCancelled
    Log 'proxy not ready after sing-box start'
    throw 'proxy not ready'
  }

  Exit-IfCancelled
  Hide-Happ
  Restore-FgIfHapp
  $yt = 0
  try { $yt = [int](& curl.exe -s -x http://127.0.0.1:1080 --connect-timeout 6 -m 20 -o NUL -w "%{http_code}" 'https://www.youtube.com/') } catch {}
  # Пока шла проверка YouTube, пользователь мог нажать "выключить".
  # Финальная проверка и запись 'on' — атомарно, иначе off может
  # проскочить между ними и снова получить включённый прокси.
  $final = Invoke-StateLock {
    $j = Get-StateObj
    if ($j -and $j.state -eq 'off') { return 'cancelled' }
    if ($j -and $j.state -eq 'connecting' -and ([string]$j.runId -ne $script:runId)) { return 'cancelled' }
    Set-State 'on'
    return 'ok'
  }
  if ($final -eq 'cancelled') {
    Log 'cancelled before final state=on'
    Stop-Vpn
    exit 2
  }
  Log "enabled: proxy=204 youtube=$yt"
  'on'
  exit 0
} catch {
  Log ('ERROR: ' + $_.Exception.Message)
  $fail = Invoke-StateLock {
    $j = Get-StateObj
    $mine = ($j -and $j.state -eq 'connecting' -and ([string]$j.runId -eq $script:runId))
    if ($Action -eq 'select') {
      if ($mine -or ($j -and $j.state -eq 'on')) { Set-State 'on' }
      return 'none'
    }
    if ($mine) { Set-State 'off' 'error'; return 'error' }
    if ($j -and $j.state -eq 'off') { return 'off' }
    return 'none'
  }
  if ($fail -eq 'error') {
    Stop-Vpn
  } elseif ($fail -eq 'off') {
    # Пользователь уже выключил VPN — не трогаем его решение и не
    # перезаписываем состояние ошибкой.
    Log 'leaving state off (user cancelled)'
  }
  'error'
  exit 1
}
