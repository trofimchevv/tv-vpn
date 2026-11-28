# Сторож Wi-Fi хот-спота.
# Пока существует файл-флаг, раз в 12 секунд проверяет, что хот-спот включён,
# и поднимает его обратно, если Windows его выключила.
param(
    [string]$Flag,
    [string]$Log
)

$ErrorActionPreference = 'SilentlyContinue'

function Write-KLog {
    param([string]$Message)
    try {
        $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -Path $Log -Value $line -Encoding UTF8
    } catch { }
}

function Get-HotspotAddress {
    return Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq '192.168.137.1' } |
        Select-Object -First 1
}

Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction SilentlyContinue
[Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null
[Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null

$asTaskAction = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction'
})[0]
$asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]

function Start-Tethering {
    $conn = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
    if (-not $conn) { throw 'нет интернет-подключения' }
    $tm = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($conn)
    if ([string]$tm.TetheringOperationalState -ne 'On') {
        $asTask = $asTaskGeneric.MakeGenericMethod([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
        $t = $asTask.Invoke($null, @($tm.StartTetheringAsync()))
        if (-not $t.Wait(30000)) { throw 'таймаут запуска' }
        $r = $t.Result
        Write-KLog ('restarted hotspot: ' + $r.Status + ' ' + $r.AdditionalErrorMessage)
    }
}

Write-KLog 'keeper started'

$failStreak = 0
while (Test-Path $Flag) {
    try {
        $addr = Get-HotspotAddress
        if (-not $addr) {
            $failStreak++
            # Windows бывает в середине переключения: перезапускаем только после
            # двух проверок подряд, чтобы не дёргать Wi-Fi зря.
            if ($failStreak -ge 2) {
                Write-KLog 'hotspot is off (2 checks in a row), restarting'
                Start-Tethering
                Start-Sleep 3
                $addr = Get-HotspotAddress
                if ($addr) {
                    Write-KLog ('hotspot back, adapter: ' + $addr.InterfaceAlias)
                    $failStreak = 0
                } else {
                    Write-KLog 'hotspot did not come back'
                }
                # если поднять не вышло — пауза, чтобы не устроить цикл рестартов
                Start-Sleep 20
            }
        } else {
            $failStreak = 0
        }
    } catch {
        Write-KLog ('error: ' + $_.Exception.Message)
        Start-Sleep 15
    }

    Start-Sleep 12
}

Write-KLog 'keeper stopped'
