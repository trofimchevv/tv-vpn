#Requires -Version 5.1
<#
    Aegis TV - Fix
    ----------------
    Кладёт исправленный конфиг sing-box, поднимает туннель и, главное,
    заставляет ICS раздавать хот-спот именно через TUN-адаптер.
    Запускать от имени администратора (правый клик -> Запустить от имени администратора).

    Файлы должны лежать рядом: Aegis-TV-Fix.ps1 и tv-tun.json

    Режимы:
      .\Aegis-TV-Fix.ps1            - починить и запустить
      .\Aegis-TV-Fix.ps1 -CheckOnly - только проверить текущее состояние
#>
[CmdletBinding()]
param(
    [string]$SingBoxExe = (Join-Path $env:LOCALAPPDATA 'vpn\sing-box-tv.exe'),
    [string]$TunName    = 'AegisTvTun',
    [string]$HotspotIp  = '192.168.137.1',
    [int]$SocksPort     = 0,
    [switch]$CheckOnly
)

$ErrorActionPreference = 'Stop'
$report = New-Object System.Collections.Generic.List[string]

function Say([string]$m)  { Write-Host "[Aegis] $m";          $report.Add("[....] $m") | Out-Null }
function Ok([string]$m)   { Write-Host "[ OK ] $m" -ForegroundColor Green;  $report.Add("[ OK ] $m") | Out-Null }
function Warn([string]$m) { Write-Host "[WARN] $m" -ForegroundColor Yellow; $report.Add("[WARN] $m") | Out-Null }
function Fail([string]$m) { Write-Host "[FAIL] $m" -ForegroundColor Red;    $report.Add("[FAIL] $m") | Out-Null }

# --- 0. Права администратора ------------------------------------------------
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Fail 'Нужны права администратора. Закрой окно и запусти файл правым кликом -> "Запуск от имени администратора".'
    Read-Host 'Enter для выхода'
    exit 1
}

# --- 1. Где лежит sing-box --------------------------------------------------
$exePath = $SingBoxExe
if (-not (Test-Path -LiteralPath $exePath)) {
    Fail "Не найден sing-box: $exePath"
    Fail 'Укажи путь вручную:  .\Aegis-TV-Fix.ps1 -SingBoxExe "C:\path\sing-box-tv.exe"'
    Read-Host 'Enter для выхода'
    exit 1
}
$exePath = (Resolve-Path -LiteralPath $exePath).Path
$workDir = Split-Path -Parent $exePath
Ok "sing-box: $exePath"

$versionText = (& $exePath version 2>&1 | Out-String).Trim()
Say "версия: $($versionText -replace '\s+', ' ')"

# --- 2. Порт SOCKS от Happ --------------------------------------------------
function Test-TcpPort([int]$Port) {
    try {
        $client = New-Object Net.Sockets.TcpClient
        $async  = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne(700)) { $client.Close(); return $false }
        $client.EndConnect($async)
        $client.Close()
        return $true
    } catch { return $false }
}

if ($SocksPort -le 0) {
    foreach ($candidate in @(10808, 1080, 2080, 10809, 7890)) {
        if (Test-TcpPort $candidate) { $SocksPort = $candidate; break }
    }
}
if ($SocksPort -le 0) {
    Fail 'Не нашёл локальный SOCKS-порт Happ (10808/1080/2080). Сначала включи VPN в самом Happ.'
    Fail 'Если порт другой, запусти:  .\Aegis-TV-Fix.ps1 -SocksPort 12345'
    Read-Host 'Enter для выхода'
    exit 1
}
Ok "SOCKS порт: $SocksPort"

# --- 3. Проверка, что через Happ реально есть выход ------------------------
if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
    $code = (& curl.exe -s -o NUL -w "%{http_code}" --max-time 20 --socks5-hostname "127.0.0.1:$SocksPort" "https://www.google.com/generate_204" 2>$null | Out-String).Trim()
    if ($code -eq '204') { Ok 'Happ пропускает трафик (204 от google)' }
    else { Warn "Через SOCKS не прошёл запрос (ответ: '$code'). Проверь, что VPN в Happ подключён." }
} else {
    Warn 'curl.exe не найден, проверку выхода через Happ пропускаю'
}

