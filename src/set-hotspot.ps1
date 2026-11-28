$ErrorActionPreference = 'Stop'
$log = (Join-Path $env:LOCALAPPDATA 'vpn\hotspot-config.log')
function L($m) { "$(Get-Date -Format 'HH:mm:ss') $m" | Out-File $log -Append -Encoding UTF8 }
try {
    L 'start'
    Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction SilentlyContinue
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringAccessPointConfiguration, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null

    $asTaskAction = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction'
    })[0]
    $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
    })[0]

    function Wait-Action($action) {
        $t = $asTaskAction.Invoke($null, @($action))
        if (-not $t.Wait(20000)) { throw 'action timeout' }
    }
    function Wait-Operation($op, $type) {
        $asTask = $asTaskGeneric.MakeGenericMethod($type)
        $t = $asTask.Invoke($null, @($op))
        if (-not $t.Wait(30000)) { throw 'operation timeout' }
        return $t.Result
    }

    $conn = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
    if (-not $conn) { throw 'no internet profile' }
    L ('profile: ' + $conn.ProfileName)
    $tm = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($conn)
    L ('state before: ' + $tm.TetheringOperationalState)

    if ([string]$tm.TetheringOperationalState -eq 'On') {
        Wait-Action $tm.StopTetheringAsync()
        L 'stopped'
        Start-Sleep 2
    }

    $cfg = New-Object Windows.Networking.NetworkOperators.NetworkOperatorTetheringAccessPointConfiguration
    $cfg.Ssid = 'LG-VPN'
    $cfg.Passphrase = 'ChangeMe-1234'
    Wait-Action ($tm.ConfigureAccessPointAsync($cfg))
    $cur = $tm.GetCurrentAccessPointConfiguration()
    L ('configured ssid=' + $cur.Ssid + ' pass=' + $cur.Passphrase)

    $res = Wait-Operation ($tm.StartTetheringAsync()) ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
    L ('start result: ' + $res.Status + ' ' + $res.AdditionalErrorMessage)
    Start-Sleep 3

    $cur = $tm.GetCurrentAccessPointConfiguration()
    L ('state after: ' + $tm.TetheringOperationalState)
    L ('ssid now: ' + $cur.Ssid)
    L ('pass now: ' + $cur.Passphrase)
    L ('clients: ' + $tm.ClientCount)

    $a = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object IPAddress -eq '192.168.137.1' | Select-Object -First 1
    L ('alias: ' + $a.InterfaceAlias)
    L 'OK'
} catch {
    L ('ERROR: ' + $_.Exception.ToString())
}
