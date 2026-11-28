$ErrorActionPreference = 'SilentlyContinue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'happ-connect.log'
$happExe = if (Test-Path 'C:\Program Files\FlyFrogLLC\Happ\Happ.exe') { 'C:\Program Files\FlyFrogLLC\Happ\Happ.exe' } else { (Join-Path $env:LOCALAPPDATA 'Happ\Happ.exe') }
$stateFile = Join-Path $dir 'vpn-state.json'

function Log($m) {
  try { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" | Add-Content -Path $log -Encoding UTF8 } catch {}
}

function Test-UserCancelled {
  try {
    $j = Get-Content $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json
    return ($j.state -eq 'off' -and $j.reason -in @('user', 'stalled'))
  } catch { return $false }
}

function Exit-IfCancelled {
  if (-not (Test-UserCancelled)) { return }
  Log 'cancelled by user'
  exit 3
}

function Test-Port($port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try { $t = $c.ConnectAsync('127.0.0.1', $port); if ($t.Wait(1000) -and $c.Connected) { return $true } } catch {}
  finally { $c.Close() }
  return $false
}

function Test-Happ {
  try {
    $r = & curl.exe -s --socks5-hostname 127.0.0.1:10808 --connect-timeout 2 -m 6 -o NUL -w "%{http_code}" 'https://cp.cloudflare.com/generate_204'
    if ($r -eq '204') { return $true }
  } catch {}
  return $false
}

function Remove-OrphanXray {
  $l = Get-NetTCPConnection -LocalPort 10808 -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $l) { return }
  $keep = $l.OwningProcess
  Get-Process xray -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $keep } | ForEach-Object { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue }
}

# zapret (winws) и WARP — чужие процессы. Не убиваем их молча:
# сообщаем и выходим, чтобы пользователь сам решил (кнопка «Убрать конфликты»).
function Get-ConflictTools {
  $list = @()
  foreach ($name in @('winws')) {
    if (Get-Process -Name $name -ErrorAction SilentlyContinue) { $list += $name }
  }
  return $list
}

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class HappWin {
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h, int x, int y, int w, int ht, bool repaint);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, int d, IntPtr e);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
}
"@

# Диалог "Обнаружено конфликтующее ПО" перекрывает кнопку питания.
# Нажимаем "Выгрузить процессы" (или "Закрыть", если первой кнопки нет).
function Dismiss-ConflictDialog($win) {
  if (-not $win) { return }
  $dlgCond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::AutomationIdProperty,
    'SingleApplication.Main_QMLTYPE_23.ConflictScannerDialog')
  $dlg = $win.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $dlgCond)
  if (-not $dlg) {
    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    foreach ($e in $all) {
      if ($e.Current.AutomationId -like '*ConflictScannerDialog*') { $dlg = $e; break }
    }
  }
  if (-not $dlg) { return }

  $btnCond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Button)
  $btns = $dlg.FindAll([System.Windows.Automation.TreeScope]::Descendants, $btnCond)
  $target = $null
  foreach ($b in $btns) {
    if ($b.Current.Name -match '(?i)груз') { $target = $b; break }
  }
  if (-not $target) {
    foreach ($b in $btns) {
      if ($b.Current.Name -match '(?i)крыть') { $target = $b; break }
    }
  }
  if ($target) {
    try {
      $p = $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
      $p.Invoke()
      Log ('dismissed conflict dialog with: ' + $target.Current.Name)
      Start-Sleep 1
    } catch { Log ('dismiss conflict failed: ' + $_.Exception.Message) }
  }
}

