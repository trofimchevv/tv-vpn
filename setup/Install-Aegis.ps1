<#
.SYNOPSIS
    Устанавливает Aegis VPN / Aegis TV из этого репозитория.

.DESCRIPTION
    Копирует src\* и assets\* в папку установки (по умолчанию %LOCALAPPDATA%\vpn),
    создаёт settings.json из шаблона (если его нет), добавляет ярлыки на рабочем
    столе и, по желанию, автозапуск службы при входе в систему.

    Права администратора для установки НЕ требуются. Повышение прав происходит
    только когда этого требуют сами скрипты (firewall, ICS, точка доступа).

.PARAMETER TargetDir
    Папка установки. По умолчанию %LOCALAPPDATA%\vpn.

.PARAMETER NoShortcuts
    Не создавать ярлыки на рабочем столе.

.PARAMETER NoAutostart
    Не прописывать автозапуск службы при входе в систему.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\setup\Install-Aegis.ps1

.EXAMPLE
    .\setup\Install-Aegis.ps1 -TargetDir 'D:\Apps\Aegis' -NoAutostart
#>
param(
    [string]$TargetDir = (Join-Path $env:LOCALAPPDATA 'vpn'),
    [switch]$NoShortcuts,
    [switch]$NoAutostart
)

$ErrorActionPreference = 'Stop'

$repoRoot  = Split-Path -Parent $PSScriptRoot
$srcDir    = Join-Path $repoRoot 'src'
$assetDir  = Join-Path $repoRoot 'assets'
$examples  = Join-Path $repoRoot 'examples'

foreach ($p in @($srcDir, $assetDir)) {
    if (-not (Test-Path -LiteralPath $p)) { throw "Не найдена папка: $p" }
}

Write-Host "Установка Aegis в: $TargetDir" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null

Copy-Item -Path (Join-Path $srcDir '*')   -Destination $TargetDir -Force
Copy-Item -Path (Join-Path $assetDir '*') -Destination $TargetDir -Force

# uninstall.ps1 должен лежать рядом со скриптами: он удаляет именно свою папку.
$uninstall = Join-Path $PSScriptRoot 'uninstall.ps1'
if (Test-Path -LiteralPath $uninstall) {
    Copy-Item -LiteralPath $uninstall -Destination (Join-Path $TargetDir 'uninstall.ps1') -Force
}
Write-Host '  файлы скопированы' -ForegroundColor Green

# --- settings.json: не перезаписываем пользовательские настройки ---
$settingsPath = Join-Path $TargetDir 'settings.json'
if (-not (Test-Path -LiteralPath $settingsPath)) {
    $example = Join-Path $examples 'settings.example.json'
    if (Test-Path -LiteralPath $example) {
        Copy-Item -LiteralPath $example -Destination $settingsPath -Force
        Write-Host '  создан settings.json — ОБЯЗАТЕЛЬНО поменяйте SSID и пароль!' -ForegroundColor Yellow
    }
}

# --- ярлыки ---
if (-not $NoShortcuts) {
    $ws      = New-Object -ComObject WScript.Shell
    $desktop = [Environment]::GetFolderPath('Desktop')
    $wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
    $ps      = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

    $tvLnk = Join-Path $desktop 'Aegis TV.lnk'
    $s = $ws.CreateShortcut($tvLnk)
    $s.TargetPath       = $wscript
    $s.Arguments        = '"' + (Join-Path $TargetDir 'Aegis TV.vbs') + '"'
    $s.WorkingDirectory = $TargetDir
    $s.IconLocation     = (Join-Path $TargetDir 'AegisTV.ico') + ',0'
    $s.Description      = 'Aegis TV — интернет для телевизора'
    $s.Save()
    Write-Host "  ярлык: $tvLnk" -ForegroundColor Green

    $vpnLnk = Join-Path $desktop 'Aegis VPN.lnk'
    $s = $ws.CreateShortcut($vpnLnk)
    $s.TargetPath       = $ps
    $s.Arguments        = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' +
                          (Join-Path $TargetDir 'VPNControl.ps1') + '"'
    $s.WorkingDirectory = $TargetDir
    $s.IconLocation     = (Join-Path $TargetDir 'AegisVPN.ico') + ',0'
    $s.Description      = 'Aegis VPN — защищённый доступ'
    $s.Save()
    Write-Host "  ярлык: $vpnLnk" -ForegroundColor Green
}

# --- автозапуск службы ---
if (-not $NoAutostart) {
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    New-Item -Path $runKey -Force | Out-Null
    $value = '"' + (Join-Path $env:WINDIR 'System32\wscript.exe') + '" "' +
             (Join-Path $TargetDir 'launch.vbs') + '"'
    Set-ItemProperty -Path $runKey -Name 'Aegis VPN' -Value $value
    Write-Host '  автозапуск включён (HKCU\...\Run\Aegis VPN)' -ForegroundColor Green
}

Write-Host ''
Write-Host 'Готово. Что дальше:' -ForegroundColor Cyan
Write-Host '  1. Положите sing-box-tv.exe в ' -NoNewline
Write-Host $TargetDir
Write-Host '  2. Отредактируйте ' -NoNewline
Write-Host $settingsPath
Write-Host '  3. Соберите config.json (src\build-config.ps1) из своих ссылок'
Write-Host '  4. Запустите ярлык «Aegis TV»'
