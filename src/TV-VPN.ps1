# Aegis VPN -> LG TV via Wi-Fi hotspot
# Один файл-помощник: поднимает хот-спот, проверяет VPN и включает прозрачный шлюз.
# Запускать через TV-VPN.bat (двойной клик). Для включения/выключения нужны права администратора.

[CmdletBinding()]
param(
    [ValidateSet('On', 'Off', 'OffAll', 'Status')]
    [string]$Action,
    [switch]$Auto,
    [string]$RequestedAt,
    [switch]$KeepVpn
)

$ErrorActionPreference = 'Stop'

$Dir             = Split-Path -Parent $MyInvocation.MyCommand.Path
$LogFile         = Join-Path $Dir 'TV-VPN.log'
$TunName         = 'AegisTvTun'
$OldTunName      = 'HappGwTun'
$TunIp           = '10.210.0.1'
$HotspotIp       = '192.168.137.1'
$HotspotCidr     = '192.168.137.0/24'

# Настройки хранятся отдельно, чтобы их можно было менять без правки скрипта.
$SettingsFile    = Join-Path $Dir 'settings.json'
$script:Settings = [ordered]@{
    profileName = 'Aegis TV'
    ssid        = 'Aegis TV'
    password    = 'ChangeMe-1234'
}
if (Test-Path $SettingsFile) {
    try {
        $j = Get-Content $SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($j.profileName) { $script:Settings.profileName = [string]$j.profileName }
        if ($j.ssid)        { $script:Settings.ssid        = [string]$j.ssid }
        if ($j.password)    { $script:Settings.password    = [string]$j.password }
    } catch { }
}
$HotspotSsid     = $script:Settings.ssid
$HotspotPass     = $script:Settings.password
$ProfileName     = $script:Settings.profileName
$KeeperScript    = Join-Path $Dir 'hotspot-keeper.ps1'
$KeeperFlag      = Join-Path $Dir 'hotspot-keeper.on'
$KeeperLog       = Join-Path $Dir 'hotspot-keeper.log'
$SingBox         = (Join-Path $env:LOCALAPPDATA 'vpn\sing-box-tv.exe')
$TunConfigSrc    = Join-Path $Dir 'tv-tun.json'
$TunConfigRun    = Join-Path $Dir 'tv-tun-runtime.json'
$SingBoxLog      = Join-Path $Dir 'singbox-tun.log'
$SingBoxErrLog   = Join-Path $Dir 'singbox-tun.err.log'
$DnsProxy        = Join-Path $env:LOCALAPPDATA 'vpn\dnsproxy\windows-amd64\dnsproxy.exe'
$VpnToggle       = Join-Path $env:LOCALAPPDATA 'vpn\vpn-toggle.ps1'
$HappCandidates  = @((Join-Path $env:LOCALAPPDATA 'Happ\Happ.exe'), 'C:\Program Files\FlyFrogLLC\Happ\Happ.exe')
$FirewallName    = 'Aegis TV hotspot (all)'
$GithubTestIp    = '142.250.72.14'
$VpnStateFile    = Join-Path $env:LOCALAPPDATA 'vpn\vpn-state.json'
# Момент явного запроса "включить" (его передаёт GUI/консоль). Если
# пользователь выключит VPN позже, запрос считается отменённым.
$script:EngineStartedAt = [DateTimeOffset]::Now
if ($RequestedAt) {
    try { $script:EngineStartedAt = [DateTimeOffset]::Parse($RequestedAt) } catch { }
}

# Google / YouTube IPv4 ranges. Через VPN пойдёт трафик к этим адресам.
$Targets = @(
    '8.8.8.8/32',
    '8.8.4.4/32',
    '64.18.0.0/20',
    '64.233.160.0/19',
    '66.102.0.0/20',
    '66.249.64.0/19',
    '72.14.192.0/18',
    '74.125.0.0/16',
    '108.177.0.0/17',
    '142.250.0.0/15',
    '172.217.0.0/16',
    '172.253.0.0/16',
    '173.194.0.0/16',
    '207.223.160.0/20',
    '208.117.224.0/19',
    '209.85.128.0/17',
    '216.58.192.0/19',
    '216.239.32.0/19'
)

# ---------- вспомогательные функции ----------

