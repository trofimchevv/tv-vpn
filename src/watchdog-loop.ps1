$dir = (Join-Path $env:LOCALAPPDATA 'vpn')
$log = "$dir\watchdog.log"
while ($true) {
  try {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "$dir\watchdog.ps1"
  } catch {
    Add-Content $log "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') loop error: $($_.Exception.Message)"
  }
  Start-Sleep 60
}