if ($CheckOnly) { $script:checkOnlyMode = $true }

# --- 4. Конфиги -------------------------------------------------------------
$srcCfg = Join-Path $PSScriptRoot 'tv-tun.json'
if (-not (Test-Path -LiteralPath $srcCfg)) {
    Fail "Рядом со скриптом должен лежать tv-tun.json (не найден: $srcCfg)"
    Read-Host 'Enter для выхода'
    exit 1
}

if (-not $CheckOnly) {
    $stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = Join-Path $workDir "aegis-backup-$stamp"
    New-Item -ItemType Directory -Path $backup -Force | Out-Null
    Get-ChildItem -LiteralPath $workDir -Filter 'tv-tun*.json' -ErrorAction SilentlyContinue | Copy-Item -Destination $backup -Force
    Ok "старые конфиги сохранены в $backup"

    $cfg = Get-Content -LiteralPath $srcCfg -Raw | ConvertFrom-Json
    foreach ($ob in $cfg.outbounds) { if ($ob.tag -eq 'happ') { $ob.server_port = $SocksPort } }
    $runtimeCfg = Join-Path $workDir 'tv-tun-runtime.json'
    ($cfg | ConvertTo-Json -Depth 30) | Set-Content -LiteralPath $runtimeCfg -Encoding ASCII
    Copy-Item -LiteralPath $srcCfg -Destination (Join-Path $workDir 'tv-tun.json') -Force
    Ok "новый конфиг: $runtimeCfg"
} else {
    $runtimeCfg = Join-Path $workDir 'tv-tun-runtime.json'
    if (-not (Test-Path -LiteralPath $runtimeCfg)) { $runtimeCfg = Join-Path $workDir 'tv-tun.json' }
}