function Write-Log {
    param([string]$Message)
    try {
        $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch { }
}

function Write-Step {
    param([string]$Message)
    Write-Host $Message -ForegroundColor Cyan
    Write-Log $Message
}

# ---------- защита от одновременных запусков ----------
# Не даёт двум экземплярам (GUI + консоль) одновременно дёргать хот-спот и Happ.
$script:ActionMutex = $null

function Enter-ActionLock {
    param([string]$Name, [int]$TimeoutSec = 30)
    if ($Name -eq 'Status') { return $true }
    try {
        $script:ActionMutex = New-Object System.Threading.Mutex($false, 'Local\AegisTvVpnAction')
        try {
            if ($script:ActionMutex.WaitOne([TimeSpan]::FromSeconds($TimeoutSec))) { return $true }
        } catch [System.Threading.AbandonedMutexException] {
            return $true
        }
    } catch {
        Write-Log ('mutex error: ' + $_.Exception.Message)
        return $true
    }
    return $false
}

function Exit-ActionLock {
    if ($script:ActionMutex) {
        try { [void]$script:ActionMutex.ReleaseMutex() } catch { }
        try { $script:ActionMutex.Dispose() } catch { }
        $script:ActionMutex = $null
    }
}

# zapret (winws) и Cloudflare WARP — чужие процессы. Молча убивать их
# нельзя: сообщаем о конфликте, решение принимает пользователь.
function Stop-ConflictTools {
    $names = @()
    # Cloudflare WARP больше не считаем конфликтом: он работает в режиме
    # WarpProxy и не перехватывает трафик. Его остановка ломала интернет.
    foreach ($name in @('winws')) {
        if (Get-Process -Name $name -ErrorAction SilentlyContinue) { $names += $name }
    }
    if ($names.Count -gt 0) {
        throw ('Найдены конфликтующие программы: ' + ($names -join ', ') +
            '. Закройте их вручную или через кнопку «Убрать конфликты» в Aegis TV.')
    }
}

# Синхронизируем состояние с общим watchdog: пока шлюз включён, state должен
# быть 'on', иначе старый сторож может погасить Happ и sing-box.
# reason='user' — это явное "выключить" от пользователя. Такой state нельзя
# перезаписывать автоматическим включением/лечением.
# Общий с vpn-toggle/VPNControl мьютекс: проверка и запись состояния
# должны быть атомарными, иначе "выключить" проигрывает гонку включению.
function Invoke-VpnStateLock {
    param([scriptblock]$Body)
    $m = $null
    try {
        $m = New-Object System.Threading.Mutex($false, 'Local\aegis-vpn-state')
        try { [void]$m.WaitOne([TimeSpan]::FromSeconds(5)) } catch [System.Threading.AbandonedMutexException] { }
        return (& $Body)
    } finally {
        if ($m) {
            try { [void]$m.ReleaseMutex() } catch { }
            try { $m.Dispose() } catch { }
        }
    }
}

function Write-VpnIntentRaw {
    param([string]$State, [string]$Reason)
    try {
        $o = [ordered]@{ state = $State; updated = (Get-Date).ToString('o') }
        if ($Reason) { $o['reason'] = $Reason }
        $o | ConvertTo-Json -Compress | Set-Content $VpnStateFile -Encoding UTF8
    } catch { }
}

function Set-VpnIntent {
    param([string]$State, [string]$Reason)
    Invoke-VpnStateLock { Write-VpnIntentRaw -State $State -Reason $Reason } | Out-Null
}

function Get-VpnIntent {
    try { return Get-Content $VpnStateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
}

function Get-IntentUpdatedAt {
    param($Intent)
    try { return [DateTimeOffset]::Parse([string]$Intent.updated) } catch { return [DateTimeOffset]::MinValue }
}

function Test-VpnUserOff {
    $j = Get-VpnIntent
    # user = явно выключил, stalled = watchdog принудительно погасил зависшее
    # подключение. В обоих случаях автоматически включать дальше нельзя.
    return ($j -and $j.state -eq 'off' -and $j.reason -in @('user', 'stalled'))
}

function Test-VpnOffAfterStart {
    # Выключение, случившееся уже после запуска движка, отменяет этот запуск.
    $j = Get-VpnIntent
    return ($j -and $j.state -eq 'off' -and $j.reason -in @('user', 'stalled') -and
        (Get-IntentUpdatedAt $j) -gt $script:EngineStartedAt)
}

function Set-VpnConnectingIfAllowed {
    # Атомарно: если off/user появился после клика "включить", не
    # перезаписываем его на connecting.
    $r = Invoke-VpnStateLock {
        if (Test-VpnOffAfterStart) { return 'cancelled' }
        Write-VpnIntentRaw -State 'connecting' -Reason 'engine'
        return 'ok'
    }
    return ($r -eq 'ok')
}

function Set-VpnState {
    param([string]$State)
    # Если пользователь только что выключил VPN, не возвращаем state в 'on'.
    $r = Invoke-VpnStateLock {
        if ($State -eq 'on' -and (Test-VpnUserOff)) { return 'cancelled' }
        Write-VpnIntentRaw -State $State
        return 'ok'
    }
    if ($r -eq 'cancelled') {
        Write-Log 'not setting state on: user turned VPN off'
        throw 'AEGIS_CANCELLED'
    }
}

function Assert-NotCancelled {
    if (Test-VpnUserOff) { throw 'AEGIS_CANCELLED' }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-BestRouteInfo {
    param([string]$IP)

    $ipBytes = [System.Net.IPAddress]::Parse($IP).GetAddressBytes()
    $ifMetrics = @{}
    Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object {
        $ifMetrics[[int]$_.ifIndex] = [int]$_.InterfaceMetric
    }

    $candidates = @()
    foreach ($r in Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue) {
        if ($r.DestinationPrefix -eq '0.0.0.0/0') { continue }
        $parts = $r.DestinationPrefix -split '/'
        if ($parts.Count -ne 2) { continue }
        $len = 0
        if (-not [int]::TryParse($parts[1], [ref]$len)) { continue }

        $netBytes = [System.Net.IPAddress]::Parse($parts[0]).GetAddressBytes()
        $match = $true
        for ($i = 0; $i -lt 4; $i++) {
            $bits = [Math]::Min(8, [Math]::Max(0, $len - ($i * 8)))
            if ($bits -eq 0) { break }
            $mask = if ($bits -eq 8) { 255 } else { [int](256 - [Math]::Pow(2, 8 - $bits)) }
            if (($ipBytes[$i] -band $mask) -ne ($netBytes[$i] -band $mask)) {
                $match = $false
                break
            }
        }
        if (-not $match) { continue }

        $ifMetric = if ($ifMetrics.ContainsKey([int]$r.ifIndex)) { $ifMetrics[[int]$r.ifIndex] } else { 9999 }
        $candidates += [pscustomobject]@{
            InterfaceAlias    = $r.InterfaceAlias
            DestinationPrefix = $r.DestinationPrefix
            NextHop           = $r.NextHop
            PrefixLength      = $len
            RouteMetric       = [int]$r.RouteMetric
            InterfaceMetric   = $ifMetric
            EffectiveMetric   = ([int]$r.RouteMetric + $ifMetric)
        }
    }

    if (-not $candidates) { return $null }
    $maxLen = ($candidates | Measure-Object PrefixLength -Maximum).Maximum
    return ($candidates |
        Where-Object { $_.PrefixLength -eq $maxLen } |
        Sort-Object EffectiveMetric |
        Select-Object -First 1)
}

function Get-TetheringManager {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction SilentlyContinue
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null
    [Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime] | Out-Null
    # Prefer TUN profile so hotspot shares VPN, not Ethernet directly
    $tunAd = Get-NetAdapter -Name $TunName -ErrorAction SilentlyContinue
    if ($tunAd) {
        $profiles = [Windows.Networking.Connectivity.NetworkInformation]::GetConnectionProfiles()
        foreach ($p in $profiles) {
            if ($p.NetworkAdapter.NetworkAdapterId -eq $tunAd.InterfaceGuid) {
                return [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($p)
            }
        }
    }
    $conn = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
    if (-not $conn) { throw 'Нет активного интернет-подключения (Ethernet/Wi-Fi).' }
    return [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($conn)
}

function Get-HotspotAlias {
    $a = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq $HotspotIp } |
        Select-Object -First 1
    if ($a) { return $a.InterfaceAlias }
    return $null
}

function Get-HotspotInfo {
    try {
        $tm = Get-TetheringManager
        $cfg = $tm.GetCurrentAccessPointConfiguration()
        return [pscustomobject]@{
            State      = [string]$tm.TetheringOperationalState
            Clients    = [int]$tm.ClientCount
            Ssid       = [string]$cfg.Ssid
            Passphrase = [string]$cfg.Passphrase
            Alias      = (Get-HotspotAlias)
        }
    } catch {
        return [pscustomobject]@{
            State      = 'Unknown'
            Clients    = 0
            Ssid       = ''
            Passphrase = ''
            Alias      = (Get-HotspotAlias)
        }
    }
}

function Initialize-TetheringApi {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction SilentlyContinue
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringAccessPointConfiguration, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null

    if (-not $script:AsTaskAction) {
        $script:AsTaskAction = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction'
        })[0]
    }
    if (-not $script:AsTaskGeneric) {
        $script:AsTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        })[0]
    }
}

