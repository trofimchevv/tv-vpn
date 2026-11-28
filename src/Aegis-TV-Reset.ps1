#Requires -Version 5.1
<#
    Aegis TV - Reset (полный откат)
    -------------------------------
    Убирает всё, что наделал Aegis-TV-Fix.ps1, и возвращает систему в состояние
    "как было до него":
      * останавливает все sing-box-tv.exe и dnsproxy.exe (с путями);
      * ПЕРЕД остановкой печатает последние строки singbox-tun.err.log - там настоящая причина;
      * удаляет зависшие адаптеры AegisTvTun (включая скрытые остатки от упавших процессов);
      * возвращает конфиги tv-tun*.json из самой свежей папки aegis-backup-<дата>;
      * снимает общий доступ (ICS) с TUN-адаптера, если он был включён;
      * удаляет правило firewall "Aegis TV hotspot".

    Запускать от имени администратора.
#>
[CmdletBinding()]
param(
    [string]$TunName     = 'AegisTvTun',
    [string]$AppDir      = "$env:LOCALAPPDATA\vpn",
    [string]$TunExeDir   = (Join-Path $env:LOCALAPPDATA 'vpn'),
    [switch]$RemoveLogs
)

$ErrorActionPreference = 'Continue'

function Head([string]$m) { Write-Host ''; Write-Host ('=' * 66); Write-Host $m; Write-Host ('=' * 66) }
function Ok([string]$m)   { Write-Host "[ OK ] $m" -ForegroundColor Green }
function Warn([string]$m) { Write-Host "[WARN] $m" -ForegroundColor Yellow }
function No([string]$m)   { Write-Host "[ -- ] $m" -ForegroundColor Gray }

$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Warn 'Нужны права администратора. Закрой окно и запусти файл правой кнопкой -> "Запуск от имени администратора".'
    Read-Host 'Enter для выхода'
    exit 1
}

Head 'Aegis TV RESET - откат всех изменений'

# --- 1. Что сейчас запущено -------------------------------------------------
Head '1. Процессы'
$procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -match 'sing-box|dnsproxy' })
if ($procs.Count -eq 0) { No 'sing-box/dnsproxy не запущены' }
foreach ($p in $procs) { Write-Host ("  PID {0,-7} {1,-18} {2}" -f $p.ProcessId, $p.Name, $p.ExecutablePath) }

# --- 2. Настоящая причина (до того, как всё удалим) -------------------------
Head '2. Последние строки singbox-tun.err.log (это и есть причина)'
$errCandidates = @(
    (Join-Path $AppDir 'singbox-tun.err.log'),
    (Join-Path $TunExeDir 'singbox-tun.err.log'),
    (Join-Path $env:TEMP 'aegis-probe.err.log')
)
$found = $false
foreach ($f in $errCandidates) {
    if (Test-Path -LiteralPath $f) {
        $size = (Get-Item -LiteralPath $f).Length
        Write-Host ''
        Write-Host "--- $f ($size байт)"
        if ($size -eq 0) { Warn 'файл пустой' }
        else {
            $found = $true
            Get-Content -LiteralPath $f -Tail 15 | ForEach-Object { Write-Host "    $_" }
        }
    }
}
if (-not $found) { Warn 'ни одного непустого .err.log не найдено - значит sing-box не успел ничего сказать или его блокирует антивирус' }

# --- 3. Остановка процессов -------------------------------------------------
Head '3. Останавливаю sing-box / dnsproxy'
if ($procs.Count -eq 0) { No 'нечего останавливать' }
foreach ($p in $procs) {
    try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; Ok "остановлен PID $($p.ProcessId) ($($p.Name))" }
    catch { Warn "не удалось остановить PID $($p.ProcessId): $($_.Exception.Message)" }
}
Start-Sleep -Seconds 2

# --- 4. Зависшие адаптеры ---------------------------------------------------
Head "4. Удаляю оставшиеся адаптеры $TunName"
$left = @(Get-NetAdapter -Name $TunName -IncludeHidden -ErrorAction SilentlyContinue)
if ($left.Count -eq 0) { No 'адаптеров с таким именем нет' }
foreach ($a in $left) {
    try {
        Remove-NetAdapter -Name $a.Name -Confirm:$false -ErrorAction Stop
        Ok "удалён адаптер '$($a.Name)' (был: $($a.Status))"
    } catch { Warn "не удалось удалить '$($a.Name)': $($_.Exception.Message)" }
}