# --- 5. Перезапуск sing-box -------------------------------------------------
function Stop-SingBox {
    Get-CimInstance Win32_Process -Filter "Name='sing-box-tv.exe' OR Name='sing-box.exe'" -ErrorAction SilentlyContinue |
        ForEach-Object {
            if ($_.ExecutablePath -eq $exePath) { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        }
    # dnsproxy на 53/UDP конфликтует с ICS и больше не нужен
    $dnsProxy = Join-Path $env:LOCALAPPDATA 'vpn\dnsproxy\windows-amd64\dnsproxy.exe'
    Get-CimInstance Win32_Process -Filter "Name='dnsproxy.exe'" -ErrorAction SilentlyContinue |
        ForEach-Object {
            if ($_.ExecutablePath -eq $dnsProxy) { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        }
    Start-Sleep -Milliseconds 800
}

$outLog = Join-Path $workDir 'singbox-tun.log'
$errLog = Join-Path $workDir 'singbox-tun.err.log'

if (-not $CheckOnly) {
    Stop-SingBox
    Remove-Item -LiteralPath $outLog, $errLog -ErrorAction SilentlyContinue
    $proc = Start-Process -FilePath $exePath -ArgumentList @('run', '-c', "`"$runtimeCfg`"") `
                          -RedirectStandardOutput $outLog -RedirectStandardError $errLog `
                          -WindowStyle Hidden -PassThru
    Say 'sing-box запущен, ждём TUN-адаптер...'
} else {
    $proc = Get-Process -Name 'sing-box-tv' -ErrorAction SilentlyContinue | Select-Object -First 1
}

# --- 6. Ждём TUN ------------------------------------------------------------
$tun = $null
for ($i = 0; $i -lt 25; $i++) {
    $tun = Get-NetAdapter -Name $TunName -ErrorAction SilentlyContinue
    if ($tun) { break }
    if ($proc -and $proc.HasExited) { break }
    Start-Sleep -Seconds 1
}

if (-not $tun) {
    Fail "TUN-адаптер $TunName не появился"
    if (Test-Path -LiteralPath $errLog) {
        Say 'последние строки singbox-tun.err.log:'
        Get-Content -LiteralPath $errLog -Tail 20 | ForEach-Object { Write-Host "    $_" }
    }
    $report | Out-File -LiteralPath (Join-Path $workDir 'Aegis-TV-Fix-report.txt') -Encoding UTF8
    Read-Host 'Enter для выхода'
    exit 1
}
Ok "TUN $TunName поднят ($($tun.Status))"

$routes = @(Get-NetRoute -InterfaceAlias $TunName -AddressFamily IPv4 -ErrorAction SilentlyContinue)
if ($routes.Count -gt 0) { Ok "маршрутов через TUN: $($routes.Count)" } else { Warn 'через TUN нет ни одного маршрута' }

# --- 7. Адаптер хот-спота ---------------------------------------------------
$hsAddr = Get-NetIPAddress -IPAddress $HotspotIp -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
$hsAlias = $null
if ($hsAddr) {
    $hsAlias = $hsAddr.InterfaceAlias
    Ok "хот-спот: $hsAlias ($HotspotIp)"
} else {
    Warn "адреса $HotspotIp нет: хот-спот выключен. Включи его в Aegis TV и запусти этот файл ещё раз."
}

# --- 8. IP forwarding -------------------------------------------------------
if (-not $CheckOnly) {
    try { Set-NetIPInterface -InterfaceAlias $TunName -Forwarding Enabled -ErrorAction Stop; Ok 'IP forwarding на TUN включён' } catch { Warn "IP forwarding на TUN: $($_.Exception.Message)" }
    if ($hsAlias) {
        try { Set-NetIPInterface -InterfaceAlias $hsAlias -Forwarding Enabled -ErrorAction Stop; Ok 'IP forwarding на хот-споте включён' } catch { Warn "IP forwarding на хот-споте: $($_.Exception.Message)" }
    }
}

# --- 9. Главное: ICS должен раздавать ЧЕРЕЗ TUN -----------------------------
function Get-IcsState {
    $result = @()
    $mgr = New-Object -ComObject HNetCfg.HNetShare
    foreach ($conn in $mgr.EnumEveryConnection()) {
        $props = $mgr.NetConnectionProps($conn)
        $conf  = $mgr.INetSharingConfigurationForINetConnection($conn)
        $result += [pscustomobject]@{
            Name    = $props.Name
            Enabled = [bool]$conf.SharingEnabled
            Type    = [int]$conf.SharingConnectionType   # 0 = public (в интернет), 1 = private (клиенты)
        }
    }
    return $result
}

if ($hsAlias -and -not $CheckOnly) {
    try {
        Say 'перенастраиваю общий доступ к подключению (ICS)...'
        $mgr = New-Object -ComObject HNetCfg.HNetShare

        # проход 1: снять общий доступ со всех
        foreach ($conn in $mgr.EnumEveryConnection()) {
            $conf = $mgr.INetSharingConfigurationForINetConnection($conn)
            if ($conf.SharingEnabled) { $conf.DisableSharing() }
        }
        Start-Sleep -Milliseconds 500

        # проход 2: public = TUN, private = хот-спот
        foreach ($conn in $mgr.EnumEveryConnection()) {
            $props = $mgr.NetConnectionProps($conn)
            $conf  = $mgr.INetSharingConfigurationForINetConnection($conn)
            if ($props.Name -eq $TunName) { $conf.EnableSharing(0) }
            if ($props.Name -eq $hsAlias) { $conf.EnableSharing(1) }
        }
        Start-Sleep -Milliseconds 1500
    } catch {
        Fail "не удалось перенастроить ICS: $($_.Exception.Message)"
    }
}

$ics = @()
try { $ics = Get-IcsState } catch { Warn "ICS не читается: $($_.Exception.Message)" }
$icsPublic  = ($ics | Where-Object { $_.Enabled -and $_.Type -eq 0 } | Select-Object -First 1)
$icsPrivate = ($ics | Where-Object { $_.Enabled -and $_.Type -eq 1 } | Select-Object -First 1)

if ($icsPublic -and $icsPublic.Name -eq $TunName) {
    Ok "ICS: наружу через $($icsPublic.Name), клиентам через $($icsPrivate.Name)"
} elseif ($icsPublic) {
    Fail "ICS раздаёт наружу через '$($icsPublic.Name)' вместо '$TunName' — трафик телевизора идёт мимо VPN. Это и есть причина."
} else {
    Warn 'ICS не включён ни на одном адаптере'
}

# --- 10. Firewall -----------------------------------------------------------
if (-not $CheckOnly) {
    try {
        $ruleName = 'Aegis TV hotspot'
        Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow -Protocol Any `
                            -RemoteAddress '192.168.137.0/24' -Profile Any | Out-Null
        Ok 'правило firewall для 192.168.137.0/24 обновлено'
    } catch { Warn "firewall: $($_.Exception.Message)" }
}

# --- 11. DNS для туннеля ----------------------------------------------------
if (-not $CheckOnly) {
    try {
        Set-DnsClientServerAddress -InterfaceAlias $TunName -ServerAddresses 8.8.8.8, 8.8.4.4 -ErrorAction Stop
        Ok 'DNS TUN-адаптера -> 8.8.8.8/8.8.4.4 (идёт через туннель)'
    } catch { Warn "DNS TUN-адаптера: $($_.Exception.Message)" }
}

# --- 12. Проверки -----------------------------------------------------------
$probeIp = '142.250.0.1'
try {
    $nr = Find-NetRoute -RemoteIPAddress $probeIp -ErrorAction Stop | Select-Object -First 1
    if ($nr.InterfaceAlias -eq $TunName) { Ok "маршрут до $probeIp идёт через $TunName" }
    else { Fail "маршрут до $probeIp идёт через '$($nr.InterfaceAlias)' — Google пойдёт мимо VPN" }
} catch { Warn "проверка маршрута: $($_.Exception.Message)" }

if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
    $code = (& curl.exe -s -o NUL -w "%{http_code}" --max-time 25 --socks5-hostname "127.0.0.1:$SocksPort" "https://www.youtube.com/generate_204" 2>$null | Out-String).Trim()
    if ($code -eq '204') { Ok 'youtube.com через VPN отвечает 204' } else { Fail "youtube.com через VPN не ответил (код '$code')" }
}

$tvHits = 0
foreach ($logFile in @($outLog, $errLog)) {
    if (Test-Path -LiteralPath $logFile) {
        $tvHits += @(Select-String -LiteralPath $logFile -Pattern '192\.168\.137' -ErrorAction SilentlyContinue).Count
    }
}
if ($tvHits -gt 0) {
    Ok "в логе туннеля есть пакеты от хот-спота (совпадений: $tvHits) — трафик телевизора доходит до VPN"
} else {
    Warn 'в логе туннеля пока нет ни одного пакета от телевизора (192.168.137.x).'
    Warn 'Включи телевизор, открой YouTube и запусти этот файл с -CheckOnly — тогда увидим, доходит ли его трафик.'
}

# --- 13. Отчёт --------------------------------------------------------------
$reportPath = Join-Path $workDir 'Aegis-TV-Fix-report.txt'
$header = @(
    "Aegis TV fix report",
    "date: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
    "sing-box: $exePath",
    "version: $($versionText -replace '\s+', ' ')",
    "socks: $SocksPort",
    "tun: $TunName",
    "hotspot: $hsAlias",
    ""
)
($header + $report) | Out-File -LiteralPath $reportPath -Encoding UTF8
Say "отчёт: $reportPath"

Write-Host ''
if ($CheckOnly) { Write-Host 'Проверка завершена.' } else { Write-Host 'Готово. Переподключи телевизор к Wi-Fi и открой YouTube.' }
Read-Host 'Enter для выхода'