function Wait-TetherAction {
    param($Action)
    $t = $script:AsTaskAction.Invoke($null, @($Action))
    if (-not $t.Wait(20000)) { throw 'Таймаут операции с хот-спотом.' }
}

function Wait-TetherOperation {
    param($Operation, [Type]$ResultType)
    $asTask = $script:AsTaskGeneric.MakeGenericMethod($ResultType)
    $t = $asTask.Invoke($null, @($Operation))
    if (-not $t.Wait(30000)) { throw 'Таймаут запуска хот-спота.' }
    return $t.Result
}

function Set-HotspotConfiguration {
    param($Manager, [string]$Ssid, [string]$Passphrase)
    $cfg = New-Object Windows.Networking.NetworkOperators.NetworkOperatorTetheringAccessPointConfiguration
    $cfg.Ssid = $Ssid
    $cfg.Passphrase = $Passphrase
    Wait-TetherAction ($Manager.ConfigureAccessPointAsync($cfg))
}

function Get-TetheringManagerReady {
    param([int]$TimeoutSeconds = 20)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $last = ''
    do {
        try {
            return (Get-TetheringManager)
        } catch {
            $last = $_.Exception.Message
            Start-Sleep -Milliseconds 1200
        }
    } while ((Get-Date) -lt $deadline)
    throw ('Служба общего доступа ещё не готова: ' + $last)
}

function Start-Hotspot {
    $alias = Get-HotspotAlias
    $lastError = ''

    # После холодной загрузки Windows сетевой профиль появляется не сразу.
    # Поэтому несколько раз пробуем поднять раздачу, а не падаем с первой ошибки.
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            Initialize-TetheringApi
            $tm = Get-TetheringManagerReady -TimeoutSeconds 18
            $state = [string]$tm.TetheringOperationalState
            $cfg = $tm.GetCurrentAccessPointConfiguration()
            $same = ($cfg.Ssid -eq $HotspotSsid) -and ($cfg.Passphrase -eq $HotspotPass)

            if ($state -eq 'On' -and $same -and $alias) {
                return $alias
            }

            if ($state -eq 'On') {
                Write-Step 'Обновляю настройки Wi-Fi хот-спота...'
                Wait-TetherAction ($tm.StopTetheringAsync())
                Start-Sleep 2
            } else {
                Write-Step 'Wi-Fi хот-спот выключен, включаю...'
            }

            Set-HotspotConfiguration -Manager $tm -Ssid $HotspotSsid -Passphrase $HotspotPass
            $res = Wait-TetherOperation ($tm.StartTetheringAsync()) ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
            Write-Log ('hotspot start (attempt ' + $attempt + '): ' + $res.Status + ' ' + $res.AdditionalErrorMessage)
            $lastError = ''
        } catch {
            $lastError = $_.Exception.Message
            Write-Log ('hotspot start/config error (attempt ' + $attempt + '): ' + $lastError)
            try {
                $tm = Get-TetheringManager
                if ([string]$tm.TetheringOperationalState -ne 'On') {
                    [void]$tm.StartTetheringAsync()
                }
            } catch { }
        }

        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Milliseconds 500
            $alias = Get-HotspotAlias
            if ($alias) { break }
        }

        if ($alias) {
            $info = Get-HotspotInfo
            if ($info.State -ne 'Off') {
                Write-Step ('Хот-спот включён, сеть: ' + $HotspotSsid + ', адаптер: ' + $alias)
                return $alias
            }
        }

        if ($attempt -lt 4) {
            Write-Step 'Раздача ещё не поднялась, повторяю...'
            Start-Sleep -Seconds 3
        }
    }

    throw ('Раздача не поднялась' + $(if ($lastError) { ': ' + $lastError } else { '. Включи вручную: Параметры -> Сеть и Интернет -> Мобильный хот-спот.' }))
}

function Test-VpnPort {
    param([int]$Port)

    $listen = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if (-not $listen) { return $false }

    try {
        $code = & curl.exe -s --socks5-hostname ("127.0.0.1:" + $Port) --connect-timeout 3 -m 8 -o NUL -w '%{http_code}' 'https://cp.cloudflare.com/generate_204' 2>$null
        return (("$code").Trim() -eq '204')
    } catch {
        return $false
    }
}

function Get-WorkingVpnPort {
    foreach ($p in @(10808, 1080)) {
        if (Test-VpnPort -Port $p) { return $p }
    }
    return 0
}

# проверка ЖИВОСТИ сервера: порт может быть открыт, но узел протух —
# тогда ТВ ловит ошибку 100/-7. Реальный запрос на YouTube через SOCKS.
function Test-VpnLive {
    param([int]$Port)
    try {
        $code = & curl.exe -s -o NUL -w '%{http_code}' --max-time 8 --socks5-hostname ('127.0.0.1:' + $Port) https://www.youtube.com/generate_204 2>$null
        return ($code -eq '204' -or $code -eq '200')
    } catch { return $false }
}

