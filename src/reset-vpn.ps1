$ErrorActionPreference = 'SilentlyContinue'
$myPid = $PID
$log = (Join-Path $env:LOCALAPPDATA 'vpn\reset-vpn.log')

function L($m) { "$(Get-Date -Format 'HH:mm:ss') $m" | Out-File $log -Append -Encoding UTF8 }

L 'stopping automation processes'
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object {
    $_.ProcessId -ne $myPid -and $_.CommandLine -and
    ($_.CommandLine -match 'vpn-toggle|vpn-select-youtube|happ-connect|TV-VPN-GUI|TV-VPN\.ps1')
} | ForEach-Object {
    L ('kill powershell ' + $_.ProcessId)
    Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
}

Start-Sleep 2
foreach ($n in @('Happ', 'xray', 'sing-box')) {
    Get-Process $n -ErrorAction SilentlyContinue | ForEach-Object {
        L ('kill ' + $n + ' ' + $_.Id)
        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
    }
}

Start-Sleep 3
L 'done'