# --- 5. Возврат конфигов из бэкапа -----------------------------------------
Head '5. Возврат конфигов из aegis-backup-<дата>'
$backupDirs = @()
foreach ($dir in @($TunExeDir, $AppDir)) {
    if (Test-Path -LiteralPath $dir) {
        $backupDirs += Get-ChildItem -LiteralPath $dir -Directory -Filter 'aegis-backup-*' -ErrorAction SilentlyContinue
    }
}
if ($backupDirs.Count -eq 0) {
    Warn 'бэкапов aegis-backup-* нет: значит Aegis-TV-Fix.ps1 на этой машине не запускался.'
    Warn 'Конфиги он не менял. Если tv-tun.json ты заменял руками - положи туда tv-tun-rollback.json.'
} else {
    $newest = $backupDirs | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $target = Split-Path -Parent $newest.FullName
    Write-Host "  бэкап: $($newest.FullName)"
    $files = @(Get-ChildItem -LiteralPath $newest.FullName -Filter 'tv-tun*.json' -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) { Warn 'в бэкапе нет tv-tun*.json' }
    foreach ($f in $files) {
        try { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $target $f.Name) -Force; Ok "возвращён $($f.Name) в $target" }
        catch { Warn "не удалось вернуть $($f.Name): $($_.Exception.Message)" }
    }
}

# --- 6. Общий доступ (ICS) с TUN -------------------------------------------
Head '6. Снимаю общий доступ с TUN-адаптера'
try {
    $mgr  = New-Object -ComObject HNetCfg.HNetShare
    $done = $false
    foreach ($conn in $mgr.EnumEveryConnection()) {
        $props = $mgr.NetConnectionProps($conn)
        $conf  = $mgr.INetSharingConfigurationForINetConnection($conn)
        if ($conf.SharingEnabled) {
            $role = if ([int]$conf.SharingConnectionType -eq 0) { 'PUBLIC' } else { 'PRIVATE' }
            Write-Host "  сейчас: $role -> $($props.Name)"
            if ($props.Name -eq $TunName) {
                $conf.DisableSharing()
                Ok "общий доступ снят с $($props.Name)"
                $done = $true
            }
        }
    }
    if (-not $done) { No "на $TunName общего доступа нет" }
} catch { Warn "ICS: $($_.Exception.Message)" }

# --- 7. Firewall ------------------------------------------------------------
Head '7. Правило firewall'
$rule = Get-NetFirewallRule -DisplayName 'Aegis TV hotspot' -ErrorAction SilentlyContinue
if ($rule) {
    try { Remove-NetFirewallRule -DisplayName 'Aegis TV hotspot' -ErrorAction Stop; Ok 'правило "Aegis TV hotspot" удалено' }
    catch { Warn "не удалось удалить правило: $($_.Exception.Message)" }
} else { No 'правила "Aegis TV hotspot" нет' }

# --- 8. Логи ----------------------------------------------------------------
if ($RemoveLogs) {
    Head '8. Удаляю логи'
    foreach ($f in @('singbox-tun.log', 'singbox-tun.err.log')) {
        foreach ($dir in @($AppDir, $TunExeDir)) {
            $p = Join-Path $dir $f
            if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue; Ok "удалён $p" }
        }
    }
}

# --- 9. Итог ----------------------------------------------------------------
Head 'ГОТОВО'
Write-Host 'Что осталось сделать руками (Windows не даёт автоматизировать):'
Write-Host ''
Write-Host '  1) Win+R -> ncpa.cpl -> свойства сетевого адаптера -> вкладка "Доступ"'
Write-Host '     -> сними "Разрешить другим пользователям..." и нажми ОК,'
Write-Host '     затем включи обратно ТОЛЬКО для Wi-Fi, если хот-спот нужен.'
Write-Host ''
Write-Host '  2) Если менял DNS адаптера - верни автоматическое получение:'
Write-Host '     Get-NetAdapter | ForEach-Object { Set-DnsClientServerAddress -InterfaceIndex $_.ifIndex -ResetServerAddresses }'
Write-Host ''
Write-Host '  3) Проверь, что адаптер AegisTvTun больше не висит:'
Write-Host '     Get-NetAdapter -Name AegisTvTun -IncludeHidden'
Write-Host ''
Write-Host '  4) Дальше можно запускать обычный Aegis TV как до всех правок.'
Write-Host ''
Read-Host 'Enter для выхода'