function Invoke-ServerSelector {
    $selector = Join-Path $env:LOCALAPPDATA 'vpn\vpn-select-youtube.ps1'
    if (Test-Path $selector) {
        Assert-NotCancelled
        Write-Step 'Ищу живой сервер (мёртвые узлы пропускаю)...'
        try {
            $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                '-File', ('"' + $selector + '"'), '-Force'
            ) -WindowStyle Hidden -PassThru
            # Не ждём селектор слепо: если пользователь выключил VPN,
            # убиваем его вместе с дочерними процессами и выходим.
            while (-not $p.HasExited) {
                if (Test-VpnUserOff) {
                    Write-Log 'selector cancelled by user'
                    try { & taskkill.exe /PID $p.Id /T /F 2>$null | Out-Null } catch { }
                    return $false
                }
                Start-Sleep -Milliseconds 500
            }
            Write-Log ('selector exit code: ' + $p.ExitCode)
            return $true
        } catch {
            Write-Log ('selector error: ' + $_.Exception.Message)
        }
    }
    return $false
}

function Ensure-Vpn {
    $port = Get-WorkingVpnPort
    if ($port) {
        if (Test-VpnLive $port) {
            Write-Step ('VPN уже подключён и жив, SOCKS-порт: ' + $port)
            Set-VpnState 'on'
            return $port
        }
        # порт открыт, но сервер мёртв — переключаемся на живой узел
        Write-Step 'SOCKS-порт открыт, но сервер не отвечает — переключаю на живой...'
        if (Invoke-ServerSelector) {
            for ($i = 0; $i -lt 20; $i++) {
                Start-Sleep 2
                Assert-NotCancelled
                $port = Get-WorkingVpnPort
                if ($port -and (Test-VpnLive $port)) {
                    Write-Step ('Переключился на живой сервер, SOCKS-порт: ' + $port)
                    Set-VpnState 'on'
                    return $port
                }
            }
            Write-Log 'selector switched node but still dead, continue cascade'
        }
        Assert-NotCancelled
        Write-Log 'server dead and selector failed, treat VPN as disconnected'
    }

    # Конфликтующие программы (zapret/winws, Cloudflare WARP) — чужие процессы
    # пользователя. Никогда не убиваем их молча: сообщаем и выходим, а окно
    # Aegis TV само предложит убрать конфликты с подтверждением.
    $conflicts = @()
    foreach ($name in @('winws')) {
        if (Get-Process -Name $name -ErrorAction SilentlyContinue) { $conflicts += $name }
    }
    if ($conflicts.Count -gt 0) {
        throw ('VPN выключен, но включению мешают: ' + ($conflicts -join ', ') + '. Закройте их или нажмите «Убрать конфликты» в Aegis TV.')
    }

    Assert-NotCancelled

    # Если VPN выключен — включаем его тем же механизмом, что и Aegis VPN,
    # чтобы пользователю не нужно было ничего нажимать вручную.
    if (Test-Path $VpnToggle) {
        Write-Step 'VPN выключен, включаю автоматически (Aegis)...'
        $req = if ($script:GatewayRequestedAt) { $script:GatewayRequestedAt.ToString('o') } else { [DateTimeOffset]::Now.ToString('o') }
        try {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $VpnToggle -Action on -RequestedAt $req | Out-Null
        } catch {
            Write-Log ('vpn-toggle error: ' + $_.Exception.Message)
        }
        # Если пользователь нажал "выключить", пока шло подключение, —
        # никаких селекторов и повторных запусков Happ.
        Assert-NotCancelled

        for ($i = 0; $i -lt 45; $i++) {
            Start-Sleep 2
            Assert-NotCancelled
            $port = Get-WorkingVpnPort
            if ($port) {
                Write-Step ('VPN подключён, SOCKS-порт: ' + $port)
                Set-VpnState 'on'
                return $port
            }
        }
        Write-Log 'vpn-toggle did not bring VPN up, fallback to manual wait'
    }

    Assert-NotCancelled

    # Автоматически выбираем живой сервер (n/a и мёртвые узлы пропускаем).
    if (Invoke-ServerSelector) {
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep 2
            Assert-NotCancelled
            $port = Get-WorkingVpnPort
            if ($port -and (Test-VpnLive $port)) {
                Write-Step ('VPN подключён, SOCKS-порт: ' + $port)
                Set-VpnState 'on'
                return $port
            }
        }
        Write-Log 'selector did not bring VPN up, fallback to manual wait'
    }

    Assert-NotCancelled

    $happ = $null
    foreach ($c in $HappCandidates) {
        if (Test-Path $c) { $happ = $c; break }
    }

    if (-not (Get-Process Happ -ErrorAction SilentlyContinue) -and $happ) {
        Write-Step 'Запускаю Happ...'
        Start-Process -FilePath $happ -WorkingDirectory (Split-Path $happ) -WindowStyle Minimized | Out-Null
        Start-Sleep 4
    }

    Write-Host ''
    Write-Host '  ВАЖНО: в окне Happ (или Aegis VPN) выбери рабочий сервер' -ForegroundColor Yellow
    Write-Host '  и нажми "Подключить". Я жду до 3 минут.' -ForegroundColor Yellow
    Write-Host ''

    for ($i = 0; $i -lt 90; $i++) {
        Start-Sleep 2
        Assert-NotCancelled
        $port = Get-WorkingVpnPort
        if ($port) {
            Write-Step ('VPN подключён, SOCKS-порт: ' + $port)
            return $port
        }
        if (($i + 1) % 15 -eq 0) {
            Write-Host ('  ... жду ещё, прошло ' + ([int](($i + 1) * 2)) + ' сек')
        }
    }

    throw 'VPN не подключился. Открой Happ/Aegis VPN, подключись и запусти TV-VPN.bat снова.'
}

