param([switch]$Quiet)

$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot.TrimEnd('\')

# ---------- самоповышение ----------
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and $env:AEGIS_NO_ELEVATE -ne '1') {
  $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $PSCommandPath + '"'))
  if ($Quiet) { $argList += '-Quiet' }
  try { Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait; exit 0 } catch { exit 1 }
}

Add-Type -AssemblyName System.Windows.Forms

if (-not $Quiet) {
  $answer = [System.Windows.Forms.MessageBox]::Show(
    "Удалить Aegis VPN?" + [Environment]::NewLine + [Environment]::NewLine + $dir + [Environment]::NewLine + [Environment]::NewLine + 'Ярлыки и автозапуск будут удалены. Логи и настройки в этой папке тоже удалятся.',
    'Aegis VPN — удаление',
    [System.Windows.Forms.MessageBoxButtons]::YesNo,
    [System.Windows.Forms.MessageBoxIcon]::Question,
    [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
  if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { exit 0 }
}

function Get-RootProcesses([string]$root) {
  $root = $root.TrimEnd('\')
  $prefix = $root + '\'
  # Narrow the scan: reading .Path for every process can take 10+ seconds.
  $names = @('powershell', 'wscript', 'sing-box', 'dnsproxy', 'Happ', 'winws')
  $cmdById = @{}
  try {
    $filter = "Name='powershell.exe' OR Name='wscript.exe' OR Name='sing-box.exe' OR Name='dnsproxy.exe' OR Name='Happ.exe' OR Name='winws.exe'"
    foreach ($c in @(Get-CimInstance Win32_Process -Filter $filter -ErrorAction SilentlyContinue)) {
      $cmdById[[int]$c.ProcessId] = [string]$c.CommandLine
    }
  } catch { }
  $list = New-Object System.Collections.ArrayList
  $seen = @{}
  foreach ($p in @(Get-Process -Name $names -ErrorAction SilentlyContinue)) {
    if ($p.Id -eq $PID -or $seen.ContainsKey($p.Id)) { continue }
    $match = $false
    try {
      $pth = $p.Path
      if ($pth -and $pth.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $match = $true }
    } catch { }
    if (-not $match) {
      $cmd = $cmdById[$p.Id]
      if ($cmd -and $cmd.IndexOf($root, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $match = $true }
    }
    if ($match) { $seen[$p.Id] = $true; [void]$list.Add($p) }
  }
  return @($list)
}

foreach ($p in @(Get-RootProcesses $dir)) {
  try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
}
Start-Sleep -Milliseconds 900

$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
foreach ($name in @('Aegis VPN', 'Happ', 'VPN Watchdog Loop', 'AegisVPN')) {
  try { Remove-ItemProperty -Path $run -Name $name -ErrorAction SilentlyContinue } catch { }
}
foreach ($key in @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\AegisVPN',
    'HKCU:\Software\AegisVPN')) {
  try { Remove-Item -Path $key -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

$desktop = [Environment]::GetFolderPath('Desktop')
$programs = [Environment]::GetFolderPath('Programs')
foreach ($lnk in @(
    (Join-Path $desktop 'Aegis VPN.lnk'),
    (Join-Path $programs 'Aegis VPN.lnk'),
    (Join-Path $programs 'Aegis VPN\Aegis VPN.lnk'),
    (Join-Path $programs 'Aegis VPN\Удалить Aegis VPN.lnk'),
    (Join-Path $desktop 'Aegis TV.lnk'),
    (Join-Path $programs 'Aegis TV.lnk'))) {
  try { if (Test-Path -LiteralPath $lnk) { Remove-Item -LiteralPath $lnk -Force } } catch { }
}
try {
  $group = Join-Path $programs 'Aegis VPN'
  if ((Test-Path -LiteralPath $group) -and -not (Get-ChildItem -LiteralPath $group -Force -ErrorAction SilentlyContinue)) {
    Remove-Item -LiteralPath $group -Force -ErrorAction SilentlyContinue
  }
} catch { }

$looksLikeApp = (Test-Path -LiteralPath (Join-Path $dir 'VPNControl.ps1')) -or (Test-Path -LiteralPath (Join-Path $dir 'install-info.json'))

if (-not $Quiet) {
  [System.Windows.Forms.MessageBox]::Show('Aegis VPN удалён.' + [Environment]::NewLine + 'Папка программы будет очищена через несколько секунд.', 'Aegis VPN', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
}

if ($looksLikeApp -and $dir -and $dir -ne [IO.Path]::GetPathRoot($dir).TrimEnd('\')) {
  $cmd = 'ping 127.0.0.1 -n 8 >nul & rmdir /s /q "' + $dir + '"'
  try {
    Start-Process -FilePath 'cmd.exe' -ArgumentList @('/c', $cmd) -WorkingDirectory $env:TEMP -WindowStyle Hidden
  } catch {
    try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
  }
}
exit 0
