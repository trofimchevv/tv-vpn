$ErrorActionPreference = 'Stop'
$dir = (Join-Path $env:LOCALAPPDATA 'vpn')
$out = "$dir\tasks-setup.log"
$user = "$env:USERDOMAIN\$env:USERNAME"
function Log($m) { Add-Content $out "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" }

# Пути к внешним бинарникам: сначала привычная раскладка, затем файл рядом со скриптами.
$sbExe = Join-Path $dir 'sing-box-1.14.3-windows-amd64\sing-box.exe'
if (-not (Test-Path -LiteralPath $sbExe)) {
  foreach ($c in @('sing-box.exe', 'sing-box-tv.exe')) {
    $p = Join-Path $dir $c
    if (Test-Path -LiteralPath $p) { $sbExe = $p; break }
  }
}
$dnsExe = Join-Path $dir 'dnsproxy\windows-amd64\dnsproxy.exe'

try {
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited

  $sbAction = New-ScheduledTaskAction -Execute $sbExe -Argument "run -c `"$dir\config.json`""
  $trg1 = New-ScheduledTaskTrigger -AtLogOn
  $trg1.Delay = 'PT15S'
  $set1 = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
  Register-ScheduledTask -TaskName 'VPN Proxy (sing-box)' -Action $sbAction -Trigger $trg1 -Principal $principal -Settings $set1 -Force | Out-Null
  Log 'sing-box task OK'

  if (Test-Path -LiteralPath $dnsExe) {
    $dnsAction = New-ScheduledTaskAction -Execute $dnsExe -Argument '--listen=0.0.0.0 --port=53 --upstream=https://cloudflare-dns.com/dns-query --upstream=https://dns.google/dns-query --fallback=9.9.9.9'
    $trg2 = New-ScheduledTaskTrigger -AtLogOn
    $trg2.Delay = 'PT5S'
    $set2 = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName 'DNS Proxy (dnsproxy)' -Action $dnsAction -Trigger $trg2 -Principal $principal -Settings $set2 -Force | Out-Null
    Log 'dnsproxy task OK'
  } else {
    Log 'dnsproxy.exe not found - DNS task skipped'
  }

  $wdAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$dir\watchdog.ps1`""
  $trg3 = New-ScheduledTaskTrigger -AtLogOn
  $trg3.Repetition = (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 2)).Repetition
  $set3 = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
  Register-ScheduledTask -TaskName 'VPN Watchdog' -Action $wdAction -Trigger $trg3 -Principal $principal -Settings $set3 -Force | Out-Null
  Log 'watchdog task OK'

  $happExe = 'C:\Program Files\FlyFrogLLC\Happ\Happ.exe'
  if (Test-Path -LiteralPath $happExe) {
    Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'Happ' -Value ('"' + $happExe + '"')
    Log 'Happ autostart OK'
  } else {
    Log 'Happ.exe not found - autostart not configured'
  }

  $ws = New-Object -ComObject WScript.Shell
  $lnk = $ws.CreateShortcut("$env:LOCALAPPDATA\vpn Панель.lnk")
  $lnk.TargetPath = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
  $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$dir\VPNControl.ps1`""
  $lnk.WorkingDirectory = $dir
  $lnk.IconLocation = 'C:\Windows\System32\shell32.dll,220'
  $lnk.Description = 'VPN панель: статус, проверка и настройка телевизора'
  $lnk.Save()
  Log 'shortcut OK'

  Log 'DONE'
} catch {
  Log "ERROR: $($_.Exception.Message)"
  exit 1
}