function Ensure-DnsProxy {
    $dns = Get-NetTCPConnection -LocalPort 53 -State Listen -ErrorAction SilentlyContinue
    if ($dns) { return }

    if (Test-Path $DnsProxy) {
        Write-Step 'Запускаю dnsproxy...'
        Start-Process -FilePath $DnsProxy -ArgumentList @(
            '--listen=0.0.0.0',
            '--port=53',
            '--upstream=https://dns.google/dns-query',
            '--upstream=https://cloudflare-dns.com/dns-query',
            '--fallback=9.9.9.9'
        ) -WindowStyle Hidden | Out-Null
        Start-Sleep 2
    }
}

# Команды NetAdapter/WMI иногда зависают навсегда, если USB Wi-Fi адаптер
# отвалился или переподключается. Поэтому каждый такой вызов идёт с таймаутом,
# чтобы вся операция «выключить/включить» не залипала.
function Invoke-WithTimeout {
    param([string]$Code, [int]$TimeoutSec = 10, [string]$Label = '')
    $ps = [powershell]::Create()
    try {
        $null = $ps.AddScript($Code)
        $h = $ps.BeginInvoke()
        if (-not $h.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds($TimeoutSec))) {
            try { $ps.Stop() } catch { }
            Write-Log ('timeout: ' + $Label)
            return $false
        }
        $null = $ps.EndInvoke($h)
        $err = $ps.Streams.Error | Select-Object -First 1
        if ($err) {
            Write-Log ('skip ' + $Label + ': ' + $err.Exception.Message)
            return $false
        }
        return $true
    } catch {
        Write-Log ('skip ' + $Label + ': ' + $_.Exception.Message)
        return $false
    } finally {
        try { $ps.Dispose() } catch { }
    }
}

function Disable-AdapterPowerSave {
    foreach ($name in @('Wi-Fi')) {
        $ad = Get-NetAdapter -Name $name -ErrorAction SilentlyContinue
        if (-not $ad) { continue }
        $psCode = 'Set-NetAdapterPowerManagement -Name ' + "'" + $name + "'" + ' -DeviceSleepOnDisconnect Disabled -SelectiveSuspend Disabled -ErrorAction Stop'
        if (Invoke-WithTimeout $psCode 12 ('power save ' + $name)) {
            Write-Log ('power save disabled: ' + $name)
        }

        # "Разрешить отключение этого устройства для экономии энергии" -> выкл.
        try {
            $pnp = $ad.PnPDeviceID
            if ($pnp) {
                $wmi = @'
Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue |
    Where-Object { $_.InstanceName -like '*__INNER__*' } |
    ForEach-Object {
        $_.Enable = $false
        Set-CimInstance -InputObject $_ -ErrorAction SilentlyContinue
    }
'@
                $wmi = $wmi.Replace('__INNER__', $pnp)
                if (Invoke-WithTimeout $wmi 12 ('device power-off ' + $name)) {
                    Write-Log ('device power-off disabled: ' + $name)
                }
            }
        } catch { }
    }

    # USB selective suspend может отключать USB Wi-Fi адаптер при простое.
    try {
        powercfg.exe /SETACVALUEINDEX SCHEME_CURRENT 2a737441-1930-4402-8d77-b2bebba308a3 48e6b7a6-50f5-4782-a5d4-53bb8f07e226 0 | Out-Null
        powercfg.exe /SETACTIVE SCHEME_CURRENT | Out-Null
        Write-Log 'usb selective suspend disabled (AC)'
    } catch { }

    # Проводной адаптер душит канал при простое (монитор выключен, никого за ПК):
    # Power Saving Mode / EEE / Green Ethernet рвут соединение с VPN-сервером —
    # из-за этого зависает YouTube на телевизоре. Отключаем всё энергосбережение.
    foreach ($name in @('Ethernet')) {
        $ad = Get-NetAdapter -Name $name -ErrorAction SilentlyContinue
        if (-not $ad) { continue }
        $psCode = 'Set-NetAdapterPowerManagement -Name ' + "'" + $name + "'" + ' -DeviceSleepOnDisconnect Disabled -SelectiveSuspend Disabled -ErrorAction Stop'
        Invoke-WithTimeout $psCode 12 ('power save ' + $name) | Out-Null
        foreach ($kw in @('*EEE', 'EnableGreenEthernet', 'PowerSavingMode', 'AdvancedEEE')) {
            $adv = 'Set-NetAdapterAdvancedProperty -Name ' + "'" + $name + "'" + ' -RegistryKeyword ' + "'" + $kw + "'" + ' -RegistryValue 0 -ErrorAction Stop'
            Invoke-WithTimeout $adv 10 ('adv ' + $kw) | Out-Null
        }
        try {
            $pnp = $ad.PnPDeviceID
            if ($pnp) {
                $wmi = @'
Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue |
    Where-Object { $_.InstanceName -like '*__INNER__*' } |
    ForEach-Object {
        $_.Enable = $false
        Set-CimInstance -InputObject $_ -ErrorAction SilentlyContinue
    }
'@
                $wmi = $wmi.Replace('__INNER__', $pnp)
                Invoke-WithTimeout $wmi 12 ('device power-off ' + $name) | Out-Null
            }
        } catch { }
        # страховка: система не должна засыпать сама после пробуждения
        try {
            powercfg.exe /SETACVALUEINDEX SCHEME_CURRENT SUB_SLEEP UNATTENDSLEEP 0 | Out-Null
            powercfg.exe /SETACTIVE SCHEME_CURRENT | Out-Null
        } catch { }
        Write-Log ('power save disabled: ' + $name)
    }
}

function Start-Keeper {
    if (-not (Test-Path $KeeperScript)) { return }

    Stop-Keeper
    try {
        Set-Content -Path $KeeperFlag -Value (Get-Date -Format o) -Encoding UTF8
        $cmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' +
            $KeeperScript + '" -Flag "' + $KeeperFlag + '" -Log "' + $KeeperLog + '"'
        $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd } -ErrorAction Stop
        if ($res.ReturnValue -eq 0) {
            Write-Log ('hotspot keeper pid=' + $res.ProcessId)
        } else {
            Write-Log ('hotspot keeper WMI return=' + $res.ReturnValue)
        }
    } catch {
        Write-Log ('hotspot keeper start error: ' + $_.Exception.Message)
    }
}

