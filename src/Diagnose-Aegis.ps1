#Requires -Version 5.1
<#
    Aegis TV - Diagnose
    -------------------
    Собирает в один файл всё, что нужно, чтобы понять, почему не поднимается TUN.

    Запускать от имени администратора (правый клик -> Запустить от имени администратора).
    Результат: aegis-diagnose.txt рядом со скриптом. Пришли его целиком.

    Важно: sing-box пишет свой лог в stderr, поэтому singbox-tun.log всегда пустой,
    а настоящие ошибки - в singbox-tun.err.log. Скрипт проверяет оба.
#>
[CmdletBinding()]
param(
    [string]$SingBoxExe = '',
    [string[]]$SearchDirs = @("$env:LOCALAPPDATA\vpn", (Join-Path $env:LOCALAPPDATA 'vpn'), "$env:LOCALAPPDATA\vpn"),
    [string]$TunName = 'AegisTvTun'
)

$ErrorActionPreference = 'Continue'
$lines = New-Object System.Collections.Generic.List[string]

function W([string]$m = '') {
    Write-Host $m
    $lines.Add($m) | Out-Null
}
function Head([string]$m) {
    W ''
    W ('=' * 70)
    W $m
    W ('=' * 70)
}

$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isAdmin   = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

Head 'Aegis TV diagnose'
W "время:      $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
W "пользователь: $($identity.Name)"
W "админ:       $isAdmin"
if (-not $isAdmin) { W 'ВНИМАНИЕ: без прав администратора sing-box не сможет создать TUN.' }

# --- 1. Процессы ------------------------------------------------------------
Head '1. Процессы sing-box / dnsproxy'
$procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -match 'sing-box|dnsproxy|happ' })
if ($procs.Count -eq 0) {
    W 'ничего не запущено'
} else {
    foreach ($p in $procs) {
        W ("PID {0,-7} {1,-20} {2}" -f $p.ProcessId, $p.Name, $p.ExecutablePath)
        W ("        cmd: {0}" -f $p.CommandLine)
    }
}

# --- 2. Где лежит sing-box --------------------------------------------------
Head '2. Поиск sing-box-tv.exe'
$exe = $null
if ($SingBoxExe -and (Test-Path -LiteralPath $SingBoxExe)) {
    $exe = (Resolve-Path -LiteralPath $SingBoxExe).Path
} else {
    if ($procs) {
        $fromProc = $procs | Where-Object { $_.Name -like 'sing-box*' -and $_.ExecutablePath } |
                    Select-Object -First 1 -ExpandProperty ExecutablePath
        if ($fromProc -and (Test-Path -LiteralPath $fromProc)) { $exe = $fromProc }
    }
    if (-not $exe) {
        foreach ($dir in $SearchDirs) {
            if (-not (Test-Path -LiteralPath $dir)) { W "нет папки: $dir"; continue }
            $found = Get-ChildItem -LiteralPath $dir -Recurse -Filter 'sing-box*.exe' -ErrorAction SilentlyContinue |
                     Select-Object -First 1
            if ($found) { $exe = $found.FullName; break }
        }
    }
}
if (-not $exe) {
    W 'sing-box-tv.exe НЕ НАЙДЕН. Укажи путь: .\Diagnose-Aegis.ps1 -SingBoxExe "C:\path\sing-box-tv.exe"'
} else {
    W "найден: $exe"
    W "версия: $((& $exe version 2>&1 | Out-String).Trim() -replace '\s+', ' ')"
}

# --- 3. Конфиги и их проверка ----------------------------------------------
Head '3. Конфиги'
$cfgDirs = @()
if ($exe) { $cfgDirs += (Split-Path -Parent $exe) }
$cfgDirs += $SearchDirs
$cfgDirs = $cfgDirs | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique

$cfgFiles = @()
foreach ($dir in $cfgDirs) {
    foreach ($name in @('tv-tun-runtime.json', 'tv-tun.json')) {
        $f = Join-Path $dir $name
        if (Test-Path -LiteralPath $f) {
            $cfgFiles += Get-Item -LiteralPath $f
        }
    }
}
if ($cfgFiles.Count -eq 0) {
    W 'конфиги tv-tun*.json не найдены'
} else {
    foreach ($f in $cfgFiles) {
        W ("{0}  ({1} байт, изменён {2})" -f $f.FullName, $f.Length, $f.LastWriteTime)
    }
}

foreach ($f in $cfgFiles) {
    W ''
    W "--- проверка: $($f.FullName)"
    try {
        $parsed = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
        W 'JSON: разбирается'
        $ob = $parsed.outbounds | Where-Object { $_.tag -eq 'happ' } | Select-Object -First 1
        if ($ob) { W "outbound happ -> 127.0.0.1:$($ob.server_port)" }
        $tun = $parsed.inbounds | Where-Object { $_.type -eq 'tun' } | Select-Object -First 1
        if ($tun) { W "tun: name=$($tun.interface_name) mtu=$($tun.mtu) stack=$($tun.stack)" }
    } catch {
        W "JSON: ОШИБКА РАЗБОРА - $($_.Exception.Message)"
    }
    if ($exe) {
        $check = (& $exe check -c $f.FullName 2>&1 | Out-String).Trim()
        if ([string]::IsNullOrWhiteSpace($check)) { W 'sing-box check: OK' }
        else { W 'sing-box check:'; W $check }
    }
}