function Click-Power {
  $proc = Get-Process Happ -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
  if (-not $proc) { return }
  $h = $proc.MainWindowHandle
  if ([HappWin]::IsIconic($h)) {
    [void][HappWin]::ShowWindow($h, 9)
    Start-Sleep -Milliseconds 300
  }

  # Приводим окно к предсказуемому размеру, чтобы координаты кнопки питания
  # всегда совпадали. 1020x680 — этот размер даёт центр питания на 0.751/0.343.
  [void][HappWin]::MoveWindow($h, 200, 120, 1020, 680, $true)
  Start-Sleep -Milliseconds 180
  $r = New-Object HappWin+RECT
  [void][HappWin]::GetWindowRect($h, [ref]$r)
  $w = $r.R - $r.L
  $ht = $r.B - $r.T

  $x = $r.L + [int]($w * 0.751)
  $y = $r.T + [int]($ht * 0.343)
  $fg = [HappWin]::GetForegroundWindow()
  $fgPid = 0
  [void][HappWin]::GetWindowThreadProcessId($fg, [ref]$fgPid)
  $pt = New-Object HappWin+POINT
  [void][HappWin]::GetCursorPos([ref]$pt)

  [void][HappWin]::AttachThreadInput([uint32]$PID, $fgPid, $true)
  [void][HappWin]::BringWindowToTop($h)
  [void][HappWin]::SetForegroundWindow($h)
  [void][HappWin]::AttachThreadInput([uint32]$PID, $fgPid, $false)
  Start-Sleep -Milliseconds 180
  [void][HappWin]::SetCursorPos($x, $y)
  Start-Sleep -Milliseconds 60
  [HappWin]::mouse_event(0x0002, 0, 0, 0, [IntPtr]::Zero)
  Start-Sleep -Milliseconds 55
  [HappWin]::mouse_event(0x0004, 0, 0, 0, [IntPtr]::Zero)
  Start-Sleep -Milliseconds 250
  [void][HappWin]::SetCursorPos($pt.X, $pt.Y)
  if ($fg -ne [IntPtr]::Zero) {
    [void][HappWin]::AttachThreadInput([uint32]$PID, $fgPid, $true)
    [void][HappWin]::SetForegroundWindow($fg)
    [void][HappWin]::AttachThreadInput([uint32]$PID, $fgPid, $false)
  }
  Log ('clicked power at ' + $x + ',' + $y)
}

if (Test-Happ) { Remove-OrphanXray; Log 'already connected'; 'already connected'; exit 0 }

$conflicts = @(Get-ConflictTools)
if ($conflicts.Count -gt 0) {
  Log ('conflicts present (' + ($conflicts -join ', ') + '), refusing to kill them')
  'conflict'
  exit 2
}

Exit-IfCancelled
if (Test-Port 10808) {
  # порт открыт, но интернет через него не ходит -> ядро зависло, перезапускаем
  Log 'port open but uplink dead, restarting Happ'
  Stop-Process -Name Happ,xray -Force -ErrorAction SilentlyContinue
  Start-Sleep 3
}

Exit-IfCancelled
$freshStart = $false
if (-not (Get-Process Happ -ErrorAction SilentlyContinue)) {
  Stop-Process -Name xray -Force -ErrorAction SilentlyContinue
  Start-Sleep 2
  if (-not (Test-Path $happExe)) { Log 'Happ.exe not found'; 'happ.exe not found'; exit 1 }
  Start-Process -FilePath $happExe -WindowStyle Minimized
  $freshStart = $true
}

$proc = $null
for ($i = 0; $i -lt 40; $i++) {
  Exit-IfCancelled
  $proc = Get-Process Happ -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
  if ($proc) { break }
  Start-Sleep 1
}
if (-not $proc) { Log 'happ window not found'; 'happ window not found'; exit 1 }

if ([HappWin]::IsIconic($proc.MainWindowHandle)) {
  [void][HappWin]::ShowWindow($proc.MainWindowHandle, 9)
  Start-Sleep -Milliseconds 300
}

# Даём Happ догрузить список серверов и убираем возможный конфликтный диалог.
if ($freshStart) { Start-Sleep 6 } else { Start-Sleep 2 }
Exit-IfCancelled
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$root = [System.Windows.Automation.AutomationElement]::RootElement
$cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $proc.Id)
$win = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $cond)
Dismiss-ConflictDialog $win
Start-Sleep -Milliseconds 400

for ($attempt = 1; $attempt -le 3; $attempt++) {
  Exit-IfCancelled
  if (Test-Happ) { Remove-OrphanXray; Log 'connected'; 'connected'; exit 0 }
  Click-Power
  for ($i = 0; $i -lt 24; $i++) {
    Start-Sleep -Milliseconds 700
    Exit-IfCancelled
    if (Test-Happ) { Remove-OrphanXray; Log 'connected'; 'connected'; exit 0 }
  }

  # повторная попытка: диалог мог появиться после первого клика
  $win = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $cond)
  Dismiss-ConflictDialog $win
  Start-Sleep 1
}
Log 'connect failed'
'connect failed'
exit 1