function Stop-Keeper {
    Remove-Item -Path $KeeperFlag -Force -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -match 'hotspot-keeper' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Stop-TunSingBox {
    $killed = 0

    # Останавливаем только тот sing-box, который поднят для ТВ (его командная строка
    # содержит tv-tun). Основной sing-box Aegis на порту 1080 не трогаем.
    foreach ($exe in @('sing-box-tv.exe', 'sing-box.exe')) {
        $procs = @(Get-CimInstance Win32_Process -Filter ("Name='" + $exe + "'") -ErrorAction SilentlyContinue)
        foreach ($p in $procs) {
            $isTv = $false
            if ($p.CommandLine -and $p.CommandLine -match 'tv-tun') { $isTv = $true }
            if ($exe -eq 'sing-box-tv.exe') { $isTv = $true }
            if ($isTv) {
                Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
                $killed++
            }
        }
    }

    # На всякий случай добиваем старый tun2proxy, если он остался с прошлых версий.
    Get-Process 'tun2proxy-bin' -ErrorAction SilentlyContinue | ForEach-Object {
        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        $killed++
    }

    if ($killed -gt 0) { Write-Log ('stopped tun processes: ' + $killed) }
    return $killed
}

function Remove-Gateway {
    Write-Step 'Выключаю прозрачный шлюз...'

    [void](Stop-TunSingBox)
    Start-Sleep 2

    foreach ($name in @($TunName, $OldTunName)) {
        $ad = Get-NetAdapter -Name $name -ErrorAction SilentlyContinue
        if (-not $ad) { continue }

        Get-NetRoute -InterfaceAlias $name -ErrorAction SilentlyContinue |
            Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
        Remove-NetIPAddress -InterfaceAlias $name -Confirm:$false -ErrorAction SilentlyContinue
        Set-NetIPInterface -InterfaceAlias $name -Forwarding Disabled -AddressFamily IPv4 -ErrorAction SilentlyContinue
        Disable-NetAdapter -Name $name -Confirm:$false -ErrorAction SilentlyContinue
        Start-Sleep 1
    }

    Get-NetFirewallRule -DisplayName $FirewallName -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule -ErrorAction SilentlyContinue

    Write-Log 'gateway removed'
}

function Start-Gateway {
    # Если пользователь успел выключить VPN уже после запуска этого движка,
    # не перезаписываем его решение на 'connecting' и ничего не включаем.
    if (-not (Set-VpnConnectingIfAllowed)) {
        Write-Log ('enable cancelled before start: state=off since ' +
            (Get-IntentUpdatedAt (Get-VpnIntent)).ToString('o'))
        throw 'AEGIS_CANCELLED'
    }

    # Время запроса: если пользователь выключит VPN позже этого момента,
    # включение (включая уже запущенный vpn-toggle) будет отменено.
    $script:GatewayRequestedAt = $script:EngineStartedAt

    $port = Ensure-Vpn
    Assert-NotCancelled
    Ensure-DnsProxy
    Assert-NotCancelled

    if (-not (Test-Path $SingBox)) {
        throw ('Не найден sing-box: ' + $SingBox)
    }
    if (-not (Test-Path $TunConfigSrc)) {
        throw ('Не найден конфиг TUN: ' + $TunConfigSrc)
    }

    Remove-Gateway
    Assert-NotCancelled

    # Готовим рабочий конфиг с актуальным SOCKS-портом Happ.
    $cfgText = Get-Content $TunConfigSrc -Raw -Encoding UTF8
    $cfgText = $cfgText -replace '"server_port"\s*:\s*\d+', ('"server_port": ' + $port)
    [IO.File]::WriteAllText($TunConfigRun, $cfgText, (New-Object Text.UTF8Encoding($false)))

    Write-Step ('Запускаю sing-box TUN: socks5 127.0.0.1:' + $port)

    # Запускаем скрыто, без cmd.exe: иначе на экране висит чёрное окно консоли.
    # Start-Process создаёт независимый процесс, он не умирает вместе с окном PowerShell.
    try {
        $sbProc = Start-Process -FilePath $SingBox -ArgumentList @('run', '-c', $TunConfigRun) `
            -WorkingDirectory (Split-Path $SingBox) -WindowStyle Hidden `
            -RedirectStandardOutput $SingBoxLog -RedirectStandardError $SingBoxErrLog `
            -PassThru -ErrorAction Stop
        Write-Log ('sing-box TUN pid=' + $sbProc.Id + ' (hidden)')
    } catch {
        Write-Log ('sing-box start failed: ' + $_.Exception.Message)
        throw ('Не удалось запустить sing-box: ' + $_.Exception.Message)
    }

    $ad = $null
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Milliseconds 500
        $ad = Get-NetAdapter -Name $TunName -ErrorAction SilentlyContinue
        if ($ad -and $ad.Status -eq 'Up') { break }
    }
    if (-not $ad -or $ad.Status -ne 'Up') {
        Write-Log ('sing-box log: ' + (Get-Content $SingBoxLog -Tail 20 -ErrorAction SilentlyContinue | Out-String))
        Remove-Gateway
        throw ('TUN-адаптер не появился. Смотри лог: ' + $SingBoxLog)
    }
    Write-Step 'TUN-адаптер поднят'
    if (Test-VpnUserOff) { Remove-Gateway; throw 'AEGIS_CANCELLED' }

    Set-DnsClientServerAddress -InterfaceAlias $TunName -ServerAddresses @('8.8.8.8') -ErrorAction SilentlyContinue
    $hotspotAlias = Start-Hotspot
    Disable-AdapterPowerSave
    if (Test-VpnUserOff) { Remove-Gateway; throw 'AEGIS_CANCELLED' }

    Set-NetIPInterface -InterfaceAlias $TunName -Forwarding Enabled -AddressFamily IPv4
    Set-NetIPInterface -InterfaceAlias $hotspotAlias -Forwarding Enabled -AddressFamily IPv4
    Write-Step 'IP forwarding включён'

    # sing-box сам добавляет маршруты (auto_route + route_address). Проверяем их.
    $added = @()
    for ($i = 0; $i -lt 20; $i++) {
        $added = @(Get-NetRoute -InterfaceAlias $TunName -ErrorAction SilentlyContinue |
            Where-Object { $Targets -contains $_.DestinationPrefix })
        if ($added.Count -gt 0) { break }
        Start-Sleep -Milliseconds 500
    }
    Write-Step ('Маршруты Google/YouTube: ' + $added.Count + ' из ' + $Targets.Count)
    if ($added.Count -eq 0) {
        Remove-Gateway
        throw 'Не удалось добавить маршруты в VPN. Смотри лог.'
    }
    if (Test-VpnUserOff) { Remove-Gateway; throw 'AEGIS_CANCELLED' }

    # Правило создаём заново, чтобы оно не было привязано к старому имени адаптера.
    Get-NetFirewallRule -DisplayName $FirewallName -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName $FirewallName -Direction Inbound -Action Allow -Protocol Any `
        -RemoteAddress $HotspotCidr -Profile Any | Out-Null
    Write-Step 'Правило firewall для хот-спота добавлено'

    # Проверка, что Google реально уходит в TUN, а не напрямую.
    $best = Get-BestRouteInfo -IP $GithubTestIp
    if ($best) {
        Write-Log ('BestRoute: ' + $best.InterfaceAlias + ' ' + $best.DestinationPrefix + ' -> ' + $best.NextHop + ' metric=' + $best.EffectiveMetric)
    } else {
        Write-Log 'BestRoute: not found'
    }
    if (-not $best -or $best.InterfaceAlias -ne $TunName) {
        Write-Host 'Не получилось завернуть маршрут в VPN. Откатываю.' -ForegroundColor Red
        Remove-Gateway
        throw 'Маршрут в VPN не встал. Проверь VPN и попробуй снова.'
    }

    $code = ''
    for ($try = 1; $try -le 3; $try++) {
        Start-Sleep 2
        if (Test-VpnUserOff) { Remove-Gateway; throw 'AEGIS_CANCELLED' }
        $code = & curl.exe -s -o NUL -w '%{http_code}' --max-time 15 'https://www.google.com/generate_204'
        $code = ("$code").Trim()
        Write-Log ('self-check google try ' + $try + '=' + $code)
        if ($code -eq '204') { break }
    }
    if ($code -ne '204') {
        # сервер мог умереть между проверками — пробуем переключиться на живой
        # и перепроверить, вместо мгновенного отката
        Write-Log ('self-check google failed (код ' + $code + '), пробую другой сервер...')
        if (Invoke-ServerSelector) {
            for ($i = 0; $i -lt 20; $i++) {
                Start-Sleep 2
                if (Test-VpnUserOff) { Remove-Gateway; throw 'AEGIS_CANCELLED' }
                $port = Get-WorkingVpnPort
                if ($port -and (Test-VpnLive $port)) { break }
            }
            for ($try = 1; $try -le 3; $try++) {
                if (Test-VpnUserOff) { Remove-Gateway; throw 'AEGIS_CANCELLED' }
                $code = & curl.exe -s -o NUL -w '%{http_code}' --max-time 15 'https://www.google.com/generate_204'
                $code = ("$code").Trim()
                Write-Log ('self-check google retry ' + $try + '=' + $code)
                if ($code -eq '204') { break }
            }
        }
    }
    if ($code -ne '204') {
        Write-Host ('Google через VPN не ответил (код ' + $code + '). Откатываю.') -ForegroundColor Red
        Remove-Gateway
        throw 'VPN не пропускает трафик. Проверь Happ/Aegis VPN и попробуй снова.'
    }

    $yt = & curl.exe -s -o NUL -w '%{http_code}' --max-time 20 'https://www.youtube.com/'
    $yt = ("$yt").Trim()
    Write-Log ('self-check youtube=' + $yt)

    if (Test-VpnUserOff) { Remove-Gateway; throw 'AEGIS_CANCELLED' }

    # Сторож: если Windows сам выключит хот-спот, он поднимет его обратно.
    Start-Keeper
    Set-VpnState 'on'

    $info = Get-HotspotInfo
    Write-Host ''
    Write-Host '================================================' -ForegroundColor Green
    Write-Host '  ГОТОВО: VPN для телевизора включён' -ForegroundColor Green
    Write-Host '================================================' -ForegroundColor Green
    Write-Host ''
    Write-Host 'На телевизоре LG:'
    Write-Host ('  1. Подключи Wi-Fi: ' + $info.Ssid) -ForegroundColor White
    Write-Host ('  2. Пароль: ' + $info.Passphrase) -ForegroundColor White
    Write-Host '  3. Открой YouTube и проверь.'
    Write-Host ''
    Write-Host 'Никакой прокси на телевизоре настраивать не нужно.' -ForegroundColor Yellow
    Write-Host 'Телевизор должен быть подключён именно к этой Wi-Fi сети, а не к роутеру.' -ForegroundColor Yellow
    Write-Host ''
    Write-Host ('Лог: ' + $LogFile)
}

function Show-Status {
    $info = Get-HotspotInfo
    $port = Get-WorkingVpnPort
    if (-not $port) { $port = 0 }

    $ad = Get-NetAdapter -Name $TunName -ErrorAction SilentlyContinue
    $routes = @(Get-NetRoute -InterfaceAlias $TunName -ErrorAction SilentlyContinue | Where-Object { $Targets -contains $_.DestinationPrefix })
    $tunOn = ($ad -and $ad.Status -eq 'Up')
    $fw = Get-NetFirewallRule -DisplayName $FirewallName -ErrorAction SilentlyContinue

    $best = Get-BestRouteInfo -IP $GithubTestIp
    $routeAlias = if ($best) { $best.InterfaceAlias } else { 'напрямую (Ethernet)' }

    Write-Host ''
    Write-Host '=== Статус ===' -ForegroundColor Cyan
    Write-Host ('Хот-спот:      ' + $info.State + ' / ' + $info.Alias)
    Write-Host ('SSID:          ' + $info.Ssid)
    Write-Host ('Пароль:        ' + $info.Passphrase)
    Write-Host ('Клиентов Wi-Fi: ' + $info.Clients)
    Write-Host ('VPN SOCKS:     ' + $(if ($port) { $port } else { 'не подключён' }))
    Write-Host ('TUN:           ' + $(if ($ad) { $ad.Status } else { 'нет' }))
    Write-Host ('sing-box TUN:  ' + $(if ($tunOn) { 'работает' } else { 'нет' }))
    Write-Host ('Маршруты:      ' + $routes.Count + ' из ' + $Targets.Count)
    Write-Host ('Google идёт:   ' + $routeAlias)
    Write-Host ('Firewall:      ' + $(if ($fw) { 'правило есть' } else { 'правила нет' }))
    Write-Host ''
    Write-Host 'Если TV не подключается — проверь, что хот-спот включён и TV видит SSID.'
    Write-Host 'Если YouTube не работает — проверь, что VPN подключён, и перезапусти TV-VPN.bat.'
}

function Stop-All {
    param([switch]$KeepVpn)
    Stop-Keeper
    Remove-Gateway

    # «Выключить всё» по умолчанию гасит и сам VPN/прокси, а не только
    # шлюз. Для служебного перезапуска (heal/restart) VPN не трогаем:
    # после паузы шлюз поднимется снова.
    if (-not $KeepVpn -and (Test-Path $VpnToggle)) {
        Write-Step 'Выключаю VPN (Happ/sing-box)...'
        try {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $VpnToggle -Action off | Out-Null
        } catch {
            Write-Log ('vpn-toggle off error: ' + $_.Exception.Message)
        }
    }

    try {
        $tm = Get-TetheringManager
        if ([string]$tm.TetheringOperationalState -eq 'On') {
            Write-Step 'Выключаю Wi-Fi хот-спот...'
            [void]$tm.StopTetheringAsync()
            Start-Sleep 2
        }
    } catch {
        Write-Log ('hotspot stop error: ' + $_.Exception.Message)
    }
    Write-Host 'Всё выключено.' -ForegroundColor Green
}

function Invoke-Action {
    param([string]$Name)

    if ($Name -ne 'Status' -and -not (Test-Admin)) {
        $argList = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', ('"' + $PSCommandPath + '"'),
            '-Action', $Name
        )
        if ($KeepVpn -and $Name -eq 'OffAll') { $argList += '-KeepVpn' }
        $startArgs = @{ FilePath = 'powershell.exe'; ArgumentList = $argList; Verb = 'RunAs'; WorkingDirectory = $Dir }
        if ($Auto) {
            # В автоматическом режиме (из окна Aegis TV) не показываем консоль
            # и обязательно передаём -Auto дальше, иначе процесс будет ждать Enter.
            $argList += '-Auto'
            $startArgs.ArgumentList = $argList
            $startArgs.WindowStyle = 'Hidden'
        }
        Start-Process @startArgs | Out-Null
        return
    }

    if (-not (Enter-ActionLock $Name)) {
        Write-Host 'Другая операция уже выполняется. Подожди несколько секунд и повтори.' -ForegroundColor Yellow
        Write-Log ('lock busy for action: ' + $Name)
        if (-not $Auto) {
            Write-Host ''
            Read-Host 'Нажми Enter, чтобы закрыть окно'
        }
        return
    }

    try {
        switch ($Name) {
            'On'     { Start-Gateway }
            'Off'    { Remove-Gateway; Write-Host 'VPN для ТВ выключен. Wi-Fi хот-спот оставлен включённым.' -ForegroundColor Green }
            'OffAll' { Stop-All -KeepVpn:$KeepVpn }
            'Status' { Show-Status }
        }
    } catch {
        if ($_.Exception.Message -eq 'AEGIS_CANCELLED') {
            # Пользователь выключил VPN во время включения. Убираем всё,
            # что успели поднять, и не показываем это как ошибку.
            Write-Step 'Включение отменено: VPN выключен пользователем.'
            Write-Log 'enable cancelled by user'
            if ($Name -eq 'On') {
                try { Stop-Keeper } catch { }
                try { Remove-Gateway } catch { }
            }
        } else {
            Write-Host ''
            Write-Host ('ОШИБКА: ' + $_.Exception.Message) -ForegroundColor Red
            Write-Log ('ERROR: ' + $_.Exception.ToString())
            if ($Name -eq 'On') {
                # Не оставляем полуподнятый шлюз (TUN, маршруты, хот-спот),
                # если включение сорвалось на середине.
                try { Stop-Keeper } catch { }
                try { Remove-Gateway } catch { }
                $j = Get-VpnIntent
                if ($j -and $j.state -eq 'connecting' -and $j.reason -eq 'engine') {
                    Set-VpnIntent 'off' 'error'
                }
            }
        }
    } finally {
        Exit-ActionLock
    }

    if (-not $Auto) {
        Write-Host ''
        Read-Host 'Нажми Enter, чтобы закрыть окно'
    }
}

function Show-Menu {
    while ($true) {
        Clear-Host
        Write-Host '================================================' -ForegroundColor Cyan
        Write-Host '   Aegis VPN для LG телевизора по Wi-Fi' -ForegroundColor Cyan
        Write-Host '================================================' -ForegroundColor Cyan
        Write-Host ''
        Write-Host '  1. Включить VPN для телевизора'
        Write-Host '  2. Выключить VPN для телевизора (Wi-Fi оставить)'
        Write-Host '  3. Выключить всё (VPN + Wi-Fi хот-спот)'
        Write-Host '  4. Показать статус'
        Write-Host '  0. Выход'
        Write-Host ''
        $choice = Read-Host 'Выбери цифру и нажми Enter'

        switch ($choice) {
            '1' { Invoke-Action 'On'; return }
            '2' { Invoke-Action 'Off'; return }
            '3' { Invoke-Action 'OffAll'; return }
            '4' { Invoke-Action 'Status'; return }
            '0' { return }
            default { Write-Host 'Нет такой цифры.' -ForegroundColor Yellow; Start-Sleep 1 }
        }
    }
}

# ---------- точка входа ----------

if (-not (Test-Path $LogFile)) {
    try { '' | Out-File -FilePath $LogFile -Encoding UTF8 } catch { }
}

if ($Action) {
    Invoke-Action $Action
} else {
    Show-Menu
}