# --- 4. Логи ----------------------------------------------------------------
Head '4. Логи (последние 40 строк)'
foreach ($dir in $cfgDirs) {
    foreach ($name in @('singbox-tun.err.log', 'singbox-tun.log', 'TV-VPN.log')) {
        $f = Join-Path $dir $name
        if (Test-Path -LiteralPath $f) {
            $size = (Get-Item -LiteralPath $f).Length
            W ''
            W "--- $f ($size байт)"
            if ($size -eq 0) { W '(пусто)' }
            else { Get-Content -LiteralPath $f -Tail 40 | ForEach-Object { W "    $_" } }
        }
    }
}

# --- 5. Состояние TUN и сети -----------------------------------------------
Head '5. Сеть'
$tun = Get-NetAdapter -Name $TunName -ErrorAction SilentlyContinue
$tunHidden = Get-NetAdapter -Name $TunName -IncludeHidden -ErrorAction SilentlyContinue
W "адаптер $TunName : $(if ($tun) { "есть, статус $($tun.Status)" } else { 'НЕТ' })"
if (-not $tun -and $tunHidden) { W "  (скрытый: статус $($tunHidden.Status) - вероятно остался от упавшего процесса)" }

$hsAddr = Get-NetIPAddress -IPAddress '192.168.137.1' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
          Select-Object -First 1
W "хот-спот: $(if ($hsAddr) { "$($hsAddr.InterfaceAlias) (192.168.137.1)" } else { 'выключен' })"

W ''
W 'маршруты через TUN:'
$routes = @(Get-NetRoute -InterfaceAlias $TunName -AddressFamily IPv4 -ErrorAction SilentlyContinue)
if ($routes.Count -eq 0) { W '  нет' } else { W "  $($routes.Count) шт." }

# --- 6. ICS -----------------------------------------------------------------
Head '6. Общий доступ (ICS)'
try {
    $mgr = New-Object -ComObject HNetCfg.HNetShare
    $any = $false
    foreach ($conn in $mgr.EnumEveryConnection()) {
        $props = $mgr.NetConnectionProps($conn)
        $conf  = $mgr.INetSharingConfigurationForINetConnection($conn)
        if ($conf.SharingEnabled) {
            $any = $true
            $role = if ([int]$conf.SharingConnectionType -eq 0) { 'PUBLIC (наружу)' } else { 'PRIVATE (клиенты)' }
            W "$role -> $($props.Name)"
        }
    }
    if (-not $any) { W 'общий доступ не включён нигде' }
} catch {
    W "не удалось прочитать: $($_.Exception.Message)"
}

# --- 7. Ручной запуск sing-box с перехватом вывода --------------------------
Head '7. Ручной запуск sing-box (8 секунд, вывод целиком)'
if (-not $exe) {
    W 'пропускаю: sing-box не найден'
} elseif ($cfgFiles.Count -eq 0) {
    W 'пропускаю: конфиг не найден'
} else {
    W 'Останавливаю все уже запущенные sing-box...'
    Get-CimInstance Win32_Process -Filter "Name='sing-box-tv.exe' OR Name='sing-box.exe'" -ErrorAction SilentlyContinue |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2

    $cfg = ($cfgFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName
    W "конфиг: $cfg"
    $tmpOut = Join-Path $env:TEMP 'aegis-probe.out.log'
    $tmpErr = Join-Path $env:TEMP 'aegis-probe.err.log'
    Remove-Item -LiteralPath $tmpOut, $tmpErr -ErrorAction SilentlyContinue

    $proc = Start-Process -FilePath $exe -ArgumentList @('run', '-c', "`"$cfg`"") `
                          -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr `
                          -WindowStyle Hidden -PassThru
    Start-Sleep -Seconds 8

    $adapter = Get-NetAdapter -Name $TunName -ErrorAction SilentlyContinue
    W "процесс завершился: $($proc.HasExited)"
    if ($proc.HasExited) { W "код выхода: $($proc.ExitCode)" }
    W "адаптер $TunName через 8 секунд: $(if ($adapter) { 'ПОЯВИЛСЯ' } else { 'нет' })"

    foreach ($pair in @(@('stderr', $tmpErr), @('stdout', $tmpOut))) {
        W ''
        W "--- $($pair[0]):"
        if (Test-Path -LiteralPath $pair[1]) {
            $text = Get-Content -LiteralPath $pair[1] -Tail 40
            if ($text) { $text | ForEach-Object { W "    $_" } } else { W '    (пусто)' }
        } else { W '    (файла нет)' }
    }

    if (-not $proc.HasExited) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        W ''
        W 'процесс был жив, остановлен'
    }
}

# --- 8. Итог ----------------------------------------------------------------
$reportPath = Join-Path $PSScriptRoot 'aegis-diagnose.txt'
$lines | Out-File -LiteralPath $reportPath -Encoding UTF8
W ''
Head "Отчёт сохранён: $reportPath"
W 'Пришли этот файл целиком.'
Read-Host 'Enter для выхода'
