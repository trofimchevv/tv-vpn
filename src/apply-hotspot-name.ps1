# Applies the SSID/password from settings.json to the Windows mobile hotspot
# WITHOUT starting or stopping the hotspot and WITHOUT touching the VPN.
$ErrorActionPreference = 'Stop'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$log = Join-Path $dir 'hotspot-config.log'
function L($m) { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" | Out-File $log -Append -Encoding UTF8 }

try {
    $settings = Get-Content (Join-Path $dir 'settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $ssid = [string]$settings.ssid
    $pass = [string]$settings.password
    if (-not $ssid -or -not $pass) { throw 'settings.json has no ssid/password' }

    Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction SilentlyContinue
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringAccessPointConfiguration, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null

    $asTaskAction = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction'
    })[0]

    function Wait-Action($action) {
        $t = $asTaskAction.Invoke($null, @($action))
        if (-not $t.Wait(20000)) { throw 'action timeout' }
    }

    $conn = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
    if (-not $conn) { throw 'no internet profile' }
    $tm = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($conn)
    L ('state before: ' + $tm.TetheringOperationalState)

    $cfg = New-Object Windows.Networking.NetworkOperators.NetworkOperatorTetheringAccessPointConfiguration
    $cfg.Ssid = $ssid
    $cfg.Passphrase = $pass
    Wait-Action ($tm.ConfigureAccessPointAsync($cfg))

    $cur = $tm.GetCurrentAccessPointConfiguration()
    L ('configured ssid=[' + $cur.Ssid + '] pass=[' + $cur.Passphrase + '] state=' + $tm.TetheringOperationalState)
    Write-Output ($cur.Ssid + '|' + $cur.Passphrase + '|' + $tm.TetheringOperationalState)
} catch {
    L ('ERROR: ' + $_.Exception.ToString())
    Write-Output ('ERROR: ' + $_.Exception.Message)
    exit 1
}
