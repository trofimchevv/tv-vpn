param([switch]$Validate, [switch]$Demo, [string]$Render, [switch]$FakeOn, [switch]$RenderSettings, [switch]$NoStart)

$ErrorActionPreference = 'Stop'

# ---------- самоповышение прав ----------
function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not $Validate -and -not $Demo -and -not $Render -and -not $NoStart -and -not (Test-Admin)) {
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-STA', '-File', ('"' + $PSCommandPath + '"')
    ) | Out-Null
    exit
}

# Закрываем зависший/старый экземпляр интерфейса, чтобы не оставалось «мёртвых» окон и трея.
function Stop-StaleGui {
    Get-Process powershell -ErrorAction SilentlyContinue | Where-Object {
        $_.Id -ne $PID -and $_.MainWindowTitle -eq 'Aegis TV'
    } | ForEach-Object {
        try { Stop-Process -Id $_.Id -Force -ErrorAction Stop } catch { }
    }
}
if (-not $Validate -and -not $Render) { Stop-StaleGui }

# Один экземпляр GUI.
if (-not $Validate -and -not $Demo -and -not $Render) {
    $script:GuiMutex = New-Object System.Threading.Mutex($false, 'Local\AegisTvVpnGui')
    try {
        if (-not $script:GuiMutex.WaitOne(0)) {
            Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
            [System.Windows.MessageBox]::Show('Aegis TV уже запущен. Окно свёрнуто в трей.', 'Aegis TV', 'OK', 'Information') | Out-Null
            exit 0
        }
    } catch [System.Threading.AbandonedMutexException] { }
}

$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$Engine     = Join-Path $ScriptDir 'TV-VPN.ps1'
$Guide      = Join-Path $ScriptDir 'ИНСТРУКЦИЯ.txt'
$Settings   = Join-Path $ScriptDir 'settings.json'
$IconPath   = Join-Path $ScriptDir 'AegisTV-dark.ico'
if (-not (Test-Path $IconPath)) { $IconPath = Join-Path $ScriptDir 'AegisTV-dark2.ico' }
if (-not (Test-Path $IconPath)) { $IconPath = Join-Path $ScriptDir 'appicon.ico' }
$GuiLog     = Join-Path $ScriptDir 'TV-VPN-GUI.log'

function Write-GLog {
    param([string]$Message)
    try {
        Add-Content -Path $GuiLog -Value ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
    } catch { }
}

trap {
    Write-GLog ('FATAL: ' + $_.Exception.ToString())
    try { [System.Windows.MessageBox]::Show($_.Exception.Message, 'Aegis TV', 'OK', 'Error') | Out-Null } catch { }
    exit 1
}

Write-GLog 'gui start'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

# Свой идентификатор приложения: иначе Windows вешает на окно иконку PowerShell.
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class AegisAppId {
    [DllImport("shell32.dll", SetLastError = true)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(
        [MarshalAs(UnmanagedType.LPWStr)] string appId);
    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
}
'@ -ErrorAction SilentlyContinue
    [void][AegisAppId]::SetCurrentProcessExplicitAppUserModelID('Aegis.TV.VPN')
} catch { }

# Движок запускается отдельным процессом. Job Object с KILL_ON_JOB_CLOSE
# гарантирует, что при закрытии окна (даже аварийном) умрёт вся цепочка:
# TV-VPN.ps1 -> vpn-toggle -> Happ/selector/curl. Ничего не должно продолжать
# включать VPN/прокси после того, как пользователь закрыл программу.
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class AegisEngineJob
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateJobObject(IntPtr securityAttributes, string name);

    [DllImport("kernel32.dll")]
    private static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint infoLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    private static IntPtr _job = IntPtr.Zero;

    public static bool Init()
    {
        if (_job != IntPtr.Zero) return true;
        _job = CreateJobObject(IntPtr.Zero, null);
        if (_job == IntPtr.Zero) return false;
        var ext = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        ext.BasicLimitInformation.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        int len = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
        IntPtr ptr = Marshal.AllocHGlobal(len);
        try
        {
            Marshal.StructureToPtr(ext, ptr, false);
            return SetInformationJobObject(_job, 9, ptr, (uint)len); // ExtendedLimitInformation
        }
        finally
        {
            Marshal.FreeHGlobal(ptr);
        }
    }

    public static bool Add(IntPtr processHandle)
    {
        if (!Init() || processHandle == IntPtr.Zero) return false;
        return AssignProcessToJobObject(_job, processHandle);
    }
}
'@ -ErrorAction Stop
    $script:EngineJobReady = [AegisEngineJob]::Init()
    Write-GLog ('engine job: ' + $(if ($script:EngineJobReady) { 'kill-on-close ready' } else { 'init failed' }))
} catch {
    $script:EngineJobReady = $false
    Write-GLog ('engine job: ' + $_.Exception.Message)
}

# ---------- настройки ----------
$script:ThemeOrder = @('stars', 'forest', 'ocean', 'aurora', 'embers', 'rain')
$script:Themes = [ordered]@{
    stars  = 'Звёзды'
    forest = 'Лес'
    ocean  = 'Океан'
    aurora = 'Сияние'
    embers = 'Угли'
    rain   = 'Дождь'
}
$script:ThemeButtonNames = @{
    stars  = 'BtnThemeStars'
    forest = 'BtnThemeForest'
    ocean  = 'BtnThemeOcean'
    aurora = 'BtnThemeAurora'
    embers = 'BtnThemeEmbers'
    rain   = 'BtnThemeRain'
}
$script:ThemeHints = @{
    stars  = '«В пропасть» — звёзды улетают в глубину и гаснут к центру.'
    forest = 'Лес — слоистые ели, туман и тёплые светлячки.'
    ocean  = 'Океан — медленные волны и поднимающиеся пузырьки.'
    aurora = 'Сияние — мягкие цветные полосы, плывущие по небу.'
    embers = 'Угли — тёплые искры, поднимающиеся снизу.'
    rain   = 'Дождь — редкие косые капли по тёмному стеклу.'
}

$script:SettingsData = [ordered]@{
    profileName = 'Aegis TV'
    ssid        = 'Aegis TV'
    password    = 'ChangeMe-1234'
    stars       = 'anim'
    theme       = 'stars'
}
function Load-Settings {
    if (-not (Test-Path $Settings)) { return }
    try {
        $j = Get-Content $Settings -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($j.profileName) { $script:SettingsData.profileName = [string]$j.profileName }
        if ($j.ssid)        { $script:SettingsData.ssid        = [string]$j.ssid }
        if ($j.password)    { $script:SettingsData.password    = [string]$j.password }
        if ($j.stars)       { $script:SettingsData.stars       = [string]$j.stars }
        if ($j.theme -and $script:Themes.Contains([string]$j.theme)) {
            $script:SettingsData.theme = [string]$j.theme
        }
    } catch { Write-GLog ('settings read error: ' + $_.Exception.Message) }
}
function Save-Settings {
    param([string]$ProfileName, [string]$Ssid, [string]$Password, [string]$Stars, [string]$Theme)
    if (-not $Stars) { $Stars = $script:SettingsData.stars }
    if (-not $Theme) { $Theme = $script:SettingsData.theme }
    if (-not $script:Themes.Contains($Theme)) { $Theme = 'stars' }
    $o = [ordered]@{
        profileName = $ProfileName
        ssid        = $Ssid
        password    = $Password
        stars       = $Stars
        theme       = $Theme
    }
    $o | ConvertTo-Json | Set-Content -Path $Settings -Encoding UTF8
    $script:SettingsData = $o
}
Load-Settings

$Targets = @(
    '8.8.8.8/32', '8.8.4.4/32', '64.18.0.0/20', '64.233.160.0/19',
    '66.102.0.0/20', '66.249.64.0/19', '72.14.192.0/18', '74.125.0.0/16',
    '108.177.0.0/17', '142.250.0.0/15', '172.217.0.0/16', '172.253.0.0/16',
    '173.194.0.0/16', '207.223.160.0/20', '208.117.224.0/19',
    '209.85.128.0/17', '216.58.192.0/19', '216.239.32.0/19'
)

# ---------- XAML ----------
[xml]$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        xmlns:shell="clr-namespace:System.Windows.Shell;assembly=PresentationFramework"
        Title="Aegis TV" Width="980" Height="730"
        WindowStyle="None" Background="#0A0A0A"
        ResizeMode="NoResize" WindowStartupLocation="CenterScreen"
        TextOptions.TextFormattingMode="Display"
        FontFamily="Segoe UI Variable Display" UseLayoutRounding="True" SnapsToDevicePixels="True">
  <shell:WindowChrome.WindowChrome>
    <shell:WindowChrome CaptionHeight="78" ResizeBorderThickness="0"
                        GlassFrameThickness="0" CornerRadius="0" UseAeroCaptionButtons="False"/>
  </shell:WindowChrome.WindowChrome>
  <Window.Resources>
    <!-- Палитра flux-vpn-client (shadcn/ui dark, neutral): фон #0A0A0A, карточки #171717,
         поверхности #262626, первичная кнопка #E5E5E5, границы белый 10% -->
    <LinearGradientBrush x:Key="Accent" StartPoint="0,0" EndPoint="1,1">
      <GradientStop Color="#FAFAFA" Offset="0"/>
      <GradientStop Color="#D4D4D4" Offset="1"/>
    </LinearGradientBrush>
    <LinearGradientBrush x:Key="GhostBg" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#232323" Offset="0"/>
      <GradientStop Color="#1C1C1C" Offset="1"/>
    </LinearGradientBrush>
    <LinearGradientBrush x:Key="WindowBg" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#0D0D0D" Offset="0"/>
      <GradientStop Color="#0A0A0A" Offset="0.5"/>
      <GradientStop Color="#080808" Offset="1"/>
    </LinearGradientBrush>
    <LinearGradientBrush x:Key="CardBg" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#191919" Offset="0"/>
      <GradientStop Color="#141414" Offset="1"/>
    </LinearGradientBrush>
    <LinearGradientBrush x:Key="CardBg2" StartPoint="0,0" EndPoint="1,1">
      <GradientStop Color="#181818" Offset="0"/>
      <GradientStop Color="#131313" Offset="1"/>
    </LinearGradientBrush>
    <SolidColorBrush x:Key="CardBorder" Color="#1AFFFFFF"/>
    <SolidColorBrush x:Key="TextMain" Color="#FAFAFA"/>
    <SolidColorBrush x:Key="TextDim" Color="#D4D4D4"/>
    <SolidColorBrush x:Key="TextMuted" Color="#A1A1A1"/>
    <SolidColorBrush x:Key="Green" Color="#4ADE80"/>
    <SolidColorBrush x:Key="Red" Color="#FF6466"/>
    <SolidColorBrush x:Key="Amber" Color="#FBBF24"/>
    <SolidColorBrush x:Key="GrayDot" Color="#3F3F3F"/>

    <!-- заголовочные кнопки -->
    <Style x:Key="TitleBtn" TargetType="Button">
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="32"/>
      <Setter Property="Foreground" Value="#B6C0D6"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="11"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform>
                <ScaleTransform x:Name="sc" ScaleX="1" ScaleY="1"/>
              </Grid.RenderTransform>
              <Border Name="h" CornerRadius="10" Background="#14FFFFFF" Opacity="0"/>
              <Border Name="b" CornerRadius="10" Background="{TemplateBinding Background}">
                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" x:Name="cp"/>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="cp" Property="TextElement.Foreground" Value="#FFFFFF"/>
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.16"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.2"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.94" Duration="0:0:0.08"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.94" Duration="0:0:0.08"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.12"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="TitleBtnClose" TargetType="Button" BasedOn="{StaticResource TitleBtn}">
      <Setter Property="FontSize" Value="12"/>
    </Style>

    <!-- главная кнопка: shadcn primary — светлая, прямоугольная, hover-затемнение -->
    <Style x:Key="PrimaryButton" TargetType="Button">
      <Setter Property="Foreground" Value="#171717"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform>
                <ScaleTransform x:Name="sc" ScaleX="1" ScaleY="1"/>
              </Grid.RenderTransform>
              <Border Name="glow" CornerRadius="10" Opacity="0" Background="#33E5E5E5">
                <Border.Effect>
                  <DropShadowEffect Color="#FFFFFF" BlurRadius="18" ShadowDepth="0" Opacity="0.28"/>
                </Border.Effect>
              </Border>
              <Border Name="b" CornerRadius="10" Background="#E5E5E5">
                <Border.Effect>
                  <DropShadowEffect Color="#000000" BlurRadius="14" ShadowDepth="3" Direction="270" Opacity="0.45"/>
                </Border.Effect>
                <Grid ClipToBounds="True">
                  <Border Name="h" CornerRadius="10" Background="#171717" Opacity="0"/>
                  <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Grid>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0.08" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1.02" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1.02" Duration="0:0:0.12"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.15"/>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.15"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.15"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.15"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.97" Duration="0:0:0.07"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.97" Duration="0:0:0.07"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.1"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.1"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="b" Property="Opacity" Value="0.4"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- премиальная кнопка остановки: та же стеклянная схема в розовых тонах -->
    <Style x:Key="StopButton" TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform>
                <ScaleTransform x:Name="sc" ScaleX="1" ScaleY="1"/>
              </Grid.RenderTransform>
              <Border Name="glow" CornerRadius="29" Opacity="0">
                <Border.Effect>
                  <DropShadowEffect Color="#FF8FAE" BlurRadius="22" ShadowDepth="0" Opacity="0.6"/>
                </Border.Effect>
              </Border>
              <Border Name="b" CornerRadius="29" BorderThickness="1.5" Padding="1.5">
                <Border.BorderBrush>
                  <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                    <GradientStop Color="#FFD3DE" Offset="0"/>
                    <GradientStop Color="#F47C9E" Offset="0.45"/>
                    <GradientStop Color="#DD5F86" Offset="1"/>
                  </LinearGradientBrush>
                </Border.BorderBrush>
                <Border.Effect>
                  <DropShadowEffect Color="#0B0E1A" BlurRadius="16" ShadowDepth="4" Direction="270" Opacity="0.5"/>
                </Border.Effect>
                <Border CornerRadius="27.5">
                  <Border.Background>
                    <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                      <GradientStop Color="#3A2130" Offset="0"/>
                      <GradientStop Color="#2A1622" Offset="0.5"/>
                      <GradientStop Color="#1C0F18" Offset="1"/>
                    </LinearGradientBrush>
                  </Border.Background>
                  <Grid ClipToBounds="True">
                    <Border Name="top" CornerRadius="27.5,27.5,1,1" VerticalAlignment="Top" Height="24" Opacity="0.5">
                      <Border.Background>
                        <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                          <GradientStop Color="#33FFFFFF" Offset="0"/>
                          <GradientStop Color="#00FFFFFF" Offset="1"/>
                        </LinearGradientBrush>
                      </Border.Background>
                    </Border>
                    <Border Name="h" CornerRadius="27.5" Background="#1FFFFFFF" Opacity="0"/>
                    <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                  </Grid>
                </Border>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.22"/>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.18"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1.02" Duration="0:0:0.18"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1.02" Duration="0:0:0.18"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.26"/>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.26"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.26"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.26"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.97" Duration="0:0:0.08"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.97" Duration="0:0:0.08"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.14"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.14"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="b" Property="Opacity" Value="0.42"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- вторичная кнопка: shadcn secondary/ghost — тёмная поверхность, белая граница 10% -->
    <Style x:Key="GhostButton" TargetType="Button">
      <Setter Property="Foreground" Value="#FAFAFA"/>
      <Setter Property="Background" Value="{StaticResource GhostBg}"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Height" Value="42"/>
      <Setter Property="Padding" Value="19,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform>
                <ScaleTransform x:Name="sc" ScaleX="1" ScaleY="1"/>
              </Grid.RenderTransform>
              <Border Name="b" CornerRadius="10" Background="{TemplateBinding Background}"
                      BorderBrush="#1AFFFFFF" BorderThickness="1">
                <Grid>
                  <Border Name="h" CornerRadius="10" Background="#14FFFFFF" Opacity="0"/>
                  <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                    Margin="{TemplateBinding Padding}"/>
                </Grid>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.1"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1.02" Duration="0:0:0.1"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1.02" Duration="0:0:0.1"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.12"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.97" Duration="0:0:0.06"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.97" Duration="0:0:0.06"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.09"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.09"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="b" Property="Opacity" Value="0.35"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="SmallGhost" TargetType="Button" BasedOn="{StaticResource GhostButton}">
      <Setter Property="FontSize" Value="11"/>
      <Setter Property="Height" Value="32"/>
      <Setter Property="Padding" Value="14,0"/>
    </Style>

    <Style x:Key="FieldBox" TargetType="TextBox">
      <Setter Property="Foreground" Value="#FAFAFA"/>
      <Setter Property="CaretBrush" Value="#FAFAFA"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="14,0,14,0"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>

    <!-- маленькая кнопка-призрак: без рамки, подсветка только при наведении -->
    <Style x:Key="GhostLink" TargetType="Button">
      <Setter Property="Foreground" Value="{StaticResource TextMuted}"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="11.5"/>
      <Setter Property="Height" Value="34"/>
      <Setter Property="Padding" Value="10,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform>
                <ScaleTransform x:Name="sc" ScaleX="1" ScaleY="1"/>
              </Grid.RenderTransform>
              <Border Name="h" CornerRadius="8" Background="Transparent" Opacity="0">
                <Border.Background>
                  <SolidColorBrush Color="#404040" Opacity="0.55"/>
                </Border.Background>
              </Border>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                Margin="{TemplateBinding Padding}"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.1"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1.02" Duration="0:0:0.1"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1.02" Duration="0:0:0.1"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.12"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.97" Duration="0:0:0.06"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.97" Duration="0:0:0.06"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.09"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.09"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- сегментная кнопка (переключатель) в духе Off/Proxy/TUN из flux-vpn-client -->
    <Style x:Key="SegmentBtn" TargetType="Button">
      <Setter Property="Foreground" Value="{StaticResource TextMuted}"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="11.5"/>
      <Setter Property="Height" Value="32"/>
      <Setter Property="Padding" Value="14,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform>
                <ScaleTransform x:Name="sc" ScaleX="1" ScaleY="1"/>
              </Grid.RenderTransform>
              <Border Name="bg" CornerRadius="8" Background="{TemplateBinding Background}"
                      BorderBrush="#1AFFFFFF" BorderThickness="1">
                <Grid>
                  <Border Name="h" CornerRadius="8" Background="#14FFFFFF" Opacity="0"/>
                  <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"
                                    Margin="{TemplateBinding Padding}"/>
                </Grid>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.1"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="h" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.12"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.97" Duration="0:0:0.06"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.97" Duration="0:0:0.06"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.09"/>
                      <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.09"/>
                    </Storyboard>
                  </BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="ShimmerBar" TargetType="Border">
      <Setter Property="Background" Value="#262626"/>
      <Setter Property="CornerRadius" Value="2"/>
      <Setter Property="ClipToBounds" Value="True"/>
    </Style>
  </Window.Resources>

  <Grid Name="SurfaceHost">
  <!-- Окно непрозрачное: только так WPF рисует через DWM с аппаратным
       ускорением. Прозрачный слой (AllowsTransparency) всегда рисуется
       программно и именно он давал лаги при переносе и чёрные кадры.
       Углы скругляет сам DWM (Windows 11). -->
  <Border Name="Root" Margin="0" CornerRadius="0" Background="{StaticResource WindowBg}"
          BorderBrush="#22FFFFFF" BorderThickness="1">
    <Grid Name="RootClipHost">

      <!-- мягкие фоновые свечения (нейтральные) -->
      <Ellipse Name="GlowA" Width="620" Height="420" HorizontalAlignment="Left" VerticalAlignment="Top"
               Margin="-220,-250,0,0" IsHitTestVisible="False" Opacity="0.4" CacheMode="BitmapCache"
               RenderOptions.BitmapScalingMode="LowQuality" RenderOptions.EdgeMode="Aliased">
        <Ellipse.Fill>
          <RadialGradientBrush>
            <GradientStop Color="#1FFFFFFF" Offset="0"/>
            <GradientStop Color="#00FFFFFF" Offset="1"/>
          </RadialGradientBrush>
        </Ellipse.Fill>
      </Ellipse>
      <Ellipse Name="GlowB" Width="520" Height="380" HorizontalAlignment="Right" VerticalAlignment="Bottom"
               Margin="0,0,-190,-230" IsHitTestVisible="False" Opacity="0.3" CacheMode="BitmapCache"
               RenderOptions.BitmapScalingMode="LowQuality" RenderOptions.EdgeMode="Aliased">
        <Ellipse.Fill>
          <RadialGradientBrush>
            <GradientStop Color="#144ADE80" Offset="0"/>
            <GradientStop Color="#004ADE80" Offset="1"/>
          </RadialGradientBrush>
        </Ellipse.Fill>
      </Ellipse>

      <!-- тонировка и слой анимированной темы (кроме звёзд) -->
      <Border Name="ThemeTint" IsHitTestVisible="False" Background="Transparent"/>
      <Canvas Name="ThemeField" IsHitTestVisible="False" Opacity="0.95" Visibility="Collapsed"/>

      <!-- звёздное поле (генерируется в коде) -->
      <Canvas Name="StarField" IsHitTestVisible="False" Opacity="0.85"/>

      <Grid>
        <Grid.RowDefinitions>
          <RowDefinition Height="78"/>
          <RowDefinition Height="*"/>
          <RowDefinition Height="68"/>
        </Grid.RowDefinitions>

        <!-- ===== заголовок ===== -->
        <Grid Name="TitleBar" Grid.Row="0" Background="Transparent">
          <StackPanel Orientation="Horizontal" Margin="26,0,0,0" VerticalAlignment="Center">
            <Border Name="LogoBox" Width="42" Height="42" CornerRadius="12" Background="#262626" BorderBrush="#1AFFFFFF" BorderThickness="1"
                    RenderTransformOrigin="0.5,0.5">
              <Border.Effect>
                <DropShadowEffect x:Name="LogoGlow" Color="#4ADE80" BlurRadius="0" ShadowDepth="0" Opacity="0"/>
              </Border.Effect>
              <Border.RenderTransform>
                <ScaleTransform x:Name="LogoScale" ScaleX="1" ScaleY="1"/>
              </Border.RenderTransform>
              <TextBlock Name="LogoGlyph" Text="&#xEA18;" FontFamily="Segoe Fluent Icons" FontSize="19"
                         Foreground="{StaticResource TextMain}" HorizontalAlignment="Center" VerticalAlignment="Center"
                         RenderTransformOrigin="0.5,0.5">
                <TextBlock.RenderTransform>
                  <RotateTransform x:Name="LogoRotate" Angle="0"/>
                </TextBlock.RenderTransform>
              </TextBlock>
            </Border>
            <StackPanel Margin="14,0,0,0" VerticalAlignment="Center">
              <TextBlock Text="Aegis TV" FontSize="19" FontWeight="SemiBold" Foreground="{StaticResource TextMain}"/>
              <TextBlock Name="ProfileCaption" Text="LG VPN · прозрачный шлюз" FontSize="11"
                         Foreground="{StaticResource TextMuted}" Margin="0,2,0,0"/>
            </StackPanel>
          </StackPanel>

          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,18,0">
            <Button Name="BtnSettings" Style="{StaticResource TitleBtn}" Content="&#xE713;" Margin="0,0,6,0" ToolTip="Настройки" shell:WindowChrome.IsHitTestVisibleInChrome="True"/>
            <Button Name="BtnMin" Style="{StaticResource TitleBtn}" Content="&#xE921;" Margin="0,0,6,0" ToolTip="Свернуть в трей" shell:WindowChrome.IsHitTestVisibleInChrome="True"/>
            <Button Name="BtnClose" Style="{StaticResource TitleBtnClose}" Content="&#xE8BB;" ToolTip="Свернуть в трей" shell:WindowChrome.IsHitTestVisibleInChrome="True"/>
          </StackPanel>
        </Grid>

        <!-- ===== тело ===== -->
        <Grid Grid.Row="1" Margin="26,4,26,4">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="1.04*"/>
            <ColumnDefinition Width="20"/>
            <ColumnDefinition Width="1*"/>
          </Grid.ColumnDefinitions>

          <!-- карточка питания -->
          <Border Name="CardPower" Grid.Column="0" CornerRadius="24" Background="{StaticResource CardBg}"
                  BorderBrush="{StaticResource CardBorder}" BorderThickness="1" Opacity="0"
                  RenderTransformOrigin="0.5,0.5">
            <Border.Effect>
              <DropShadowEffect Color="#000000" BlurRadius="14" ShadowDepth="6" Direction="270" Opacity="0.45"/>
            </Border.Effect>
            <Border.RenderTransform>
              <TransformGroup>
                <ScaleTransform x:Name="CardPowerScale" ScaleX="1" ScaleY="1"/>
                <TranslateTransform Y="18"/>
              </TransformGroup>
            </Border.RenderTransform>
            <Border.Triggers>
              <EventTrigger RoutedEvent="MouseEnter">
                <BeginStoryboard>
                  <Storyboard>
                    <DoubleAnimation Storyboard.TargetName="CardPowerScale" Storyboard.TargetProperty="ScaleX" To="1.008" Duration="0:0:0.18">
                      <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                    </DoubleAnimation>
                    <DoubleAnimation Storyboard.TargetName="CardPowerScale" Storyboard.TargetProperty="ScaleY" To="1.008" Duration="0:0:0.18">
                      <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                    </DoubleAnimation>
                  </Storyboard>
                </BeginStoryboard>
              </EventTrigger>
              <EventTrigger RoutedEvent="MouseLeave">
                <BeginStoryboard>
                  <Storyboard>
                    <DoubleAnimation Storyboard.TargetName="CardPowerScale" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.22">
                      <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                    </DoubleAnimation>
                    <DoubleAnimation Storyboard.TargetName="CardPowerScale" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.22">
                      <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                    </DoubleAnimation>
                  </Storyboard>
                </BeginStoryboard>
              </EventTrigger>
            </Border.Triggers>
            <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center" Margin="22,20,22,20">
              <!-- прямоугольная кнопка питания: Off — светлая (shadcn primary), On — тёмная с зелёным -->
              <Grid Width="300" Height="112" HorizontalAlignment="Center">
                <Border Name="PowerGlow" CornerRadius="14" Opacity="0.14" Margin="-24">
                  <Border.Background>
                    <RadialGradientBrush>
                      <GradientStop Color="#884ADE80" Offset="0"/>
                      <GradientStop Color="#004ADE80" Offset="0.75"/>
                    </RadialGradientBrush>
                  </Border.Background>
                </Border>

                <Button Name="BtnToggle" Height="92" Margin="0,10,0,10" HorizontalAlignment="Stretch"
                        Cursor="Hand" Focusable="False" Tag="Off">
                  <Button.Template>
                    <ControlTemplate TargetType="Button">
                      <Grid x:Name="BtnRoot" RenderTransformOrigin="0.5,0.5">
                        <Grid.RenderTransform>
                          <ScaleTransform x:Name="sc" ScaleX="1" ScaleY="1"/>
                        </Grid.RenderTransform>
                        <!-- внешнее свечение при наведении -->
                        <Border Name="glow" CornerRadius="12" Opacity="0" Background="#22FFFFFF">
                          <Border.Effect>
                            <DropShadowEffect Color="#FFFFFF" BlurRadius="24" ShadowDepth="0" Opacity="0.3"/>
                          </Border.Effect>
                        </Border>
                        <!-- подложка состояния On (зелёное гало) -->
                        <Border Name="onGlow" CornerRadius="12" Opacity="0" Background="#2E4ADE80">
                          <Border.Effect>
                            <DropShadowEffect Color="#4ADE80" BlurRadius="26" ShadowDepth="0" Opacity="0.45"/>
                          </Border.Effect>
                        </Border>
                        <!-- Off: светлая shadcn primary -->
                        <Border Name="bgOff" CornerRadius="10" Background="#E5E5E5">
                          <Border.Effect>
                            <DropShadowEffect Color="#000000" BlurRadius="16" ShadowDepth="4" Direction="270" Opacity="0.5"/>
                          </Border.Effect>
                          <Grid ClipToBounds="True">
                            <Border Name="hOff" CornerRadius="10" Background="#171717" Opacity="0"/>
                            <StackPanel Orientation="Horizontal" HorizontalAlignment="Center" VerticalAlignment="Center">
                              <TextBlock Text="&#xE7E8;" FontFamily="Segoe MDL2 Assets" FontSize="26"
                                         Foreground="#171717" VerticalAlignment="Center"/>
                              <TextBlock Text="ВКЛЮЧИТЬ" FontSize="16" FontWeight="SemiBold" Foreground="#171717"
                                         VerticalAlignment="Center" Margin="12,0,0,0"/>
                            </StackPanel>
                          </Grid>
                        </Border>
                        <!-- On: тёмная поверхность, зелёная рамка и текст -->
                        <Border Name="bgOn" CornerRadius="10" Background="#1C1C1C" BorderBrush="#4ADE80" BorderThickness="1.4"
                                Opacity="0">
                          <Grid ClipToBounds="True">
                            <Border Name="hOn" CornerRadius="10" Background="#FFFFFF" Opacity="0"/>
                            <StackPanel Orientation="Horizontal" HorizontalAlignment="Center" VerticalAlignment="Center">
                              <TextBlock Text="&#xE7E8;" FontFamily="Segoe MDL2 Assets" FontSize="24"
                                         Foreground="{StaticResource Green}" VerticalAlignment="Center"/>
                              <TextBlock Name="OnLabel" Text="ВЫКЛЮЧИТЬ" FontSize="16" FontWeight="SemiBold"
                                         Foreground="{StaticResource Green}"
                                         VerticalAlignment="Center" Margin="12,0,0,0"/>
                            </StackPanel>
                          </Grid>
                        </Border>
                      </Grid>
                      <ControlTemplate.Triggers>
                        <Trigger Property="IsMouseOver" Value="True">
                          <Trigger.EnterActions>
                            <BeginStoryboard>
                              <Storyboard>
                                <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.12"/>
                                <DoubleAnimation Storyboard.TargetName="hOff" Storyboard.TargetProperty="Opacity" To="0.08" Duration="0:0:0.12"/>
                                <DoubleAnimation Storyboard.TargetName="hOn" Storyboard.TargetProperty="Opacity" To="0.08" Duration="0:0:0.12"/>
                                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1.02" Duration="0:0:0.12"/>
                                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1.02" Duration="0:0:0.12"/>
                              </Storyboard>
                            </BeginStoryboard>
                          </Trigger.EnterActions>
                          <Trigger.ExitActions>
                            <BeginStoryboard>
                              <Storyboard>
                                <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.15"/>
                                <DoubleAnimation Storyboard.TargetName="hOff" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.15"/>
                                <DoubleAnimation Storyboard.TargetName="hOn" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.15"/>
                                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.15"/>
                                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.15"/>
                              </Storyboard>
                            </BeginStoryboard>
                          </Trigger.ExitActions>
                        </Trigger>
                        <Trigger Property="IsPressed" Value="True">
                          <Trigger.EnterActions>
                            <BeginStoryboard>
                              <Storyboard>
                                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.97" Duration="0:0:0.07"/>
                                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.97" Duration="0:0:0.07"/>
                              </Storyboard>
                            </BeginStoryboard>
                          </Trigger.EnterActions>
                          <Trigger.ExitActions>
                            <BeginStoryboard>
                              <Storyboard>
                                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.1"/>
                                <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.1"/>
                              </Storyboard>
                            </BeginStoryboard>
                          </Trigger.ExitActions>
                        </Trigger>
                        <Trigger Property="IsEnabled" Value="False">
                          <Setter TargetName="BtnRoot" Property="Opacity" Value="0.45"/>
                        </Trigger>
                        <!-- переключение состояний через Tag -->
                        <Trigger Property="Tag" Value="On">
                          <Trigger.EnterActions>
                            <BeginStoryboard>
                              <Storyboard>
                                <DoubleAnimation Storyboard.TargetName="bgOff" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.16"/>
                                <DoubleAnimation Storyboard.TargetName="bgOn" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.16"/>
                                <DoubleAnimation Storyboard.TargetName="onGlow" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.16"/>
                              </Storyboard>
                            </BeginStoryboard>
                          </Trigger.EnterActions>
                          <Trigger.ExitActions>
                            <BeginStoryboard>
                              <Storyboard>
                                <DoubleAnimation Storyboard.TargetName="bgOff" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.16"/>
                                <DoubleAnimation Storyboard.TargetName="bgOn" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.16"/>
                                <DoubleAnimation Storyboard.TargetName="onGlow" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.16"/>
                              </Storyboard>
                            </BeginStoryboard>
                          </Trigger.ExitActions>
                        </Trigger>
                      </ControlTemplate.Triggers>
                    </ControlTemplate>
                  </Button.Template>
                </Button>
              </Grid>

              <TextBlock Name="StateTitle" Text="ВЫКЛЮЧЕНО" FontSize="13" FontWeight="Bold"
                         Foreground="{StaticResource TextDim}" Margin="0,18,0,0" HorizontalAlignment="Center"/>
              <TextBlock Name="StateSub" Text="Нажмите кнопку, чтобы включить" FontSize="12"
                         Foreground="{StaticResource TextMuted}" Margin="0,7,0,0" HorizontalAlignment="Center"/>

              <Border Name="BusyBar" Style="{StaticResource ShimmerBar}" Width="220" Height="4"
                      Margin="0,16,0,0" Visibility="Collapsed">
                <Border Name="BusyShimmer" Width="110" Height="4" HorizontalAlignment="Left" CornerRadius="2"
                        Background="{StaticResource Accent}">
                  <Border.RenderTransform>
                    <TranslateTransform X="-110"/>
                  </Border.RenderTransform>
                </Border>
              </Border>
              <TextBlock Name="BusyText" Text="" FontSize="11" Foreground="{StaticResource TextDim}"
                         Margin="0,10,0,0" HorizontalAlignment="Center" TextWrapping="Wrap" MaxWidth="300" TextAlignment="Center"/>
            </StackPanel>
          </Border>

          <!-- правая колонка -->
          <Grid Grid.Column="2">
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="16"/>
              <RowDefinition Height="*"/>
            </Grid.RowDefinitions>

            <!-- Wi-Fi -->
            <Border Name="CardWifi" Grid.Row="0" CornerRadius="22" Background="{StaticResource CardBg2}"
                    BorderBrush="{StaticResource CardBorder}" BorderThickness="1" Padding="22,18,22,18" Opacity="0"
                    CacheMode="BitmapCache" RenderTransformOrigin="0.5,0.5">
              <Border.Effect>
                <DropShadowEffect Color="#000000" BlurRadius="16" ShadowDepth="4" Direction="270" Opacity="0.4"/>
              </Border.Effect>
              <Border.RenderTransform>
                <TransformGroup>
                  <ScaleTransform x:Name="CardWifiScale" ScaleX="1" ScaleY="1"/>
                  <TranslateTransform Y="18"/>
                </TransformGroup>
              </Border.RenderTransform>
              <Border.Triggers>
                <EventTrigger RoutedEvent="MouseEnter">
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="CardWifiScale" Storyboard.TargetProperty="ScaleX" To="1.012" Duration="0:0:0.16">
                        <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                      </DoubleAnimation>
                      <DoubleAnimation Storyboard.TargetName="CardWifiScale" Storyboard.TargetProperty="ScaleY" To="1.012" Duration="0:0:0.16">
                        <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                      </DoubleAnimation>
                    </Storyboard>
                  </BeginStoryboard>
                </EventTrigger>
                <EventTrigger RoutedEvent="MouseLeave">
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="CardWifiScale" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.2">
                        <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                      </DoubleAnimation>
                      <DoubleAnimation Storyboard.TargetName="CardWifiScale" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.2">
                        <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                      </DoubleAnimation>
                    </Storyboard>
                  </BeginStoryboard>
                </EventTrigger>
              </Border.Triggers>
              <StackPanel>
                <Grid>
                  <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                    <TextBlock Text="&#xE701;" FontFamily="Segoe Fluent Icons" FontSize="13" Foreground="#A1A1A1" VerticalAlignment="Center" Margin="0,0,8,0"/>
                    <TextBlock Text="WI-FI ДЛЯ ТЕЛЕВИЗОРА" FontSize="10" FontWeight="Bold"
                               Foreground="{StaticResource TextMuted}" VerticalAlignment="Center"/>
                  </StackPanel>
                  <Border Name="WifiChip" HorizontalAlignment="Right" CornerRadius="9" Background="#12241D"
                          BorderBrush="#1F3D31" BorderThickness="1" Padding="10,4">
                    <StackPanel Orientation="Horizontal">
                      <Ellipse Name="WifiChipDot" Width="6" Height="6" Fill="{StaticResource Green}" VerticalAlignment="Center"/>
                      <TextBlock Name="WifiChipText" Text="ГОТОВО" FontSize="9.5" FontWeight="SemiBold"
                                 Foreground="{StaticResource Green}" Margin="6,0,0,0" VerticalAlignment="Center"/>
                    </StackPanel>
                  </Border>
                </Grid>

                <TextBlock Name="SsidText" Text="Aegis TV" FontSize="25" FontWeight="SemiBold"
                           Foreground="{StaticResource TextMain}" Margin="0,12,0,0" TextTrimming="CharacterEllipsis"/>

                <Grid Margin="0,10,0,0">
                  <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                    <TextBlock Text="Пароль" FontSize="12" Foreground="{StaticResource TextMuted}" VerticalAlignment="Center"/>
                    <TextBlock Name="PassText" Text="ChangeMe-1234" FontFamily="Consolas" FontSize="15" FontWeight="Bold"
                               Foreground="#E5E5E5" Margin="12,0,0,0" VerticalAlignment="Center"/>
                  </StackPanel>
                  <Button Name="BtnCopy" Style="{StaticResource SmallGhost}" Content="Копировать" HorizontalAlignment="Right"/>
                </Grid>

                <TextBlock Text="Подключите телевизор к этой сети — прокси и DNS не нужны."
                           FontSize="10.5" Foreground="{StaticResource TextMuted}" Margin="0,10,0,0" TextWrapping="Wrap"/>
              </StackPanel>
            </Border>

            <!-- состояние -->
            <Border Name="CardStatus" Grid.Row="2" CornerRadius="22" Background="{StaticResource CardBg2}"
                    BorderBrush="{StaticResource CardBorder}" BorderThickness="1" Padding="22,17,22,15" Opacity="0"
                    CacheMode="BitmapCache" RenderTransformOrigin="0.5,0.5">
              <Border.Effect>
                <DropShadowEffect Color="#000000" BlurRadius="16" ShadowDepth="4" Direction="270" Opacity="0.4"/>
              </Border.Effect>
              <Border.RenderTransform>
                <TransformGroup>
                  <ScaleTransform x:Name="CardStatusScale" ScaleX="1" ScaleY="1"/>
                  <TranslateTransform Y="18"/>
                </TransformGroup>
              </Border.RenderTransform>
              <Border.Triggers>
                <EventTrigger RoutedEvent="MouseEnter">
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="CardStatusScale" Storyboard.TargetProperty="ScaleX" To="1.012" Duration="0:0:0.16">
                        <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                      </DoubleAnimation>
                      <DoubleAnimation Storyboard.TargetName="CardStatusScale" Storyboard.TargetProperty="ScaleY" To="1.012" Duration="0:0:0.16">
                        <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                      </DoubleAnimation>
                    </Storyboard>
                  </BeginStoryboard>
                </EventTrigger>
                <EventTrigger RoutedEvent="MouseLeave">
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="CardStatusScale" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.2">
                        <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                      </DoubleAnimation>
                      <DoubleAnimation Storyboard.TargetName="CardStatusScale" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.2">
                        <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                      </DoubleAnimation>
                    </Storyboard>
                  </BeginStoryboard>
                </EventTrigger>
              </Border.Triggers>
              <StackPanel>
                <TextBlock Text="СОСТОЯНИЕ" FontSize="10" FontWeight="Bold" Foreground="{StaticResource TextMuted}"/>

                <Grid Margin="0,12,0,0">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <Ellipse Name="DotVpn" Width="8" Height="8" Fill="{StaticResource GrayDot}" VerticalAlignment="Center"/>
                  <TextBlock Grid.Column="1" Text="VPN (SOCKS)" FontSize="12.5" Foreground="{StaticResource TextDim}" Margin="10,0,0,0" VerticalAlignment="Center"/>
                  <TextBlock Name="ValVpn" Grid.Column="2" Text="—" FontSize="12.5" Foreground="{StaticResource TextMain}" VerticalAlignment="Center"/>
                </Grid>

                <Grid Margin="0,10,0,0">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <Ellipse Name="DotTun" Width="8" Height="8" Fill="{StaticResource GrayDot}" VerticalAlignment="Center"/>
                  <TextBlock Grid.Column="1" Text="Туннель sing-box" FontSize="12.5" Foreground="{StaticResource TextDim}" Margin="10,0,0,0" VerticalAlignment="Center"/>
                  <TextBlock Name="ValTun" Grid.Column="2" Text="—" FontSize="12.5" Foreground="{StaticResource TextMain}" VerticalAlignment="Center"/>
                </Grid>

                <Grid Margin="0,10,0,0">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <Ellipse Name="DotRoutes" Width="8" Height="8" Fill="{StaticResource GrayDot}" VerticalAlignment="Center"/>
                  <TextBlock Grid.Column="1" Text="Маршруты Google / YouTube" FontSize="12.5" Foreground="{StaticResource TextDim}" Margin="10,0,0,0" VerticalAlignment="Center"/>
                  <TextBlock Name="ValRoutes" Grid.Column="2" Text="—" FontSize="12.5" Foreground="{StaticResource TextMain}" VerticalAlignment="Center"/>
                </Grid>

                <Grid Margin="0,10,0,0">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <Ellipse Name="DotClients" Width="8" Height="8" Fill="{StaticResource GrayDot}" VerticalAlignment="Center"/>
                  <TextBlock Grid.Column="1" Text="Клиентов Wi-Fi" FontSize="12.5" Foreground="{StaticResource TextDim}" Margin="10,0,0,0" VerticalAlignment="Center"/>
                  <TextBlock Name="ValClients" Grid.Column="2" Text="0" FontSize="12.5" Foreground="{StaticResource TextMain}" VerticalAlignment="Center"/>
                </Grid>

                <Border Height="1" Background="#262626" Margin="0,13,0,9"/>

                <TextBlock Name="HealthText" Text="Шлюз не запущен" FontSize="10.5" Foreground="{StaticResource TextMuted}"
                           TextWrapping="Wrap"/>
              </StackPanel>
            </Border>
          </Grid>
        </Grid>

        <!-- ===== нижняя панель ===== -->
        <Grid Grid.Row="2" Margin="26,0,26,0">
          <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
            <Button Name="BtnRefresh" Style="{StaticResource GhostButton}" Margin="0,0,10,0">
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="&#xE72C;" FontFamily="Segoe Fluent Icons" FontSize="13" Foreground="#D4D4D4" VerticalAlignment="Center" Margin="0,0,9,0"/>
                <TextBlock Text="Обновить" VerticalAlignment="Center"/>
              </StackPanel>
            </Button>
            <Button Name="BtnGuide" Style="{StaticResource GhostButton}" Margin="0,0,10,0">
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="&#xE897;" FontFamily="Segoe Fluent Icons" FontSize="13" Foreground="#D4D4D4" VerticalAlignment="Center" Margin="0,0,9,0"/>
                <TextBlock Text="Инструкция" VerticalAlignment="Center"/>
              </StackPanel>
            </Button>
            <Button Name="BtnOffAll" Style="{StaticResource GhostButton}">
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="&#xE7E8;" FontFamily="Segoe Fluent Icons" FontSize="13" Foreground="{StaticResource Red}" VerticalAlignment="Center" Margin="0,0,9,0"/>
                <TextBlock Text="Выключить всё" VerticalAlignment="Center" Foreground="#FFB3B4"/>
              </StackPanel>
            </Button>
          </StackPanel>

          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
            <TextBlock Text="by trofimchevv" FontSize="10" Foreground="#525252" VerticalAlignment="Center"/>
          </StackPanel>
        </Grid>

        <!-- ===== пилюля: найден конфликт (zapret) ===== -->
        <Border Name="PillHost" Grid.RowSpan="3" HorizontalAlignment="Center" VerticalAlignment="Bottom"
                Margin="0,0,0,78" Visibility="Collapsed" Opacity="0" Background="Transparent">
          <Border.Effect>
            <DropShadowEffect x:Name="PillGlow" Color="#FF6466" BlurRadius="18" ShadowDepth="0" Opacity="0.4"/>
          </Border.Effect>
          <Button Name="PillConflict" Cursor="Hand" Focusable="False"
                  ToolTip="Останавливает zapret — он перехватывает трафик и рвёт VPN-туннель. Happ, TgWsProxy и WARP не трогаются.">
          <Button.RenderTransform>
            <TranslateTransform x:Name="PillSlide" Y="18"/>
          </Button.RenderTransform>
          <Button.Template>
            <ControlTemplate TargetType="Button">
              <Grid RenderTransformOrigin="0.5,0.5">
                <Grid.RenderTransform>
                  <ScaleTransform x:Name="psc" ScaleX="1" ScaleY="1"/>
                </Grid.RenderTransform>
                <Border Name="pglow" CornerRadius="21" Background="#66FF6466" Opacity="0.35">
                  <Border.Effect>
                    <DropShadowEffect Color="#FF6466" BlurRadius="18" ShadowDepth="0" Opacity="0.55"/>
                  </Border.Effect>
                </Border>
                <Border CornerRadius="19" BorderThickness="1" BorderBrush="#59FF6466">
                  <Border.Background>
                    <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                      <GradientStop Color="#2A1415" Offset="0"/>
                      <GradientStop Color="#1E0F10" Offset="1"/>
                    </LinearGradientBrush>
                  </Border.Background>
                  <StackPanel Orientation="Horizontal" Margin="8">
                    <Border Width="30" Height="30" CornerRadius="15" Background="#33FF6466" VerticalAlignment="Center">
                      <TextBlock Text="&#xE7BA;" FontFamily="Segoe Fluent Icons" FontSize="13" Foreground="#FF9A9B"
                                 HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                    <TextBlock Name="PillText" Text="zapret рвёт VPN" FontSize="12.5" Foreground="#FFDADA"
                               VerticalAlignment="Center" Margin="11,0,0,0"/>
                    <Border x:Name="killChip" CornerRadius="13" Background="#E5484D" Padding="14,7" Margin="12,0,4,0" VerticalAlignment="Center">
                      <TextBlock Text="УБИТЬ" FontSize="11.5" FontWeight="Bold" Foreground="White"/>
                    </Border>
                  </StackPanel>
                </Border>
              </Grid>
              <ControlTemplate.Triggers>
                <Trigger Property="IsMouseOver" Value="True">
                  <Trigger.EnterActions>
                    <BeginStoryboard>
                      <Storyboard>
                        <DoubleAnimation Storyboard.TargetName="psc" Storyboard.TargetProperty="ScaleX" To="1.03" Duration="0:0:0.15"/>
                        <DoubleAnimation Storyboard.TargetName="psc" Storyboard.TargetProperty="ScaleY" To="1.03" Duration="0:0:0.15"/>
                        <DoubleAnimation Storyboard.TargetName="pglow" Storyboard.TargetProperty="Opacity" To="0.8" Duration="0:0:0.15"/>
                      </Storyboard>
                    </BeginStoryboard>
                  </Trigger.EnterActions>
                  <Trigger.ExitActions>
                    <BeginStoryboard>
                      <Storyboard>
                        <DoubleAnimation Storyboard.TargetName="psc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.2"/>
                        <DoubleAnimation Storyboard.TargetName="psc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.2"/>
                        <DoubleAnimation Storyboard.TargetName="pglow" Storyboard.TargetProperty="Opacity" To="0.35" Duration="0:0:0.2"/>
                      </Storyboard>
                    </BeginStoryboard>
                  </Trigger.ExitActions>
                </Trigger>
                <Trigger Property="IsPressed" Value="True">
                  <Trigger.EnterActions>
                    <BeginStoryboard>
                      <Storyboard>
                        <DoubleAnimation Storyboard.TargetName="psc" Storyboard.TargetProperty="ScaleX" To="0.97" Duration="0:0:0.07"/>
                        <DoubleAnimation Storyboard.TargetName="psc" Storyboard.TargetProperty="ScaleY" To="0.97" Duration="0:0:0.07"/>
                      </Storyboard>
                    </BeginStoryboard>
                  </Trigger.EnterActions>
                  <Trigger.ExitActions>
                    <BeginStoryboard>
                      <Storyboard>
                        <DoubleAnimation Storyboard.TargetName="psc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.12"/>
                        <DoubleAnimation Storyboard.TargetName="psc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.12"/>
                      </Storyboard>
                    </BeginStoryboard>
                  </Trigger.ExitActions>
                </Trigger>
              </ControlTemplate.Triggers>
            </ControlTemplate>
          </Button.Template>
          </Button>
        </Border>

        <!-- ===== уведомление ===== -->
        <Border Name="Toast" Grid.RowSpan="3" HorizontalAlignment="Center" VerticalAlignment="Bottom"
                Margin="0,0,0,80" CornerRadius="13" Background="#1C1C1C" BorderBrush="#2E2E2E"
                BorderThickness="1" Padding="18,10" Visibility="Collapsed" Opacity="0"
                CacheMode="BitmapCache">
          <Border.RenderTransform>
            <TranslateTransform Y="14"/>
          </Border.RenderTransform>
          <StackPanel Orientation="Horizontal">
            <TextBlock Name="ToastIcon" Text="&#xE897;" FontFamily="Segoe Fluent Icons" FontSize="13"
                       Foreground="{StaticResource Green}" VerticalAlignment="Center" Margin="0,0,9,0"/>
            <TextBlock Name="ToastText" Text="" FontSize="11.5" Foreground="#E5E5E5" VerticalAlignment="Center"/>
          </StackPanel>
        </Border>

        <!-- ===== настройки ===== -->
        <Grid Name="SettingsOverlay" Grid.RowSpan="3" Visibility="Collapsed" Background="#B3000000" Opacity="0"
              shell:WindowChrome.IsHitTestVisibleInChrome="True">
          <Border Name="SettingsPanel" Width="392" HorizontalAlignment="Right" CornerRadius="20,0,0,20"
                  Background="#141414" BorderBrush="#1AFFFFFF" BorderThickness="1" Margin="0,-16,-16,-16" Padding="28,30,28,26">
            <Border.RenderTransform>
              <TranslateTransform X="420"/>
            </Border.RenderTransform>
            <Grid>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>

              <Grid>
                <StackPanel>
                  <TextBlock Text="Настройки" FontSize="19" FontWeight="SemiBold" Foreground="{StaticResource TextMain}"/>
                  <TextBlock Name="SettingsProfileCaption" Text="Aegis TV" FontSize="11" Foreground="{StaticResource TextMuted}" Margin="0,3,0,0"/>
                </StackPanel>
                <Button Name="BtnCloseSettings" Style="{StaticResource TitleBtn}" Content="&#xE8BB;" HorizontalAlignment="Right" VerticalAlignment="Top"/>
              </Grid>

              <ScrollViewer Grid.Row="1" Margin="0,26,0,0" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel>
                <TextBlock Text="Название профиля" FontSize="11" Foreground="{StaticResource TextMuted}" Margin="2,0,0,6"/>
                <Border Height="42" CornerRadius="10" Background="#0A0A0A" BorderBrush="#26FFFFFF" BorderThickness="1">
                  <TextBox Name="ProfileBox" Style="{StaticResource FieldBox}"/>
                </Border>
                <TextBlock Text="Имя Wi-Fi для телевизора (SSID)" FontSize="11" Foreground="{StaticResource TextMuted}" Margin="2,18,0,6"/>
                <Border Height="42" CornerRadius="10" Background="#0A0A0A" BorderBrush="#26FFFFFF" BorderThickness="1">
                  <TextBox Name="SsidBox" Style="{StaticResource FieldBox}" MaxLength="32"/>
                </Border>
                <TextBlock Text="Пароль Wi-Fi (минимум 8 символов)" FontSize="11" Foreground="{StaticResource TextMuted}" Margin="2,18,0,6"/>
                <Border Height="42" CornerRadius="10" Background="#0A0A0A" BorderBrush="#26FFFFFF" BorderThickness="1">
                  <TextBox Name="PassBox" Style="{StaticResource FieldBox}" MaxLength="63"/>
                </Border>
                <TextBlock Text="Меняется только сеть для телевизора. Остальной интернет не затрагивается."
                           FontSize="10.5" Foreground="{StaticResource TextMuted}" TextWrapping="Wrap" Margin="2,16,0,0"/>

                <TextBlock Text="ТЕМА ФОНА" FontSize="10" FontWeight="Bold" Foreground="{StaticResource TextMuted}"
                           Margin="2,24,0,8"/>
                <WrapPanel Name="ThemeButtons" Margin="2,0,0,0">
                  <Button Name="BtnThemeStars" Style="{StaticResource SegmentBtn}" Content="Звёзды" Tag="stars" Margin="0,0,4,4"/>
                  <Button Name="BtnThemeForest" Style="{StaticResource SegmentBtn}" Content="Лес" Tag="forest" Margin="0,0,4,4"/>
                  <Button Name="BtnThemeOcean" Style="{StaticResource SegmentBtn}" Content="Океан" Tag="ocean" Margin="0,0,4,4"/>
                  <Button Name="BtnThemeAurora" Style="{StaticResource SegmentBtn}" Content="Сияние" Tag="aurora" Margin="0,0,4,4"/>
                  <Button Name="BtnThemeEmbers" Style="{StaticResource SegmentBtn}" Content="Угли" Tag="embers" Margin="0,0,4,4"/>
                  <Button Name="BtnThemeRain" Style="{StaticResource SegmentBtn}" Content="Дождь" Tag="rain" Margin="0,0,4,4"/>
                </WrapPanel>

                <StackPanel Name="StarsModeGroup">
                  <TextBlock Text="РЕЖИМ" FontSize="10" FontWeight="Bold" Foreground="{StaticResource TextMuted}"
                             Margin="2,14,0,8"/>
                  <Border CornerRadius="10" Background="#0A0A0A" BorderBrush="#1AFFFFFF" BorderThickness="1"
                          HorizontalAlignment="Left" Padding="4">
                    <StackPanel Orientation="Horizontal">
                      <Button Name="BtnStarsStatic" Style="{StaticResource SegmentBtn}" Content="Статика" Margin="0,0,4,0"/>
                      <Button Name="BtnStarsAnim" Style="{StaticResource SegmentBtn}" Content="Анимация"/>
                    </StackPanel>
                  </Border>
                </StackPanel>
                <TextBlock Name="ThemeHint" Text="«В пропасть» — звёзды улетают в глубину и гаснут к центру."
                           FontSize="10.5" Foreground="{StaticResource TextMuted}" TextWrapping="Wrap" Margin="2,10,0,0"/>

                <Button Name="BtnRestartSettings" Style="{StaticResource GhostLink}" HorizontalAlignment="Left" Margin="2,18,0,0"
                        ToolTip="Выключить всё (VPN + Wi-Fi) и поднять шлюз заново с нуля. Помогает, если телевизор потерял сеть или YouTube показывает ошибку.">
                  <StackPanel Orientation="Horizontal">
                    <TextBlock Text="&#xE72C;" FontFamily="Segoe Fluent Icons" FontSize="12" VerticalAlignment="Center" Margin="0,0,8,0"/>
                    <TextBlock Text="Перезапустить всё" VerticalAlignment="Center"/>
                  </StackPanel>
                </Button>

                <Button Name="BtnOpenLogs" Style="{StaticResource GhostLink}" HorizontalAlignment="Left" Margin="2,8,0,0"
                        ToolTip="Открыть папку с логами для диагностики проблем.">
                  <StackPanel Orientation="Horizontal">
                    <TextBlock Text="&#xE8A5;" FontFamily="Segoe Fluent Icons" FontSize="12" VerticalAlignment="Center" Margin="0,0,8,0"/>
                    <TextBlock Text="Открыть логи" VerticalAlignment="Center"/>
                  </StackPanel>
                </Button>

                <Button Name="BtnTestConnection" Style="{StaticResource GhostLink}" HorizontalAlignment="Left" Margin="2,8,0,0"
                        ToolTip="Проверить подключение к YouTube через VPN.">
                  <StackPanel Orientation="Horizontal">
                    <TextBlock Text="&#xE774;" FontFamily="Segoe Fluent Icons" FontSize="12" VerticalAlignment="Center" Margin="0,0,8,0"/>
                    <TextBlock Text="Проверить YouTube" VerticalAlignment="Center"/>
                  </StackPanel>
                </Button>
                </StackPanel>
              </ScrollViewer>

              <Grid Grid.Row="2" Margin="0,24,0,0">
                <Button Name="BtnCancelSettings" Style="{StaticResource GhostButton}" Content="Отмена" HorizontalAlignment="Left"/>
                <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                  <Button Name="BtnSaveSettings" Style="{StaticResource PrimaryButton}" Width="150" Height="42" Content="Сохранить"/>
                </StackPanel>
              </Grid>
            </Grid>
          </Border>
        </Grid>
      </Grid>
    </Grid>
  </Border>
  </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $Xaml
$Window = [Windows.Markup.XamlReader]::Load($reader)
Write-GLog 'xaml loaded'

# Freeze статические кисти для производительности
try {
    foreach ($key in @('Accent', 'GhostBg', 'WindowBg', 'CardBg', 'CardBg2', 'CardBorder', 'TextMain', 'TextDim', 'TextMuted', 'Green', 'Red', 'Amber', 'GrayDot')) {
        $brush = $Window.FindResource($key)
        if ($brush -and $brush.CanFreeze) { $brush.Freeze() }
    }
    Write-GLog 'brushes frozen'
} catch { Write-GLog ('freeze error: ' + $_.Exception.Message) }

if ($Validate) {
    'XAML OK'
    $Window.Close()
    exit 0
}

# иконка окна
try {
    if (Test-Path $IconPath) {
        $Window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]($IconPath))
        Write-GLog 'window icon loaded'
    } else {
        Write-GLog ('window icon missing: ' + $IconPath)
    }
} catch { Write-GLog ('icon load: ' + $_.Exception.Message) }

# ---------- состояние ----------
function Test-TcpPort {
    param([string]$Address, [int]$Port)
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $t = $c.ConnectAsync($Address, $Port)
        if ($t.Wait(300) -and $c.Connected) { return $true }
    } catch { }
    finally { $c.Close() }
    return $false
}

$script:TetherReady = $false
function Initialize-Tethering {
    if ($script:TetherReady) { return }
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction SilentlyContinue
        [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null
        $script:TetherReady = $true
    } catch { }
}

function Get-State {
    $s = [ordered]@{
        Hotspot = $false; Alias = ''; Clients = 0
        Ssid = $script:SettingsData.ssid; Pass = $script:SettingsData.password
        Vpn = $false; Port = 0
        Tun = $false; TunStatus = 'нет'
        Routes = 0; Connected = $false
    }

    $addr = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq '192.168.137.1' } | Select-Object -First 1
    if ($addr) { $s.Hotspot = $true; $s.Alias = $addr.InterfaceAlias }

    try {
        Initialize-Tethering
        $conn = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
        if ($conn) {
            $tm = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($conn)
            $cfg = $tm.GetCurrentAccessPointConfiguration()
            $s.Ssid = [string]$cfg.Ssid
            $s.Pass = [string]$cfg.Passphrase
            $s.Clients = [int]$tm.ClientCount
            if ([string]$tm.TetheringOperationalState -eq 'On') { $s.Hotspot = $true }
        }
    } catch { }

    foreach ($p in @(10808, 1080)) {
        if (Test-TcpPort -Address '127.0.0.1' -Port $p) { $s.Vpn = $true; $s.Port = $p; break }
    }

    $ad = Get-NetAdapter -Name 'AegisTvTun' -ErrorAction SilentlyContinue
    if ($ad) {
        $s.Tun = ($ad.Status -eq 'Up')
        $s.TunStatus = [string]$ad.Status
    }

    $s.Routes = @(Get-NetRoute -InterfaceAlias 'AegisTvTun' -ErrorAction SilentlyContinue |
        Where-Object { $Targets -contains $_.DestinationPrefix }).Count

    $s.Connected = ($s.Hotspot -and $s.Vpn -and $s.Tun -and ($s.Routes -gt 0))
    return $s
}

function Set-Dot {
    param($Dot, [string]$ColorKey)
    $brush = $Window.FindResource($ColorKey)
    if (-not $Dot.Fill.Equals($brush)) {
        $Dot.Fill = $brush
        # pulse animation on state change
        try {
            $pulse = New-Object System.Windows.Media.Animation.DoubleAnimationUsingKeyFrames
            $k1 = New-Object System.Windows.Media.Animation.EasingDoubleKeyFrame
            $k1.KeyTime = [System.Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds(0))
            $k1.Value = 1.0
            $k2 = New-Object System.Windows.Media.Animation.EasingDoubleKeyFrame
            $k2.KeyTime = [System.Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds(120))
            $k2.Value = 1.8
            $k2.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
            $k3 = New-Object System.Windows.Media.Animation.EasingDoubleKeyFrame
            $k3.KeyTime = [System.Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds(400))
            $k3.Value = 1.0
            $k3.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
            [void]$pulse.KeyFrames.Add($k1)
            [void]$pulse.KeyFrames.Add($k2)
            [void]$pulse.KeyFrames.Add($k3)
            if (-not $Dot.RenderTransform -or $Dot.RenderTransform.GetType().Name -eq 'MatrixTransform') {
                $st = New-Object System.Windows.Media.ScaleTransform(1, 1)
                $Dot.RenderTransformOrigin = New-Object System.Windows.Point(0.5, 0.5)
                $Dot.RenderTransform = $st
            }
            $Dot.RenderTransform.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $pulse)
            $Dot.RenderTransform.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $pulse)
        } catch { }
    }
}
# перерисовка дорогих теней происходит при ЛЮБОМ присваивании Text/Foreground,
# поэтому пишем только если значение реально изменилось (анти-лаг)
function Set-Text {
    param($El, [string]$Value)
    if ($El.Text -cne $Value) { $El.Text = $Value }
}
function Set-Brush {
    param($El, $Brush)
    if ($El.Foreground -ne $Brush) { $El.Foreground = $Brush }
}
function Set-Fill {
    param($El, $Brush)
    if ($El.Fill -ne $Brush) { $El.Fill = $Brush }
}

# ---------- анимации ----------
$script:OrbitStarted = $false
$script:BusyAnim = $null
$script:BreatheStarted = $false
$script:StarsTwinkle = $false
$script:StarMode = 'anim'
$script:StarTimer = $null
$script:StarList = $null
$script:StarRandom = $null

# --- звёздное поле: статика или «в пропасть» (перспективный отлёт в глубину) ---
function New-StarShape {
    $e = New-Object System.Windows.Shapes.Ellipse
    $e.Width = 7; $e.Height = 7
    $e.HorizontalAlignment = 'Left'; $e.VerticalAlignment = 'Top'
    $b = New-Object System.Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#FFFFFF'))
    $b.Freeze()
    $e.Fill = $b
    $st = New-Object System.Windows.Media.ScaleTransform
    $st.CenterX = 3.5; $st.CenterY = 3.5
    $tt = New-Object System.Windows.Media.TranslateTransform
    $tg = New-Object System.Windows.Media.TransformGroup
    [void]$tg.Children.Add($st); [void]$tg.Children.Add($tt)
    $e.RenderTransform = $tg
    return @{ Shape = $e; Scale = $st; Move = $tt; X = 0.0; Y = 0.0; Z = 1.0; Speed = 0.35; Base = 3.0 }
}

function Reset-Star {
    param($s, [bool]$Initial)
    $rnd = $script:StarRandom
    # направление — кольцо вокруг центра, чтобы центр не забивался точками
    $ang = $rnd.NextDouble() * [Math]::PI * 2
    $rad = 0.16 + $rnd.NextDouble() * 0.95
    $s.X = [Math]::Cos($ang) * $rad
    $s.Y = [Math]::Sin($ang) * $rad * 0.85
    $s.Speed = 0.16 + $rnd.NextDouble() * 0.35
    $s.Base = 1.7 + $rnd.NextDouble() * 1.8
    if ($Initial) { $s.Z = 0.9 + $rnd.NextDouble() * 2.1 } else { $s.Z = 0.9 + $rnd.NextDouble() * 0.3 }
}

function Place-Star {
    param($s, [double]$cx, [double]$cy, [double]$spread)
    $z = [Math]::Max($s.Z, 0.28)
    $s.Move.X = $cx + ($s.X / $z) * $spread
    $s.Move.Y = $cy + ($s.Y / $z) * $spread
    $scale = [Math]::Min(0.95, $s.Base / $z)
    $s.Scale.ScaleX = $scale; $s.Scale.ScaleY = $scale
    $s.Shape.Opacity = [Math]::Max(0.04, [Math]::Min(0.38, 0.62 / $z))
}

function Apply-Stars {
    $canvas = $Window.FindName('StarField')
    if (-not $canvas -or -not $script:StarList) { return }
    $w = $Window.ActualWidth; if ($w -le 0) { $w = 980 }
    $h = $Window.ActualHeight; if ($h -le 0) { $h = 730 }
    $cx = $w / 2; $cy = $h * 0.46
    $spread = [Math]::Min($w, $h) * 0.72
    foreach ($s in $script:StarList) { Place-Star $s $cx $cy $spread }
}

function Initialize-Stars {
    $canvas = $Window.FindName('StarField')
    if (-not $canvas) { return }
    if ($canvas.Children.Count -gt 0) { return }
    $canvas.ClipToBounds = $true
    # BitmapCache здесь только вредил: звёзды двигаются каждый кадр, и кэш
    # приходилось растрировать заново — лишняя нагрузка и лаги при переносе.
    $script:StarRandom = New-Object System.Random(20261112)
    $script:StarList = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt 36; $i++) {
        $s = New-StarShape
        Reset-Star $s $true
        [void]$script:StarList.Add($s)
        [void]$canvas.Children.Add($s.Shape)
    }
    Apply-Stars
}

function Stop-StarAnim {
    if ($script:StarTimer) { $script:StarTimer.Stop() }
}

function Start-StarAnim {
    if ($script:StarMode -ne 'anim') { return }
    if (-not $script:StarList) { return }
    if ($script:StarTimer) { $script:StarTimer.Start(); return }
    $script:StarTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:StarTimer.Interval = [TimeSpan]::FromMilliseconds(42)
    $script:StarTimer.Add_Tick({
        try {
            if (-not $Window.IsVisible) { return }
            $w = $Window.ActualWidth; $h = $Window.ActualHeight
            if ($w -le 0) { return }
            $cx = $w / 2; $cy = $h * 0.46
            $spread = [Math]::Min($w, $h) * 0.72
            $dt = 0.042
            foreach ($s in $script:StarList) {
                $s.Z += $s.Speed * $dt
                if ($s.Z -gt 3.6) { Reset-Star $s $false }
                Place-Star $s $cx $cy $spread
            }
        } catch { }
    })
    $script:StarTimer.Start()
}

# медленное «дыхание» всего звёздного поля — одна дешёвая анимация
function Start-StarTwinkle {
    if ($script:StarsTwinkle) { return }
    $canvas = $Window.FindName('StarField')
    if (-not $canvas) { return }
    $script:StarsTwinkle = $true
    $a = New-Object System.Windows.Media.Animation.DoubleAnimation
    $a.From = 0.65; $a.To = 1.0
    $a.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(5000))
    $a.AutoReverse = $true
    $a.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $a.EasingFunction = New-Object System.Windows.Media.Animation.SineEase
    $canvas.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $a)
}

function Set-StarsMode {
    param([string]$Mode, [switch]$Persist)
    if ($Mode -ne 'static' -and $Mode -ne 'anim') { return }
    $script:StarMode = $Mode
    Stop-StarAnim
    if ($Mode -eq 'anim') { Start-StarAnim } else { Apply-Stars }

    $st = $Window.FindName('BtnStarsStatic')
    $an = $Window.FindName('BtnStarsAnim')
    $activeBg = New-Object System.Windows.Media.SolidColorBrush (([Windows.Media.ColorConverter]::ConvertFromString('#262626')))
    $activeFg = $Window.FindResource('TextMain')
    $idleBg = New-Object System.Windows.Media.SolidColorBrush (([Windows.Media.ColorConverter]::ConvertFromString('#00141414')))
    $idleFg = $Window.FindResource('TextMuted')
    if ($Mode -eq 'static') {
        $st.Background = $activeBg; $st.Foreground = $activeFg
        $an.Background = $idleBg; $an.Foreground = $idleFg
    } else {
        $an.Background = $activeBg; $an.Foreground = $activeFg
        $st.Background = $idleBg; $st.Foreground = $idleFg
    }
    if ($Persist) {
        Save-Settings -ProfileName $script:SettingsData.profileName -Ssid $script:SettingsData.ssid -Password $script:SettingsData.password -Stars $Mode
    }
}

# ---------- анимированные темы фона ----------
# Все темы, кроме «Звёзд», рисуются на отдельном Canvas (ThemeField) простыми
# фигурами и двигаются одним DispatcherTimer. Никаких тяжёлых эффектов — тема
# не должна мешать переносу окна и игре.
$script:ActiveTheme = 'stars'
$script:ThemeTimer = $null
$script:ThemeParts = $null
$script:ThemeT = 0.0
$script:ThemeRandom = $null

function New-FxBrush {
    param([string]$Hex)
    $b = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($Hex))
    $b.Freeze()
    return $b
}

function New-FxColor {
    param([string]$Hex)
    return [System.Windows.Media.ColorConverter]::ConvertFromString($Hex)
}

function Get-FxSize {
    $w = $Window.ActualWidth; if ($w -le 0) { $w = 980 }
    $h = $Window.ActualHeight; if ($h -le 0) { $h = 730 }
    return @($w, $h)
}

function Add-FxPoint {
    param($Poly, [double]$X, [double]$Y)
    $pt = New-Object System.Windows.Point
    $pt.X = $X; $pt.Y = $Y
    [void]$Poly.Points.Add($pt)
}

function Add-FxGlow {
    param($Canvas, [double]$X, [double]$Y, [double]$W, [double]$H, [string]$Hex, [double]$Opacity = 0.6)
    $e = New-Object System.Windows.Shapes.Ellipse
    $e.Width = $W; $e.Height = $H
    $c = New-FxColor $Hex
    $g = New-Object System.Windows.Media.RadialGradientBrush
    $s1 = New-Object System.Windows.Media.GradientStop
    $s1.Color = $c; $s1.Offset = 0
    $s2 = New-Object System.Windows.Media.GradientStop
    $s2.Color = [System.Windows.Media.Color]::FromArgb(0, $c.R, $c.G, $c.B); $s2.Offset = 1
    [void]$g.GradientStops.Add($s1)
    [void]$g.GradientStops.Add($s2)
    $g.Freeze()
    $e.Fill = $g
    $e.Opacity = $Opacity
    $e.IsHitTestVisible = $false
    [System.Windows.Controls.Canvas]::SetLeft($e, $X)
    [System.Windows.Controls.Canvas]::SetTop($e, $Y)
    [void]$Canvas.Children.Add($e)
    return $e
}

function Add-FxEllipse {
    param($Canvas, [double]$X, [double]$Y, [double]$Size, [string]$Hex, [double]$Opacity = 1.0)
    $e = New-Object System.Windows.Shapes.Ellipse
    $e.Width = $Size; $e.Height = $Size
    $e.Fill = New-FxBrush $Hex
    $e.Opacity = $Opacity
    $e.IsHitTestVisible = $false
    [System.Windows.Controls.Canvas]::SetLeft($e, $X)
    [System.Windows.Controls.Canvas]::SetTop($e, $Y)
    [void]$Canvas.Children.Add($e)
    return $e
}

function Add-FxPolygon {
    param($Canvas, [object[]]$Points, [string]$Hex, [double]$Opacity = 1.0)
    $p = New-Object System.Windows.Shapes.Polygon
    $p.Fill = New-FxBrush $Hex
    $p.Opacity = $Opacity
    $p.IsHitTestVisible = $false
    foreach ($pt in $Points) { Add-FxPoint $p ([double]$pt[0]) ([double]$pt[1]) }
    [void]$Canvas.Children.Add($p)
    return $p
}

function Add-FirTree {
    param($Canvas, [double]$X, [double]$BaseY, [double]$H, [string]$Hex, [double]$Opacity = 1.0)
    $brush = New-FxBrush $Hex
    for ($i = 0; $i -lt 3; $i++) {
        $apex = $BaseY - $H + ($i * $H * 0.28)
        $bottom = $BaseY - ($H * 0.5) + ($i * $H * 0.28)
        $half = $H * (0.11 + $i * 0.05)
        $p = New-Object System.Windows.Shapes.Polygon
        $p.Fill = $brush
        $p.Opacity = $Opacity
        $p.IsHitTestVisible = $false
        Add-FxPoint $p $X $apex
        Add-FxPoint $p ($X - $half) $bottom
        Add-FxPoint $p ($X + $half) $bottom
        [void]$Canvas.Children.Add($p)
    }
    $tr = New-Object System.Windows.Shapes.Rectangle
    $tr.Width = [Math]::Max(2, $H * 0.07)
    $tr.Height = $H * 0.18
    $tr.Fill = $brush
    $tr.Opacity = $Opacity
    $tr.IsHitTestVisible = $false
    [System.Windows.Controls.Canvas]::SetLeft($tr, $X - $tr.Width / 2)
    [System.Windows.Controls.Canvas]::SetTop($tr, $BaseY - $tr.Height * 0.85)
    [void]$Canvas.Children.Add($tr)
}

function Set-ThemeTint {
    param([string]$Name)
    $t = $Window.FindName('ThemeTint')
    if (-not $t) { return }
    $cols = switch ($Name) {
        'forest' { @('#0A1F15', '#040806') }
        'ocean'  { @('#07182A', '#03060C') }
        'aurora' { @('#0A0B1E', '#03040A') }
        'embers' { @('#1D0F07', '#060302') }
        'rain'   { @('#0A0F18', '#04060A') }
        default  { @('#0A0A0A', '#0A0A0A') }
    }
    $g = New-Object System.Windows.Media.LinearGradientBrush
    $g.StartPoint = New-Object System.Windows.Point(0, 0)
    $g.EndPoint = New-Object System.Windows.Point(0, 1)
    $s1 = New-Object System.Windows.Media.GradientStop
    $s1.Color = New-FxColor $cols[0]; $s1.Offset = 0
    $s2 = New-Object System.Windows.Media.GradientStop
    $s2.Color = New-FxColor $cols[1]; $s2.Offset = 1
    [void]$g.GradientStops.Add($s1)
    [void]$g.GradientStops.Add($s2)
    $g.Freeze()
    $t.Background = $g
}

function Clear-Theme {
    if ($script:ThemeTimer) { $script:ThemeTimer.Stop(); $script:ThemeTimer = $null }
    try {
        $fx = $Window.FindName('ThemeField')
        if ($fx) { $fx.Children.Clear() }
        $t = $Window.FindName('ThemeTint')
        if ($t) { $t.Background = $null }
    } catch { }
    $script:ThemeParts = New-Object System.Collections.ArrayList
    $script:ThemeRandom = New-Object System.Random(20261120)
    $script:ThemeT = 0.0
}

function Start-ThemeTimer {
    param([int]$Ms = 50)
    if ($script:ThemeTimer) { $script:ThemeTimer.Stop(); $script:ThemeTimer = $null }
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds($Ms)
    Add-Member -InputObject $timer -MemberType NoteProperty -Name StepSec -Value ($Ms / 1000.0)
    $timer.Add_Tick({
        try {
            if (-not $Window.IsVisible) { return }
            $script:ThemeT += $this.StepSec
            switch ($script:ActiveTheme) {
                'forest' { Update-Fireflies }
                'ocean'  { Update-Ocean }
                'embers' { Update-Embers }
                'rain'   { Update-Rain }
                'aurora' { Update-Aurora }
            }
        } catch { }
    })
    $script:ThemeTimer = $timer
    $timer.Start()
}

function Update-Fireflies {
    foreach ($p in $script:ThemeParts) {
        if ($p.Kind -ne 'firefly') { continue }
        $ph = $p.Phase + $script:ThemeT * $p.Speed
        $p.Move.X = [Math]::Sin($ph) * $p.Amp
        $p.Move.Y = [Math]::Cos($ph * 0.7) * $p.Amp * 0.6
        $p.Shape.Opacity = 0.3 + 0.55 * (0.5 + 0.5 * [Math]::Sin($ph * 1.7))
    }
}

function Update-Ocean {
    foreach ($p in $script:ThemeParts) {
        if ($p.Kind -eq 'wave') {
            $p.Move.X = [Math]::Sin($script:ThemeT * $p.Speed + $p.Phase) * $p.Amp
            $p.Shape.Opacity = 0.5 + 0.5 * (0.5 + 0.5 * [Math]::Sin($script:ThemeT * $p.Speed * 0.8 + $p.Phase))
        } elseif ($p.Kind -eq 'bubble') {
            $p.Move.Y -= $p.Speed
            $p.Move.X = [Math]::Sin($script:ThemeT * 1.6 + $p.Phase) * 6
            if ($p.Move.Y -lt $p.Span) {
                $p.Move.Y = 0
                [System.Windows.Controls.Canvas]::SetLeft($p.Shape, 10 + $script:ThemeRandom.NextDouble() * [Math]::Max(20, $p.W - 20))
            }
        }
    }
}

function Update-Embers {
    foreach ($p in $script:ThemeParts) {
        $p.Move.Y -= $p.Speed
        $p.Move.X = [Math]::Sin($script:ThemeT * 1.3 + $p.Phase) * $p.Amp
        $p.Shape.Opacity = [Math]::Max(0.05, [Math]::Min(0.9, (-$p.Move.Y / $p.Span) * 0.9 + 0.15))
        if ($p.Move.Y -lt $p.Span) {
            $p.Move.Y = 0
            [System.Windows.Controls.Canvas]::SetLeft($p.Shape, 10 + $script:ThemeRandom.NextDouble() * [Math]::Max(20, $p.W - 20))
        }
    }
}

function Update-Rain {
    foreach ($p in $script:ThemeParts) {
        $p.Move.Y += $p.Speed
        $p.Move.X += $p.Speed * 0.24
        if ($p.Move.Y -gt $p.Span) {
            $p.Move.Y = -20
            $p.Move.X = 0
            [System.Windows.Controls.Canvas]::SetLeft($p.Shape, $script:ThemeRandom.NextDouble() * $p.W)
        }
    }
}

function Update-Aurora {
    foreach ($p in $script:ThemeParts) {
        if ($p.Kind -ne 'band') { continue }
        $ph = $p.Phase + $script:ThemeT * $p.Speed
        $p.Move.X = [Math]::Sin($ph) * $p.Amp
        $p.Move.Y = [Math]::Cos($ph * 0.6) * 8
        $p.Shape.Opacity = 0.35 + 0.3 * (0.5 + 0.5 * [Math]::Sin($ph * 1.1))
    }
}

function New-ForestTheme {
    $fx = $Window.FindName('ThemeField'); if (-not $fx) { return }
    $sz = Get-FxSize; $w = [double]$sz[0]; $h = [double]$sz[1]
    $rnd = $script:ThemeRandom
    [void](Add-FxGlow $fx ($w * 0.66) ($h * -0.04) 340 300 '#66D9F2C0' 0.7)
    [void](Add-FxPolygon $fx @(@(0, ($h * 0.78)), @(($w * 0.2), ($h * 0.65)), @(($w * 0.44), ($h * 0.78)), @(($w * 0.68), ($h * 0.63)), @($w, ($h * 0.79)), @($w, $h), @(0, $h)) '#0C2419' 0.85)
    [void](Add-FxPolygon $fx @(@(0, ($h * 0.86)), @(($w * 0.3), ($h * 0.74)), @(($w * 0.58), ($h * 0.87)), @(($w * 0.82), ($h * 0.75)), @($w, ($h * 0.85)), @($w, $h), @(0, $h)) '#081B12' 0.95)
    # дальняя гряда вдоль верхней кромки — видна в шапке окна
    $xTop = -24.0
    while ($xTop -lt ($w + 60)) {
        $thTop = 26 + $rnd.NextDouble() * 34
        Add-FirTree $fx ($xTop + ($rnd.NextDouble() - 0.5) * 12) ($h * 0.125) $thTop '#061A11' 0.85
        $xTop += 38 + $rnd.NextDouble() * 26
    }
    $rows = @(
        @{ y = 0.82; min = 18; max = 34; step = 62; color = '#0B281B'; op = 0.8 },
        @{ y = 0.9;  min = 30; max = 54; step = 82; color = '#071B12'; op = 0.92 },
        @{ y = 1.0;  min = 48; max = 82; step = 108; color = '#040F08'; op = 1.0 }
    )
    foreach ($row in $rows) {
        $x = -30.0
        while ($x -lt ($w + 50)) {
            $th = ($row.min + $rnd.NextDouble() * ($row.max - $row.min))
            Add-FirTree $fx ($x + ($rnd.NextDouble() - 0.5) * 18) ($h * $row.y) $th $row.color $row.op
            $x += $row.step + $rnd.NextDouble() * 26
        }
    }
    # туман у корней
    [void](Add-FxGlow $fx (-$w * 0.16) ($h * 0.62) ($w * 1.35) ($h * 0.42) '#2257C98C' 0.35)
    # светлячки
    for ($i = 0; $i -lt 24; $i++) {
        $x = 20 + $rnd.NextDouble() * [Math]::Max(40, $w - 40)
        if ($i -lt 10) { $y = 8 + $rnd.NextDouble() * ($h * 0.06) }
        else { $y = $h * (0.5 + $rnd.NextDouble() * 0.45) }
        $size = 2 + $rnd.NextDouble() * 3
        $e = Add-FxEllipse $fx $x $y $size '#FFE49A' 0.5
        $tt = New-Object System.Windows.Media.TranslateTransform(0, 0)
        $e.RenderTransform = $tt
        [void]$script:ThemeParts.Add(@{
            Kind = 'firefly'; Shape = $e; Move = $tt
            Phase = $rnd.NextDouble() * 6.28; Amp = 6 + $rnd.NextDouble() * 16
            Speed = 0.4 + $rnd.NextDouble() * 0.8
        })
    }
    Start-ThemeTimer 50
}

function New-OceanTheme {
    $fx = $Window.FindName('ThemeField'); if (-not $fx) { return }
    $sz = Get-FxSize; $w = [double]$sz[0]; $h = [double]$sz[1]
    $rnd = $script:ThemeRandom
    [void](Add-FxGlow $fx ($w * 0.6) ($h * -0.1) 420 360 '#5577D8FF' 0.5)
    # полосы воды
    $bands = @(
        @{ y = 0.66; hh = 0.1;  c = '#123A56' },
        @{ y = 0.73; hh = 0.1;  c = '#0E304A' },
        @{ y = 0.8;  hh = 0.1;  c = '#0A263C' },
        @{ y = 0.87; hh = 0.13; c = '#071C2D' },
        @{ y = 0.94; hh = 0.16; c = '#04121E' }
    )
    foreach ($b in $bands) {
        $rect = New-Object System.Windows.Shapes.Rectangle
        $rect.Width = $w; $rect.Height = $h * $b.hh
        $rect.Fill = New-FxBrush $b.c
        $rect.Opacity = 0.75
        $rect.IsHitTestVisible = $false
        [System.Windows.Controls.Canvas]::SetLeft($rect, 0)
        [System.Windows.Controls.Canvas]::SetTop($rect, $h * $b.y)
        [void]$fx.Children.Add($rect)
    }
    # блики на волнах — синусоиды
    for ($i = 0; $i -lt 4; $i++) {
        $baseY = $h * (0.67 + $i * 0.07)
        $poly = New-Object System.Windows.Shapes.Polyline
        $poly.Stroke = New-FxBrush '#4FB6E8'
        $poly.StrokeThickness = 1.2
        $poly.Opacity = 0.4
        $poly.IsHitTestVisible = $false
        $x = -40.0
        while ($x -le ($w + 80)) {
            $yy = $baseY + [Math]::Sin($x / 55.0 + $i) * (5 + $i * 1.5)
            Add-FxPoint $poly $x $yy
            $x += 18
        }
        $tt = New-Object System.Windows.Media.TranslateTransform(0, 0)
        $poly.RenderTransform = $tt
        [void]$fx.Children.Add($poly)
        [void]$script:ThemeParts.Add(@{ Kind = 'wave'; Shape = $poly; Move = $tt; Speed = 0.5 + $i * 0.15; Phase = $i * 1.4; Amp = 12 + $i * 4 })
    }
    # пузырьки
    for ($i = 0; $i -lt 16; $i++) {
        $size = 2 + $rnd.NextDouble() * 5
        $e = Add-FxEllipse $fx (10 + $rnd.NextDouble() * [Math]::Max(20, $w - 20)) ($h - $rnd.NextDouble() * $h * 0.25) $size '#B8E8FF' 0.35
        $tt = New-Object System.Windows.Media.TranslateTransform(0, 0)
        $e.RenderTransform = $tt
        [void]$script:ThemeParts.Add(@{
            Kind = 'bubble'; Shape = $e; Move = $tt
            Speed = 0.5 + $rnd.NextDouble() * 1.0
            Phase = $rnd.NextDouble() * 6.28
            Span = -($h * 0.55 + $rnd.NextDouble() * 120)
            W = $w
        })
    }
    Start-ThemeTimer 50
}

function New-AuroraTheme {
    $fx = $Window.FindName('ThemeField'); if (-not $fx) { return }
    $sz = Get-FxSize; $w = [double]$sz[0]; $h = [double]$sz[1]
    $rnd = $script:ThemeRandom
    $cols = @('#2FBF71', '#39C7D8', '#7B61FF', '#C86BF5')
    for ($i = 0; $i -lt $cols.Count; $i++) {
        $band = New-Object System.Windows.Shapes.Rectangle
        $band.Width = $w * 1.1; $band.Height = $h * (0.16 + $i * 0.03)
        $band.Opacity = 0.3
        $band.IsHitTestVisible = $false
        $c = New-FxColor $cols[$i]
        $g = New-Object System.Windows.Media.LinearGradientBrush
        $g.StartPoint = New-Object System.Windows.Point(0, 0)
        $g.EndPoint = New-Object System.Windows.Point(0, 1)
        $s1 = New-Object System.Windows.Media.GradientStop; $s1.Color = [System.Windows.Media.Color]::FromArgb(0, $c.R, $c.G, $c.B); $s1.Offset = 0
        $s2 = New-Object System.Windows.Media.GradientStop; $s2.Color = [System.Windows.Media.Color]::FromArgb(170, $c.R, $c.G, $c.B); $s2.Offset = 0.5
        $s3 = New-Object System.Windows.Media.GradientStop; $s3.Color = [System.Windows.Media.Color]::FromArgb(0, $c.R, $c.G, $c.B); $s3.Offset = 1
        [void]$g.GradientStops.Add($s1); [void]$g.GradientStops.Add($s2); [void]$g.GradientStops.Add($s3)
        $g.Freeze()
        $band.Fill = $g
        $tg = New-Object System.Windows.Media.TransformGroup
        $rot = New-Object System.Windows.Media.RotateTransform(-11 + $i * 2)
        $tt = New-Object System.Windows.Media.TranslateTransform(0, 0)
        [void]$tg.Children.Add($rot); [void]$tg.Children.Add($tt)
        $band.RenderTransform = $tg
        [System.Windows.Controls.Canvas]::SetLeft($band, -$w * 0.06)
        [System.Windows.Controls.Canvas]::SetTop($band, $h * (0.04 + $i * 0.15))
        [void]$fx.Children.Add($band)
        [void]$script:ThemeParts.Add(@{
            Kind = 'band'; Shape = $band; Move = $tt
            Speed = 0.18 + $i * 0.06; Phase = $i * 1.7; Amp = 24 + $rnd.NextDouble() * 24
        })
    }
    Start-ThemeTimer 50
}

function New-EmbersTheme {
    $fx = $Window.FindName('ThemeField'); if (-not $fx) { return }
    $sz = Get-FxSize; $w = [double]$sz[0]; $h = [double]$sz[1]
    $rnd = $script:ThemeRandom
    [void](Add-FxGlow $fx ($w * 0.18) ($h * 0.86) ($w * 0.9) ($h * 0.5) '#66FF7A2E' 0.5)
    [void](Add-FxGlow $fx ($w * 0.7) ($h * 0.94) ($w * 0.7) ($h * 0.4) '#44FF4D14' 0.45)
    $palette = @('#FFB05C', '#FF8A3D', '#FFD27A', '#FF6B2B')
    for ($i = 0; $i -lt 34; $i++) {
        $size = 1.5 + $rnd.NextDouble() * 3.5
        $e = Add-FxEllipse $fx (10 + $rnd.NextDouble() * [Math]::Max(20, $w - 20)) ($h - $rnd.NextDouble() * 20) $size $palette[$rnd.Next(4)] 0.6
        $tt = New-Object System.Windows.Media.TranslateTransform(0, 0)
        $e.RenderTransform = $tt
        [void]$script:ThemeParts.Add(@{
            Kind = 'ember'; Shape = $e; Move = $tt
            Speed = 0.8 + $rnd.NextDouble() * 1.6
            Phase = $rnd.NextDouble() * 6.28
            Amp = 5 + $rnd.NextDouble() * 14
            Span = -($h * (0.5 + $rnd.NextDouble() * 0.55))
            W = $w
        })
    }
    Start-ThemeTimer 50
}

function New-RainTheme {
    $fx = $Window.FindName('ThemeField'); if (-not $fx) { return }
    $sz = Get-FxSize; $w = [double]$sz[0]; $h = [double]$sz[1]
    $rnd = $script:ThemeRandom
    [void](Add-FxGlow $fx ($w * 0.5) ($h * -0.2) ($w * 1.1) ($h * 0.6) '#2A8FC7E8' 0.4)
    for ($i = 0; $i -lt 46; $i++) {
        $rect = New-Object System.Windows.Shapes.Rectangle
        $rect.Width = 1.2; $rect.Height = 10 + $rnd.NextDouble() * 16
        $rect.Fill = New-FxBrush '#9CC8E8'
        $rect.Opacity = 0.18 + $rnd.NextDouble() * 0.3
        $rect.IsHitTestVisible = $false
        $rect.RenderTransformOrigin = New-Object System.Windows.Point(0.5, 0.5)
        $tg = New-Object System.Windows.Media.TransformGroup
        $rot = New-Object System.Windows.Media.RotateTransform(14)
        $tt = New-Object System.Windows.Media.TranslateTransform(0, 0)
        $tt.Y = -$rnd.NextDouble() * $h
        [void]$tg.Children.Add($rot); [void]$tg.Children.Add($tt)
        $rect.RenderTransform = $tg
        [System.Windows.Controls.Canvas]::SetLeft($rect, $rnd.NextDouble() * $w)
        [System.Windows.Controls.Canvas]::SetTop($rect, 0)
        [void]$fx.Children.Add($rect)
        [void]$script:ThemeParts.Add(@{
            Kind = 'drop'; Shape = $rect; Move = $tt
            Speed = 6 + $rnd.NextDouble() * 7
            Span = $h + 30
            W = $w
        })
    }
    Start-ThemeTimer 50
}

function Update-ThemeButtons {
    param([string]$Name)
    $activeBg = New-Object System.Windows.Media.SolidColorBrush (([Windows.Media.ColorConverter]::ConvertFromString('#262626')))
    $activeFg = $Window.FindResource('TextMain')
    $idleBg = New-Object System.Windows.Media.SolidColorBrush (([Windows.Media.ColorConverter]::ConvertFromString('#00141414')))
    $idleFg = $Window.FindResource('TextMuted')
    foreach ($key in $script:ThemeOrder) {
        $btnName = $script:ThemeButtonNames[$key]
        $btn = $Window.FindName($btnName)
        if (-not $btn) { continue }
        if ($key -eq $Name) {
            $btn.Background = $activeBg; $btn.Foreground = $activeFg
        } else {
            $btn.Background = $idleBg; $btn.Foreground = $idleFg
        }
    }
    $mode = $Window.FindName('StarsModeGroup')
    if ($mode) { $mode.Visibility = if ($Name -eq 'stars') { 'Visible' } else { 'Collapsed' } }
    $hint = $Window.FindName('ThemeHint')
    if ($hint -and $script:ThemeHints.ContainsKey($Name)) { Set-Text $hint $script:ThemeHints[$Name] }
}

function Set-Theme {
    param([string]$Name, [switch]$Persist)
    if (-not $script:Themes.Contains($Name)) { $Name = 'stars' }
    $script:ActiveTheme = $Name
    $script:SettingsData.theme = $Name

    Stop-StarAnim
    Clear-Theme
    $star = $Window.FindName('StarField')
    $fx = $Window.FindName('ThemeField')

    if ($Name -eq 'stars') {
        if ($star) { $star.Visibility = 'Visible' }
        if ($fx) { $fx.Visibility = 'Collapsed' }
        Set-StarsMode $script:StarMode
    } else {
        if ($star) { $star.Visibility = 'Collapsed' }
        if ($fx) { $fx.Visibility = 'Visible' }
        Set-ThemeTint $Name
        try {
            switch ($Name) {
                'forest' { New-ForestTheme }
                'ocean'  { New-OceanTheme }
                'aurora' { New-AuroraTheme }
                'embers' { New-EmbersTheme }
                'rain'   { New-RainTheme }
            }
        } catch {
            Write-GLog ('theme build error: ' + $_.Exception.Message + ' | ' + $_.InvocationInfo.PositionMessage)
            throw
        }
    }
    Update-ThemeButtons $Name
    if ($Persist) {
        Save-Settings -ProfileName $script:SettingsData.profileName -Ssid $script:SettingsData.ssid -Password $script:SettingsData.password -Stars $script:StarMode -Theme $Name
    }
    Write-GLog ('theme -> ' + $Name)
}

function Start-Breathe {
    if ($script:BreatheStarted) { return }
    $script:BreatheStarted = $true
    $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
    $anim.From = 0.12; $anim.To = 0.3
    $anim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(3600))
    $anim.AutoReverse = $true
    $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $anim.EasingFunction = New-Object System.Windows.Media.Animation.SineEase
    $Window.FindName('PowerGlow').BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
}

$script:LogoAnimStarted = $false
function Start-LogoAnim {
    param([bool]$Connected)
    try {
        $logoBox = $Window.FindName('LogoBox')
        $logoGlyph = $Window.FindName('LogoGlyph')
        if (-not $logoBox -or -not $logoGlyph) { return }

        $glow = $logoBox.Effect
        $scale = $logoBox.RenderTransform
        $rotate = $logoGlyph.RenderTransform

        if ($Connected) {
            $logoGlyph.Foreground = $Window.FindResource('Green')
            # glow pulse
            $glowAnim = New-Object System.Windows.Media.Animation.DoubleAnimation
            $glowAnim.From = 8; $glowAnim.To = 18
            $glowAnim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(2000))
            $glowAnim.AutoReverse = $true
            $glowAnim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
            $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $glowAnim)
            $opAnim = New-Object System.Windows.Media.Animation.DoubleAnimation
            $opAnim.From = 0.5; $opAnim.To = 0.8
            $opAnim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(2000))
            $opAnim.AutoReverse = $true
            $opAnim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
            $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $opAnim)
            # scale breathe
            $scAnim = New-Object System.Windows.Media.Animation.DoubleAnimation
            $scAnim.From = 1.0; $scAnim.To = 1.06
            $scAnim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(2400))
            $scAnim.AutoReverse = $true
            $scAnim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
            $scAnim.EasingFunction = New-Object System.Windows.Media.Animation.SineEase
            $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $scAnim)
            $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $scAnim)
        } else {
            $logoGlyph.Foreground = $Window.FindResource('TextMain')
            $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $null)
            $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $null)
            $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $null)
            $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $null)
            $glow.BlurRadius = 0; $glow.Opacity = 0
            $scale.ScaleX = 1; $scale.ScaleY = 1
        }
    } catch { }
}

function Spin-Logo {
    try {
        $logoGlyph = $Window.FindName('LogoGlyph')
        if (-not $logoGlyph) { return }
        $rotate = $logoGlyph.RenderTransform
        $spin = New-Object System.Windows.Media.Animation.DoubleAnimation
        $spin.From = 0; $spin.To = 360
        $spin.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(600))
        $spin.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
        $spin.EasingFunction.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
        $rotate.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $spin)
    } catch { }
}

$script:ParticleCanvas = $null
function Create-ParticleBurst {
    try {
        $canvas = $Window.FindName('StarField')
        if (-not $canvas) { return }
        $rnd = New-Object System.Random
        $cx = $Window.ActualWidth / 2
        $cy = $Window.ActualHeight * 0.42
        for ($i = 0; $i -lt 24; $i++) {
            $p = New-Object System.Windows.Shapes.Ellipse
            $p.Width = 4 + $rnd.NextDouble() * 6
            $p.Height = $p.Width
            $brush = New-Object System.Windows.Media.SolidColorBrush
            $colors = @('#4ADE80', '#22D3EE', '#A78BFA', '#F472B6', '#FBBF24')
            $brush.Color = [System.Windows.Media.ColorConverter]::ConvertFromString($colors[$rnd.Next($colors.Count)])
            $brush.Freeze()
            $p.Fill = $brush
            $p.Opacity = 0.9
            $p.IsHitTestVisible = $false
            $p.CacheMode = New-Object System.Windows.Media.BitmapCache
            $tt = New-Object System.Windows.Media.TranslateTransform($cx, $cy)
            $p.RenderTransform = $tt
            [void]$canvas.Children.Add($p)
            $angle = $rnd.NextDouble() * [Math]::PI * 2
            $dist = 120 + $rnd.NextDouble() * 180
            $targetX = $cx + [Math]::Cos($angle) * $dist
            $targetY = $cy + [Math]::Sin($angle) * $dist
            $dur = 500 + $rnd.Next(400)
            $ax = New-Object System.Windows.Media.Animation.DoubleAnimation
            $ax.From = $cx; $ax.To = $targetX
            $ax.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds($dur))
            $ax.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
            $ax.EasingFunction.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
            $ay = New-Object System.Windows.Media.Animation.DoubleAnimation
            $ay.From = $cy; $ay.To = $targetY
            $ay.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds($dur))
            $ay.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
            $ay.EasingFunction.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
            $af = New-Object System.Windows.Media.Animation.DoubleAnimation
            $af.From = 0.9; $af.To = 0
            $af.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds($dur))
            $af.BeginTime = [TimeSpan]::FromMilliseconds($dur * 0.3)
            $particle = $p
            $af.Add_Completed({ $canvas.Children.Remove($particle) }.GetNewClosure())
            $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $ax)
            $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $ay)
            $p.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $af)
        }
    } catch { Write-GLog ('particle burst error: ' + $_.Exception.Message) }
}

function Create-Confetti {
    try {
        $canvas = $Window.FindName('StarField')
        if (-not $canvas) { return }
        $rnd = New-Object System.Random
        $w = $Window.ActualWidth
        for ($i = 0; $i -lt 35; $i++) {
            $rect = New-Object System.Windows.Shapes.Rectangle
            $rect.Width = 6 + $rnd.NextDouble() * 8
            $rect.Height = $rect.Width * (0.3 + $rnd.NextDouble() * 0.5)
            $rect.RadiusX = 2; $rect.RadiusY = 2
            $brush = New-Object System.Windows.Media.SolidColorBrush
            $colors = @('#FF6B6B', '#4ECDC4', '#45B7D1', '#96CEB4', '#FFEAA7', '#DDA0DD', '#98D8C8', '#F7DC6F', '#BB8FCE')
            $brush.Color = [System.Windows.Media.ColorConverter]::ConvertFromString($colors[$rnd.Next($colors.Count)])
            $brush.Freeze()
            $rect.Fill = $brush
            $rect.Opacity = 0.95
            $rect.IsHitTestVisible = $false
            $rect.CacheMode = New-Object System.Windows.Media.BitmapCache
            $tg = New-Object System.Windows.Media.TransformGroup
            $tt = New-Object System.Windows.Media.TranslateTransform(($rnd.NextDouble() * $w), -20)
            $rt = New-Object System.Windows.Media.RotateTransform(($rnd.NextDouble() * 360))
            $rt.CenterX = $rect.Width / 2; $rt.CenterY = $rect.Height / 2
            [void]$tg.Children.Add($rt)
            [void]$tg.Children.Add($tt)
            $rect.RenderTransform = $tg
            [void]$canvas.Children.Add($rect)
            $dur = 1800 + $rnd.Next(1200)
            $targetY = $Window.ActualHeight + 50
            $ay = New-Object System.Windows.Media.Animation.DoubleAnimation
            $ay.From = -20; $ay.To = $targetY
            $ay.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds($dur))
            $ay.EasingFunction = New-Object System.Windows.Media.Animation.QuadraticEase
            $ay.EasingFunction.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseIn
            $ax = New-Object System.Windows.Media.Animation.DoubleAnimation
            $startX = $rnd.NextDouble() * $w
            $ax.From = $startX; $ax.To = $startX + ($rnd.NextDouble() - 0.5) * 150
            $ax.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds($dur))
            $ar = New-Object System.Windows.Media.Animation.DoubleAnimation
            $ar.From = $rnd.NextDouble() * 360; $ar.To = $rnd.NextDouble() * 720
            $ar.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds($dur))
            $af = New-Object System.Windows.Media.Animation.DoubleAnimation
            $af.From = 0.95; $af.To = 0
            $af.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds($dur * 0.3))
            $af.BeginTime = [TimeSpan]::FromMilliseconds($dur * 0.7)
            $confetti = $rect
            $af.Add_Completed({ $canvas.Children.Remove($confetti) }.GetNewClosure())
            $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $ay)
            $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $ax)
            $rt.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $ar)
            $rect.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $af)
        }
    } catch { Write-GLog ('confetti error: ' + $_.Exception.Message) }
}

$script:TypewriterTimer = $null
function Start-Typewriter {
    param([string]$Text, $Element)
    try {
        if ($script:TypewriterTimer) { $script:TypewriterTimer.Stop() }
        $Element.Text = ''
        $script:TypewriterIndex = 0
        $script:TypewriterText = $Text
        $script:TypewriterElement = $Element
        $script:TypewriterTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:TypewriterTimer.Interval = [TimeSpan]::FromMilliseconds(35)
        $script:TypewriterTimer.Add_Tick({
            if ($script:TypewriterIndex -lt $script:TypewriterText.Length) {
                $script:TypewriterElement.Text = $script:TypewriterText.Substring(0, $script:TypewriterIndex + 1)
                $script:TypewriterIndex++
            } else {
                $script:TypewriterTimer.Stop()
            }
        })
        $script:TypewriterTimer.Start()
    } catch { $Element.Text = $Text }
}

$script:ConnectionStartTime = $null
$script:UptimeTimer = $null
function Start-UptimeCounter {
    try {
        $script:ConnectionStartTime = Get-Date
        if ($script:UptimeTimer) { $script:UptimeTimer.Stop() }
        $script:UptimeTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:UptimeTimer.Interval = [TimeSpan]::FromSeconds(1)
        $script:UptimeTimer.Add_Tick({
            try {
                if (-not $script:ConnectionStartTime) { return }
                $elapsed = (Get-Date) - $script:ConnectionStartTime
                $sub = $Window.FindName('StateSub')
                if ($sub -and $script:LastState -and $script:LastState.Connected) {
                    $sub.Text = 'VPN активен ' + $elapsed.ToString('hh\:mm\:ss')
                }
            } catch { }
        })
        $script:UptimeTimer.Start()
    } catch { }
}
function Stop-UptimeCounter {
    if ($script:UptimeTimer) { $script:UptimeTimer.Stop() }
    $script:ConnectionStartTime = $null
}

function Glitch-Effect {
    param($Element)
    try {
        if (-not $Element) { return }
        if ($script:GlitchTimer) { $script:GlitchTimer.Stop() }
        # состояние держим на самом таймере: обработчик WPF-события не видит
        # локальные переменные функции и $script: в нём может оказаться пустым
        $timer = New-Object System.Windows.Threading.DispatcherTimer
        $timer.Interval = [TimeSpan]::FromMilliseconds(50)
        Add-Member -InputObject $timer -MemberType NoteProperty -Name GlitchElement -Value $Element
        Add-Member -InputObject $timer -MemberType NoteProperty -Name GlitchOriginal -Value $Element.Text
        Add-Member -InputObject $timer -MemberType NoteProperty -Name GlitchCount -Value 0
        Add-Member -InputObject $timer -MemberType NoteProperty -Name GlitchRnd -Value (New-Object System.Random)
        $timer.Add_Tick({
            try {
                $this.GlitchCount++
                if ($this.GlitchCount -gt 8) {
                    $this.Stop()
                    $this.GlitchElement.Text = $this.GlitchOriginal
                    return
                }
                $chars = $this.GlitchOriginal.ToCharArray()
                for ($j = 0; $j -lt [Math]::Min(3, $chars.Length); $j++) {
                    $idx = $this.GlitchRnd.Next($chars.Length)
                    $chars[$idx] = @('█', '▓', '░', '▒', '╳', '╱', '╲', '◢', '◣')[$this.GlitchRnd.Next(9)]
                }
                $this.GlitchElement.Text = -join $chars
            } catch { }
        })
        $script:GlitchTimer = $timer
        $timer.Start()
    } catch { }
}

$script:RainbowTimer = $null
$script:RainbowHue = 0
function Start-RainbowBorder {
    try {
        $root = $Window.FindName('Root')
        if (-not $root) { return }
        if ($script:RainbowTimer) { return }
        $script:RainbowHue = 0
        $script:RainbowTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:RainbowTimer.Interval = [TimeSpan]::FromMilliseconds(80)
        $script:RainbowTimer.Add_Tick({
            try {
                $script:RainbowHue = ($script:RainbowHue + 3) % 360
                $h = $script:RainbowHue
                # HSL to RGB conversion (simplified)
                $c = 0.5
                $x = $c * (1 - [Math]::Abs((($h / 60) % 2) - 1))
                $m = 0.3
                if ($h -lt 60) { $r = $c; $g = $x; $b = 0 }
                elseif ($h -lt 120) { $r = $x; $g = $c; $b = 0 }
                elseif ($h -lt 180) { $r = 0; $g = $c; $b = $x }
                elseif ($h -lt 240) { $r = 0; $g = $x; $b = $c }
                elseif ($h -lt 300) { $r = $x; $g = 0; $b = $c }
                else { $r = $c; $g = 0; $b = $x }
                $R = [int](($r + $m) * 255)
                $G = [int](($g + $m) * 255)
                $B = [int](($b + $m) * 255)
                $color = [System.Windows.Media.Color]::FromArgb(100, $R, $G, $B)
                $root.BorderBrush = New-Object System.Windows.Media.SolidColorBrush($color)
            } catch { }
        })
        $script:RainbowTimer.Start()
    } catch { }
}
function Stop-RainbowBorder {
    if ($script:RainbowTimer) {
        $script:RainbowTimer.Stop()
        $script:RainbowTimer = $null
    }
    try {
        $root = $Window.FindName('Root')
        if ($root) {
            $root.BorderBrush = New-Object System.Windows.Media.SolidColorBrush(
                [System.Windows.Media.ColorConverter]::ConvertFromString('#22FFFFFF')
            )
        }
    } catch { }
}

function Shake-Element {
    param($Element)
    try {
        if (-not $Element) { return }
        if (-not $Element.RenderTransform -or $Element.RenderTransform.GetType().Name -eq 'MatrixTransform') {
            $Element.RenderTransform = New-Object System.Windows.Media.TranslateTransform(0, 0)
        }
        $shake = New-Object System.Windows.Media.Animation.DoubleAnimationUsingKeyFrames
        $times = @(0, 50, 100, 150, 200, 250, 300)
        $values = @(0, -8, 6, -4, 3, -1, 0)
        for ($i = 0; $i -lt $times.Count; $i++) {
            $kf = New-Object System.Windows.Media.Animation.LinearDoubleKeyFrame
            $kf.KeyTime = [System.Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($times[$i]))
            $kf.Value = $values[$i]
            [void]$shake.KeyFrames.Add($kf)
        }
        $Element.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $shake)
    } catch { }
}

function Flash-Screen {
    try {
        $root = $Window.FindName('Root')
        if (-not $root) { return }
        $flash = New-Object System.Windows.Controls.Border
        $flash.Background = New-Object System.Windows.Media.SolidColorBrush(
            [System.Windows.Media.ColorConverter]::ConvertFromString('#4ADE80')
        )
        $flash.Opacity = 0
        $flash.IsHitTestVisible = $false
        $grid = $root.Child
        if ($grid -and $grid.Children) {
            [void]$grid.Children.Add($flash)
            $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
            $anim.From = 0.3; $anim.To = 0
            $anim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(400))
            $flashEl = $flash
            $anim.Add_Completed({ $grid.Children.Remove($flashEl) }.GetNewClosure())
            $flash.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
        }
    } catch { }
}

function Animate-CardGlow {
    param($CardName, [bool]$On)
    try {
        $card = $Window.FindName($CardName)
        if (-not $card) { return }
        $effect = $card.Effect
        if (-not $effect) { return }
        $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
        if ($On) {
            $anim.To = 28
        } else {
            $anim.To = 20
        }
        $anim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(200))
        $effect.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $anim)
    } catch { }
}

$script:AmbientStarted = $false
function Start-AmbientGlow {
    if ($script:AmbientStarted) { return }
    $script:AmbientStarted = $true
    try {
        $glowA = $Window.FindName('GlowA')
        $glowB = $Window.FindName('GlowB')
        if (-not $glowA -or -not $glowB) { return }

        # subtle opacity breathing
        $opA = New-Object System.Windows.Media.Animation.DoubleAnimation
        $opA.From = 0.3; $opA.To = 0.5
        $opA.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(6000))
        $opA.AutoReverse = $true
        $opA.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $opA.EasingFunction = New-Object System.Windows.Media.Animation.SineEase
        $glowA.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $opA)

        $opB = New-Object System.Windows.Media.Animation.DoubleAnimation
        $opB.From = 0.25; $opB.To = 0.45
        $opB.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(7500))
        $opB.AutoReverse = $true
        $opB.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $opB.EasingFunction = New-Object System.Windows.Media.Animation.SineEase
        $glowB.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $opB)

        # subtle position drift for GlowA
        if (-not $glowA.RenderTransform -or $glowA.RenderTransform.GetType().Name -eq 'MatrixTransform') {
            $glowA.RenderTransform = New-Object System.Windows.Media.TranslateTransform(0, 0)
        }
        $driftX = New-Object System.Windows.Media.Animation.DoubleAnimation
        $driftX.From = -10; $driftX.To = 10
        $driftX.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(12000))
        $driftX.AutoReverse = $true
        $driftX.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $driftX.EasingFunction = New-Object System.Windows.Media.Animation.SineEase
        $glowA.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $driftX)

        $driftY = New-Object System.Windows.Media.Animation.DoubleAnimation
        $driftY.From = -8; $driftY.To = 8
        $driftY.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(9000))
        $driftY.AutoReverse = $true
        $driftY.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $driftY.EasingFunction = New-Object System.Windows.Media.Animation.SineEase
        $glowA.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $driftY)

        # subtle drift for GlowB (opposite phase)
        if (-not $glowB.RenderTransform -or $glowB.RenderTransform.GetType().Name -eq 'MatrixTransform') {
            $glowB.RenderTransform = New-Object System.Windows.Media.TranslateTransform(0, 0)
        }
        $driftX2 = New-Object System.Windows.Media.Animation.DoubleAnimation
        $driftX2.From = 8; $driftX2.To = -8
        $driftX2.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(10000))
        $driftX2.AutoReverse = $true
        $driftX2.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $driftX2.EasingFunction = New-Object System.Windows.Media.Animation.SineEase
        $glowB.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $driftX2)
    } catch { Write-GLog ('ambient glow error: ' + $_.Exception.Message) }
}

function Shimmer-StateTitle {
    try {
        $title = $Window.FindName('StateTitle')
        if (-not $title) { return }
        $shimmer = New-Object System.Windows.Media.Animation.DoubleAnimation
        $shimmer.From = 1; $shimmer.To = 0.7
        $shimmer.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(150))
        $shimmer.AutoReverse = $true
        $title.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $shimmer)
    } catch { }
}

$script:WindowGlowActive = $false
function Animate-WindowGlow {
    param([bool]$Connected)
    try {
        $root = $Window.FindName('Root')
        if (-not $root -or -not $root.Effect) { return }
        $glow = $root.Effect
        if ($Connected -and -not $script:WindowGlowActive) {
            $script:WindowGlowActive = $true
            # flash on connect
            $flash = New-Object System.Windows.Media.Animation.DoubleAnimation
            $flash.From = 0; $flash.To = 20
            $flash.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(300))
            $flash.AutoReverse = $true
            $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $flash)
            $flashOp = New-Object System.Windows.Media.Animation.DoubleAnimation
            $flashOp.From = 0; $flashOp.To = 0.5
            $flashOp.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(300))
            $flashOp.AutoReverse = $true
            $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $flashOp)
            # subtle breathing
            $timer = New-Object System.Windows.Threading.DispatcherTimer
            $timer.Interval = [TimeSpan]::FromMilliseconds(650)
            $timer.Add_Tick({
                $timer.Stop()
                if ($script:WindowGlowActive) {
                    $breathe = New-Object System.Windows.Media.Animation.DoubleAnimation
                    $breathe.From = 6; $breathe.To = 14
                    $breathe.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(3000))
                    $breathe.AutoReverse = $true
                    $breathe.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
                    $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $breathe)
                    $breatheOp = New-Object System.Windows.Media.Animation.DoubleAnimation
                    $breatheOp.From = 0.15; $breatheOp.To = 0.3
                    $breatheOp.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(3000))
                    $breatheOp.AutoReverse = $true
                    $breatheOp.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
                    $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $breatheOp)
                }
            }.GetNewClosure())
            $timer.Start()
        } elseif (-not $Connected -and $script:WindowGlowActive) {
            $script:WindowGlowActive = $false
            $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $null)
            $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $null)
            $glow.BlurRadius = 0; $glow.Opacity = 0
        }
    } catch { }
}

function Start-Orbit($on) {
    $canvas = $Window.FindName('OrbitCanvas')
    if (-not $canvas) { return }
    if ($on) {
        $canvas.Opacity = 1
        if ($script:OrbitStarted) { return }
        $script:OrbitStarted = $true
        $rot = $canvas.RenderTransform
        $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
        $anim.From = 0; $anim.To = 360
        $anim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromSeconds(8))
        $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $rot.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $anim)
    } else {
        $canvas.Opacity = 0
        $script:OrbitStarted = $false
        $canvas.RenderTransform.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $null)
    }
}

function Start-BusyAnim {
    $sh = $Window.FindName('BusyShimmer')
    if (-not $sh) { return }
    $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
    $anim.From = -110; $anim.To = 286
    $anim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(1200))
    $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $anim.EasingFunction = New-Object System.Windows.Media.Animation.QuadraticEase
    $sh.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $anim)
}
function Stop-BusyAnim {
    $sh = $Window.FindName('BusyShimmer')
    if ($sh) { $sh.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $null) }
}

function Start-Pulse {
    param($El, [double]$Min, [double]$Max, [int]$Ms)
    $a = New-Object System.Windows.Media.Animation.DoubleAnimation
    $a.From = $Min; $a.To = $Max
    $a.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds($Ms))
    $a.AutoReverse = $true
    $a.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $a.EasingFunction = New-Object System.Windows.Media.Animation.SineEase
    $El.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $a)
}

function Update-Ui {
    param($State)
    if ($State) { $s = $State } else { $s = Get-State }
    if ($FakeOn) {
        $s.Connected = $true
        $s.Vpn = $true
        $s.Port = 10808
        $s.Hotspot = $true
        $s.Tun = $true
        $s.TunStatus = 'Up'
        $s.Routes = $Targets.Count
        $s.Clients = 1
        $s.Ssid = $script:SettingsData.ssid
        $s.Pass = $script:SettingsData.password
    }
    $script:LastState = $s

    Set-Text $Window.FindName('SsidText') $s.Ssid
    Set-Text $Window.FindName('PassText') $s.Pass
    $clientsEl = $Window.FindName('ValClients')
    $oldClients = $clientsEl.Text
    Set-Text $clientsEl ([string]$s.Clients)
    # pulse when client connects
    if ($oldClients -ne ([string]$s.Clients) -and $s.Clients -gt 0) {
        try {
            $ssidEl = $Window.FindName('SsidText')
            if ($ssidEl) {
                $pulse = New-Object System.Windows.Media.Animation.DoubleAnimation
                $pulse.From = 1; $pulse.To = 0.5
                $pulse.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(200))
                $pulse.AutoReverse = $true
                $ssidEl.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $pulse)
            }
        } catch { }
    }

    $wifiDot = $Window.FindName('WifiChipDot')
    $wifiText = $Window.FindName('WifiChipText')
    $wifiChip = $Window.FindName('WifiChip')
    $wifiState = if ($s.Hotspot) { 'ok' } else { 'bad' }
    if ($script:LastWifiChipState -ne $wifiState) {
        $script:LastWifiChipState = $wifiState
        if ($s.Hotspot) {
            $wifiDot.Fill = $Window.FindResource('Green')
            $wifiText.Text = 'ГОТОВО'
            $wifiText.Foreground = $Window.FindResource('Green')
            $wifiChip.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#12241D')
            $wifiChip.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString('#1F3D31')
        } else {
            $wifiDot.Fill = $Window.FindResource('Red')
            $wifiText.Text = 'ВЫКЛ'
            $wifiText.Foreground = $Window.FindResource('Red')
            $wifiChip.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#2A1620')
            $wifiChip.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString('#4A2432')
        }
    }

    Set-Dot $Window.FindName('DotVpn') $(if ($s.Vpn) { 'Green' } else { 'Red' })
    Set-Text $Window.FindName('ValVpn') $(if ($s.Vpn) { '10808' } else { 'не подключён' })

    Set-Dot $Window.FindName('DotTun') $(if ($s.Tun) { 'Green' } else { 'Red' })
    Set-Text $Window.FindName('ValTun') $s.TunStatus

    $routeKey = if ($s.Routes -ge $Targets.Count) { 'Green' } elseif ($s.Routes -gt 0) { 'Amber' } else { 'Red' }
    Set-Dot $Window.FindName('DotRoutes') $routeKey
    Set-Text $Window.FindName('ValRoutes') ('{0} / {1}' -f $s.Routes, $Targets.Count)

    Set-Dot $Window.FindName('DotClients') $(if ($s.Clients -gt 0) { 'Green' } else { 'GrayDot' })

    $title = $Window.FindName('StateTitle')
    $sub = $Window.FindName('StateSub')
    $btn = $Window.FindName('BtnToggle')

    if ($s.Connected) {
        Set-Text $title 'ПОДКЛЮЧЕНО'
        Set-Brush $title ($Window.FindResource('Green'))
        if ($btn.Tag -ne 'On') {
            $btn.Tag = 'On'
            Start-LogoAnim $true
            Shimmer-StateTitle
            Animate-WindowGlow $true
            Start-UptimeCounter
            Start-Typewriter 'VPN активен 00:00:00' $sub
        }
        Set-Text $Window.FindName('HealthText') ('Всё в порядке. Телевизор может подключаться к сети ' + $s.Ssid + '.')
    } else {
        Set-Text $title 'ВЫКЛЮЧЕНО'
        Set-Brush $title ($Window.FindResource('TextDim'))
        Set-Text $sub 'Нажмите кнопку, чтобы включить'
        if ($btn.Tag -ne 'Off') {
            $btn.Tag = 'Off'
            Start-LogoAnim $false
            Shimmer-StateTitle
            Animate-WindowGlow $false
            Stop-UptimeCounter
        }
        Set-Text $Window.FindName('HealthText') 'Нажмите кнопку — программа сама поднимет хот-спот и туннель.'
    }

    Set-Text $Window.FindName('ProfileCaption') ($script:SettingsData.profileName + ' · прозрачный шлюз')
    Set-Text $Window.FindName('SettingsProfileCaption') $script:SettingsData.profileName
}

$script:Busy = $false
$script:EngineDeadline = $null
$script:PendingRestart = $false
$script:PendingRestartHeal = $false
$script:LastWifiChipState = ''
$script:BusyPulseStarted = $false
function Set-Busy {
    param([bool]$On, [string]$Text)
    $script:Busy = $On
    $bar = $Window.FindName('BusyBar')
    $bar.Visibility = if ($On) { 'Visible' } else { 'Collapsed' }
    if ($On) { Start-BusyAnim } else { Stop-BusyAnim }
    $Window.FindName('BusyText').Text = if ($On) { $Text } else { '' }
    $Window.FindName('BtnToggle').IsEnabled = -not $On
    $Window.FindName('BtnRefresh').IsEnabled = -not $On
    $Window.FindName('BtnOffAll').IsEnabled = -not $On
    $Window.FindName('BtnSettings').IsEnabled = -not $On
    if ($On) {
        $Window.FindName('StateTitle').Text = 'ПОДОЖДИТЕ…'
        $Window.FindName('StateTitle').Foreground = $Window.FindResource('Amber')
        $Window.FindName('StateSub').Visibility = 'Collapsed'
        # amber pulse on power glow during busy
        try {
            $pg = $Window.FindName('PowerGlow')
            if ($pg -and -not $script:BusyPulseStarted) {
                $script:BusyPulseStarted = $true
                $fill = $pg.Background
                if ($fill) {
                    $animOp = New-Object System.Windows.Media.Animation.DoubleAnimation
                    $animOp.From = 0.15; $animOp.To = 0.35
                    $animOp.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(800))
                    $animOp.AutoReverse = $true
                    $animOp.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
                    $pg.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $animOp)
                }
            }
        } catch { }
    } else {
        $Window.FindName('StateSub').Visibility = 'Visible'
        # restore normal glow
        if ($script:BusyPulseStarted) {
            $script:BusyPulseStarted = $false
            try {
                $pg = $Window.FindName('PowerGlow')
                if ($pg) {
                    $pg.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
                    Start-Breathe
                }
            } catch { }
        }
    }
}

$script:ToastTimer = $null
function Show-Toast {
    param([string]$Text, [string]$Kind)
    $toast = $Window.FindName('Toast')
    $icon = $Window.FindName('ToastIcon')
    switch ($Kind) {
        'ok'    { $icon.Text = [char]0xE73E; $icon.Foreground = $Window.FindResource('Green') }
        'err'   { $icon.Text = [char]0xE7BA; $icon.Foreground = $Window.FindResource('Red') }
        default { $icon.Text = [char]0xE946; $icon.Foreground = $Window.FindResource('Amber') }
    }
    $Window.FindName('ToastText').Text = $Text
    $toast.Visibility = 'Visible'

    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.From = 0; $fade.To = 1
    $fade.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(250))
    $fade.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
    $toast.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
    $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
    $slide.From = 24; $slide.To = 0
    $slide.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(350))
    $slide.EasingFunction = New-Object System.Windows.Media.Animation.BackEase
    $slide.EasingFunction.Amplitude = 0.4
    $toast.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)
    # scale bounce
    if (-not $toast.Tag) {
        $toast.RenderTransformOrigin = New-Object System.Windows.Point(0.5, 0.5)
        $tg = New-Object System.Windows.Media.TransformGroup
        [void]$tg.Children.Add((New-Object System.Windows.Media.ScaleTransform(1, 1)))
        [void]$tg.Children.Add($toast.RenderTransform)
        $toast.RenderTransform = $tg
        $toast.Tag = 'ready'
    }
    $sc = $toast.RenderTransform.Children[0]
    $scAnim = New-Object System.Windows.Media.Animation.DoubleAnimation
    $scAnim.From = 0.9; $scAnim.To = 1
    $scAnim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(300))
    $scAnim.EasingFunction = New-Object System.Windows.Media.Animation.BackEase
    $scAnim.EasingFunction.Amplitude = 0.5
    $sc.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $scAnim)
    $sc.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $scAnim)
    # icon spin for success
    if ($Kind -eq 'ok') {
        try {
            if (-not $icon.RenderTransform -or $icon.RenderTransform.GetType().Name -eq 'MatrixTransform') {
                $icon.RenderTransformOrigin = New-Object System.Windows.Point(0.5, 0.5)
                $icon.RenderTransform = New-Object System.Windows.Media.RotateTransform(0)
            }
            $iconSpin = New-Object System.Windows.Media.Animation.DoubleAnimation
            $iconSpin.From = -15; $iconSpin.To = 0
            $iconSpin.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(400))
            $iconSpin.EasingFunction = New-Object System.Windows.Media.Animation.BackEase
            $iconSpin.EasingFunction.Amplitude = 0.8
            $icon.RenderTransform.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $iconSpin)
        } catch { }
    }

    if ($script:ToastTimer) { $script:ToastTimer.Stop() }
    $script:ToastTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ToastTimer.Interval = [TimeSpan]::FromSeconds(4.2)
    $script:ToastTimer.Add_Tick({
        $script:ToastTimer.Stop()
        $toast = $Window.FindName('Toast')
        $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
        $fade.From = 1; $fade.To = 0
        $fade.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(220))
        $fade.Add_Completed({ $Window.FindName('Toast').Visibility = 'Collapsed' })
        $toast.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
        $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
        $slide.From = 0; $slide.To = 10
        $slide.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(220))
        $toast.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)
    })
    $script:ToastTimer.Start()
}

$script:WatchTimer = $null
$script:Proc = $null
$script:LastAction = ''

# zapret (winws) перехватывает трафик и рвёт туннель.
# Cloudflare WARP больше не трогаем: у пользователя он рабочий (WarpProxy),
# и его принудительное отключение ломало интернет и Telegram.
function Test-Conflicts {
    return @('winws') | Where-Object { Get-Process -Name $_ -ErrorAction SilentlyContinue }
}
function Stop-Conflicts {
    $killed = @()
    foreach ($n in @('winws')) {
        $p = Get-Process -Name $n -ErrorAction SilentlyContinue
        if ($p) {
            $p | Stop-Process -Force -ErrorAction SilentlyContinue
            $killed += $n
        }
    }
    Write-GLog ('conflicts killed: ' + ($(if ($killed) { $killed -join ', ' } else { 'none' })))
    return ($killed -join ', ')
}

# Happ (xray) использует порт 10808. Aegis TV тоже опирается на Happ как на
# uplink, поэтому при включении спрашиваем пользователя, а не ломаем сессию.
# TgWsProxy сюда не входит: у него отдельный порт 4124.
function Get-ExternalProxyConflicts {
    $found = @()
    foreach ($n in @('Happ', 'xray')) {
        if (Get-Process -Name $n -ErrorAction SilentlyContinue) { $found += $n }
    }
    return $found
}

# ---------- пилюля конфликта: показать/спрятать с анимацией ----------
$script:PillShown = $false

function Start-PillPulse {
    try {
        $glow = $Window.FindName('PillGlow')
        $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
        $anim.From = 0.45; $anim.To = 0.75
        $anim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(2000))
        $anim.AutoReverse = $true
        $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $anim)
    } catch { }
}
function Stop-PillPulse {
    try {
        $glow = $Window.FindName('PillGlow')
        $glow.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $null)
        $glow.Opacity = 0.4
    } catch { }
}
function Show-Pill {
    if ($script:PillShown) { return }
    $script:PillShown = $true
    try {
        $ph = $Window.FindName('PillHost')
        $ph.Visibility = 'Visible'
        $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
        $fade.From = 0; $fade.To = 1
        $fade.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(240))
        $ph.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
        $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
        $slide.From = 20; $slide.To = 0
        $slide.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(360))
        $slide.EasingFunction = New-Object System.Windows.Media.Animation.BackEase
        $slide.EasingFunction.Amplitude = 0.55
        $Window.FindName('PillSlide').BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)
        Start-PillPulse
        Write-GLog 'conflict pill shown'
    } catch { }
}
function Hide-Pill {
    if (-not $script:PillShown) { return }
    $script:PillShown = $false
    try {
        Stop-PillPulse
        $ph = $Window.FindName('PillHost')
        $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
        $fade.From = 1; $fade.To = 0
        $fade.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(200))
        $fade.Add_Completed({ $Window.FindName('PillHost').Visibility = 'Collapsed' })
        $ph.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
        $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
        $slide.From = 0; $slide.To = 14
        $slide.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(200))
        $Window.FindName('PillSlide').BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)
        Write-GLog 'conflict pill hidden'
    } catch { }
}

# «дыхание» зелёной точки в футере, когда шлюз работает
$script:DotPulsing = $false
function Set-FooterPulse {
    param([bool]$On)
    if ($On -eq $script:DotPulsing) { return }
    $script:DotPulsing = $On
    try {
        $dot = $Window.FindName('FooterDot')
        if ($On) {
            $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
            $anim.From = 1; $anim.To = 0.55
            $anim.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(2200))
            $anim.AutoReverse = $true
            $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
            $dot.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
        } else {
            $dot.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
            $dot.Opacity = 1
        }
    } catch { }
}

function Start-Engine {
    param([string]$Action, [string]$BusyText, [switch]$Force, [switch]$KeepVpn)
    if ($script:Busy -and -not $Force) { return }

    # Happ уже может работать у пользователя. Aegis использует Happ как
    # uplink и переключит его сервер, поэтому честно предупреждаем. При
    # выключении Aegis чужой Happ не закрывается. TgWsProxy не конфликтует:
    # у него свой порт 4124, его не трогаем и не требуем закрывать.
    if ($Action -eq 'On') {
        $ext = @(Get-ExternalProxyConflicts)
        if ($ext.Count -gt 0) {
            $names = @()
            if ($ext -contains 'Happ' -or $ext -contains 'xray') { $names += 'Happ' }
            $who = ($names -join ', ')
            Write-GLog ('enable with existing Happ: ' + ($ext -join ', '))
            $answer = [System.Windows.MessageBox]::Show(
                "Сейчас уже работает $who.`n`nAegis TV использует Happ как uplink и переключит его сервер. После выключения Aegis сам Happ останется запущенным.`n`nПродолжить?",
                'Aegis TV', 'YesNo', 'Question')
            if ($answer -ne 'Yes') {
                Write-GLog 'enable cancelled: user declined existing Happ'
                return
            }
        }
    }

    if ($Action -eq 'On') { $script:HealManualOffShown = $false }

    # флаг цепочки «перезапустить всё» актуален только сразу после OffAll
    if ($Action -ne 'OffAll') {
        $script:PendingRestart = $false
        $script:PendingRestartHeal = $false
    }
    $script:LastAction = $Action
    $limit = switch ($Action) { 'On' { 210 } 'OffAll' { 150 } default { 90 } }
    $script:EngineDeadline = (Get-Date).AddSeconds($limit)
    Set-Busy $true $BusyText

    # Время клика, а не время старта процесса: если пользователь выключит
    # VPN сразу после нажатия, движок увидит, что off новее запроса.
    $reqArgs = @()
    if ($Action -eq 'On') { $reqArgs = @('-RequestedAt', (Get-Date).ToString('o')) }
    $keepArgs = @()
    if ($KeepVpn -and $Action -eq 'OffAll') { $keepArgs = @('-KeepVpn') }

    try {
        $engineArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
            '-File', ('"' + $Engine + '"'), '-Action', $Action, '-Auto'
        ) + $reqArgs + $keepArgs
        $script:Proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $engineArgs -WindowStyle Hidden -PassThru
    } catch {
        Set-Busy $false ''
        Update-Ui
        Show-Toast ('Не удалось запустить: ' + $_.Exception.Message) 'err'
        return
    }

    # Привязываем движок к Job Object окна: закрыли окно — движок и все его
    # дочерние процессы (vpn-toggle, selector, curl) останавливаются.
    if ($script:EngineJobReady -and $script:Proc) {
        try {
            if (-not [AegisEngineJob]::Add($script:Proc.Handle)) {
                Write-GLog ('engine job assign failed (win32 ' + [Runtime.InteropServices.Marshal]::GetLastWin32Error() + ')')
            }
        } catch { Write-GLog ('engine job assign: ' + $_.Exception.Message) }
    }

    if ($script:WatchTimer) { $script:WatchTimer.Stop() }
    $script:WatchTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:WatchTimer.Interval = [TimeSpan]::FromMilliseconds(700)
    $script:WatchTimer.Add_Tick({
      try {
        if (-not $script:Proc) { $script:WatchTimer.Stop(); return }
        if (-not $script:Proc.HasExited) {
            # Движок не должен держать интерфейс в «ПОДОЖДИТЕ…» вечно:
            # если адаптер отвалился и команда зависла, снимаем процесс сами.
            if ($script:EngineDeadline -and (Get-Date) -gt $script:EngineDeadline) {
                Write-GLog ('engine timeout, killing pid ' + $script:Proc.Id)
                try { Stop-Process -Id $script:Proc.Id -Force -ErrorAction Stop } catch { }
                $script:WatchTimer.Stop()
                $script:Proc = $null
                Set-Busy $false ''
                Update-Ui -ErrorAction SilentlyContinue
                Show-Toast 'Операция зависла и была прервана. Нажмите кнопку ещё раз.' 'err'
            }
            return
        }

        $script:WatchTimer.Stop()
        $script:Proc = $null
        $script:EngineDeadline = $null
        Set-Busy $false ''
        Update-Ui
        $state = $script:LastState

        if ($script:LastAction -eq 'On') {
            if ($state.Connected) {
                Show-Toast 'Готово! VPN для телевизора включён.' 'ok'
                Create-ParticleBurst
                Create-Confetti
                Spin-Logo
                Flash-Screen
                Start-RainbowBorder
            } else {
                $conflicts = Test-Conflicts
                if ($conflicts) {
                    $names = @($conflicts | ForEach-Object { 'zapret (winws)' }) -join ' и '
                    Write-GLog ('enable failed, conflicts found: ' + $names)
                    $answer = [System.Windows.MessageBox]::Show(
                        "Включить не удалось. Запущены: $names — они перехватывают трафик и рвут VPN-туннель.`n`nУбить их и повторить включение?",
                        'Aegis TV', 'YesNo', 'Warning')
                    if ($answer -eq 'Yes') {
                        Stop-Conflicts | Out-Null
                        Start-Engine 'On' 'Повторяю включение после очистки конфликтов:'
                    } else {
                        Show-Toast 'Не удалось включить. Проверьте лог TV-VPN.log.' 'err'; Glitch-Effect $Window.FindName('StateTitle'); Shake-Element $Window.FindName('CardPower')
                    }
                } else {
                    Show-Toast 'Не удалось включить. Проверьте лог TV-VPN.log.' 'err'; Glitch-Effect $Window.FindName('StateTitle'); Shake-Element $Window.FindName('CardPower')
                }
            }
        } elseif ($script:LastAction -eq 'Off') {
            Stop-RainbowBorder
            Show-Toast 'VPN для телевизора выключен. Wi-Fi оставлен включённым.' 'ok'
        } elseif ($script:LastAction -eq 'OffAll') {
            # полный перезапуск: после «выключить всё» даём стеку Wi-Fi/ICS
            # отвиснуть 5 секунд (проверено: без паузы связка вставает криво
            # и телевизор ловит ошибку 100), затем поднимаем шлюз заново
            if ($script:PendingRestart) {
                $script:PendingRestart = $false
                $healRestart = $script:PendingRestartHeal
                $script:PendingRestartHeal = $false
                Set-Busy $true 'Стек Wi-Fi отвисает, поднимаю шлюз заново…'
                Start-Sleep 5
                # Если это было автолечение и пользователь за паузу
                # выключил VPN — отменяем автоперезапуск.
                if ($healRestart -and (Test-VpnOffIntent)) {
                    Set-Busy $false ''
                    Update-Ui -ErrorAction SilentlyContinue
                    Show-Toast 'VPN выключен. Автоперезапуск отменён.' 'info'
                    return
                }
                # -Force: Busy уже выставлен для сообщения о паузе, но это
                # не отдельная операция — перезапуск должен стартовать.
                Start-Engine 'On' 'Включаю шлюз заново: хот-спот, туннель, маршруты…' -Force
                return
            }
            Show-Toast 'Всё выключено.' 'ok'
        }
      } catch {
        Set-Busy $false ''
        Update-Ui -ErrorAction SilentlyContinue
        Write-GLog ('watch tick error: ' + $_.Exception.ToString())
        Show-Toast ('Ошибка: ' + $_.Exception.Message) 'err'
      }
    })
    $script:WatchTimer.Start()
}

function Stop-EngineProcess {
    # Явная остановка на выходе: даже если Job Object недоступен, движок
    # не останется в фоне «включать VPN» после закрытия окна.
    $p = $script:Proc
    $script:Proc = $null
    $script:EngineDeadline = $null
    try { if ($script:WatchTimer) { $script:WatchTimer.Stop() } } catch { }
    if ($p) {
        try {
            if (-not $p.HasExited) {
                Write-GLog ('app exit: stopping engine pid ' + $p.Id)
                & taskkill.exe /PID $p.Id /T /F 2>$null | Out-Null
            }
        } catch { Write-GLog ('engine stop: ' + $_.Exception.Message) }
    }
}

$script:VpnToggle = Join-Path $env:LOCALAPPDATA 'vpn\vpn-toggle.ps1'

function Test-VpnOffIntent {
    # true = пользователь (или watchdog) явно выключил VPN. Автолечение
    # не имеет права включать его обратно.
    try {
        $f = Join-Path $env:LOCALAPPDATA 'vpn\vpn-state.json'
        $j = Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json
        return ($j.state -eq 'off' -and $j.reason -in @('user', 'stalled'))
    } catch { return $false }
}

function Set-VpnUserOff {
    # Единое намерение "выключено": его уважают движок, vpn-toggle и watchdog.
    # Пишем под общим мьютексом, чтобы не проиграть гонку финальному Set 'on'.
    $m = $null
    try {
        $f = Join-Path $env:LOCALAPPDATA 'vpn\vpn-state.json'
        $m = New-Object System.Threading.Mutex($false, 'Local\aegis-vpn-state')
        try { [void]$m.WaitOne([TimeSpan]::FromSeconds(5)) } catch [System.Threading.AbandonedMutexException] { }
        $o = [ordered]@{ state = 'off'; updated = (Get-Date).ToString('o'); reason = 'user' }
        $o | ConvertTo-Json -Compress | Set-Content $f -Encoding UTF8
        Write-GLog 'vpn state -> off (user)'
    } catch { Write-GLog ('vpn state write: ' + $_.Exception.Message) }
    finally {
        if ($m) { try { [void]$m.ReleaseMutex() } catch { }; try { $m.Dispose() } catch { } }
    }
}

function Start-VpnOffAsync {
    if (-not (Test-Path $script:VpnToggle)) { return }
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
            '-File', ('"' + $script:VpnToggle + '"'), '-Action', 'off'
        ) -WindowStyle Hidden | Out-Null
        Write-GLog 'vpn off helper started'
    } catch { Write-GLog ('vpn off helper: ' + $_.Exception.Message) }
}

function Start-EngineCleanupAsync {
    # После отмены могли остаться TUN-адаптер, маршруты и правила firewall.
    # Дочищаем их отдельным движком уже после остановки основного.
    try {
        $action = if ($script:LastAction -eq 'OffAll') { 'OffAll' } else { 'Off' }
        Start-Process -FilePath 'powershell.exe' -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
            '-File', ('"' + $script:Engine + '"'), '-Action', $action, '-Auto'
        ) -WindowStyle Hidden | Out-Null
        Write-GLog ('cleanup engine started: ' + $action)
    } catch { Write-GLog ('cleanup engine: ' + $_.Exception.Message) }
}

function Cancel-EngineForClose {
    # Закрытие окна во время длинного "включить" = отмена, а не работа
    # в фоне. Иначе VPN/прокси включается уже после закрытия приложения.
    if (-not $script:Busy -and -not ($script:Proc -and -not $script:Proc.HasExited)) { return }
    Write-GLog 'cancel: window closed during operation'
    Set-VpnUserOff
    Stop-EngineProcess
    Start-VpnOffAsync
    Start-EngineCleanupAsync
    Set-Busy $false ''
}

# ---------- настройки: открыть/закрыть ----------
$script:SettingsOpen = $false
function Open-Settings {
    if ($script:SettingsOpen) { return }
    $script:SettingsOpen = $true
    $ov = $Window.FindName('SettingsOverlay')
    $panel = $Window.FindName('SettingsPanel')
    $Window.FindName('ProfileBox').Text = $script:SettingsData.profileName
    $Window.FindName('SsidBox').Text = $script:SettingsData.ssid
    $Window.FindName('PassBox').Text = $script:SettingsData.password
    $ov.Visibility = 'Visible'
    $ov.Opacity = 0
    $panel.RenderTransform.X = 420
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.From = 0; $fade.To = 1
    $fade.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(220))
    $ov.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
    $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
    $slide.From = 420; $slide.To = 0
    $slide.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(300))
    $slide.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
    $panel.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $slide)
}
function Close-Settings {
    if (-not $script:SettingsOpen) { return }
    $script:SettingsOpen = $false
    $ov = $Window.FindName('SettingsOverlay')
    $panel = $Window.FindName('SettingsPanel')
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.From = 1; $fade.To = 0
    $fade.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(180))
    $fade.Add_Completed({ $Window.FindName('SettingsOverlay').Visibility = 'Collapsed' })
    $ov.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
    $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
    $slide.From = 0; $slide.To = 420
    $slide.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(220))
    $slide.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
    $panel.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $slide)
}

# ---------- трей ----------
$script:Tray = $null
$script:Exiting = $false
function Show-MainWindow {
    $Window.Show()
    $Window.WindowState = 'Normal'
    $Window.Activate()
    $Window.Topmost = $true
    $Window.Topmost = $false
}
function Initialize-Tray {
    try {
        $ni = New-Object System.Windows.Forms.NotifyIcon
        if (Test-Path $IconPath) {
            $ni.Icon = New-Object System.Drawing.Icon($IconPath)
        } else {
            $ni.Icon = [System.Drawing.SystemIcons]::Shield
        }
        $ni.Text = 'Aegis TV — VPN для телевизора'
        $ni.Visible = $true

        $menu = New-Object System.Windows.Forms.ContextMenuStrip
        $miOpen = New-Object System.Windows.Forms.ToolStripMenuItem('Открыть Aegis TV')
        $miOpen.Add_Click({ Show-MainWindow })
        [void]$menu.Items.Add($miOpen)
        $miRepair = New-Object System.Windows.Forms.ToolStripMenuItem('Починить окно')
        $miRepair.Add_Click({ Show-MainWindow; Repair-Ui; Show-Toast 'Окно восстановлено.' 'ok' })
        [void]$menu.Items.Add($miRepair)
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        $miOn = New-Object System.Windows.Forms.ToolStripMenuItem('Включить VPN')
        $miOn.Add_Click({ Show-MainWindow; Start-Engine 'On' 'Включаю шлюз…' })
        [void]$menu.Items.Add($miOn)

        $miOff = New-Object System.Windows.Forms.ToolStripMenuItem('Выключить VPN')
        $miOff.Add_Click({ Start-Engine 'Off' 'Выключаю VPN…' })
        [void]$menu.Items.Add($miOff)

        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Выход')
        $miExit.Add_Click({
            $script:Exiting = $true
            if ($script:Busy) {
                Set-VpnUserOff
                Start-VpnOffAsync
                Start-EngineCleanupAsync
            }
            Stop-EngineProcess
            if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() }
            $Window.Close()
        })
        [void]$menu.Items.Add($miExit)

        $ni.ContextMenuStrip = $menu
        $ni.Add_DoubleClick({ Show-MainWindow })
        $script:Tray = $ni
        Write-GLog 'tray ready'
    } catch {
        Write-GLog ('tray error: ' + $_.Exception.Message)
    }
}

function Hide-ToTray {
    $Window.Hide()
    if ($script:Tray) {
        try { $script:Tray.ShowBalloonTip(1600, 'Aegis TV', 'Свёрнуто в трей. Двойной щелчок — открыть.', 'None') } catch { }
    }
}

# ---------- события ----------
# Перетаскивание окна теперь делает сама Windows (WindowChrome), это плавно и без лагов.
$Window.FindName('BtnMin').Add_Click({ Hide-ToTray })
$Window.FindName('BtnClose').Add_Click({
    # Крестик = закрыть окно. Если идёт подключение — отменяем его,
    # чтобы движок не продолжал включать VPN/прокси в фоне.
    if ($script:Busy) { Cancel-EngineForClose }
    Hide-ToTray
})
$Window.FindName('BtnSettings').Add_Click({ Open-Settings })
$Window.FindName('BtnCloseSettings').Add_Click({ Close-Settings })
$Window.FindName('BtnCancelSettings').Add_Click({ Close-Settings })
$Window.FindName('BtnStarsStatic').Add_Click({ Set-StarsMode 'static' -Persist })
$Window.FindName('BtnStarsAnim').Add_Click({ Set-StarsMode 'anim' -Persist })
foreach ($themeKey in $script:ThemeOrder) {
    $themeBtn = $Window.FindName($script:ThemeButtonNames[$themeKey])
    if ($themeBtn) {
        $themeBtn.Add_Click({
            $name = [string]$this.Tag
            if ($name) { Set-Theme $name -Persist }
        })
    }
}
$Window.FindName('BtnRestartSettings').Add_Click({
    if ($script:Busy) { return }
    Close-Settings
    # перезапуск только Wi-Fi/шлюза: VPN не трогаем, чтобы не рвать
    # активное соединение. Лечит «залипший» хот-спот и -7 на ТВ.
    $script:PendingRestart = $true
    $script:PendingRestartHeal = $false
    Start-Engine 'OffAll' 'Перезапуск: выключаю Wi-Fi (VPN остаётся)…' -KeepVpn
})

$Window.FindName('BtnOpenLogs').Add_Click({
    try {
        Start-Process -FilePath 'explorer.exe' -ArgumentList $ScriptDir
    } catch {
        Show-Toast 'Не удалось открыть папку.' 'err'
    }
})

$Window.FindName('BtnTestConnection').Add_Click({
    if ($script:Busy) { return }
    Close-Settings
    Set-Busy $true 'Проверяю соединение с YouTube…'
    $testJob = Start-Job -ScriptBlock {
        try {
            $code = & curl.exe -s -o NUL -w '%{http_code}' --max-time 10 --socks5-hostname 127.0.0.1:10808 https://www.youtube.com/generate_204 2>$null
            return @{ Success = ($code -eq '204' -or $code -eq '200'); Code = $code }
        } catch {
            return @{ Success = $false; Code = 'error' }
        }
    }
    $testTimer = New-Object System.Windows.Threading.DispatcherTimer
    $testTimer.Interval = [TimeSpan]::FromMilliseconds(500)
    $testTimer.Add_Tick({
        if ($testJob.State -eq 'Completed') {
            $testTimer.Stop()
            $result = Receive-Job $testJob
            Remove-Job $testJob -Force
            Set-Busy $false ''
            Update-Ui
            if ($result.Success) {
                Show-Toast 'YouTube доступен через VPN!' 'ok'
            } else {
                Show-Toast ('YouTube недоступен. Код: ' + $result.Code) 'err'
            }
        }
    }.GetNewClosure())
    $testTimer.Start()
})
$Window.FindName('BtnSaveSettings').Add_Click({
    $prof = $Window.FindName('ProfileBox').Text.Trim()
    $ssid = $Window.FindName('SsidBox').Text.Trim()
    $pass = $Window.FindName('PassBox').Text
    if (-not $prof) { Show-Toast 'Введите название профиля.' 'err'; return }
    if ($ssid.Length -lt 1 -or $ssid.Length -gt 32) { Show-Toast 'Имя сети должно быть от 1 до 32 символов.' 'err'; return }
    if ($pass.Length -lt 8 -or $pass.Length -gt 63) { Show-Toast 'Пароль должен быть от 8 до 63 символов.' 'err'; return }
    Save-Settings -ProfileName $prof -Ssid $ssid -Password $pass
    $Window.FindName('SsidText').Text = $ssid
    $Window.FindName('PassText').Text = $pass
    Close-Settings
    Show-Toast 'Настройки сохранены. Применяю к Wi-Fi…' 'ok'
    $state = Get-State
    if ($state.Connected -or $state.Hotspot) {
        # Если VPN явно выключен, смена настроек не должна включать его
        # за пользователя. Новый SSID применится при следующем включении.
        if (Test-VpnOffIntent) {
            Show-Toast 'Настройки сохранены. VPN выключен — включите кнопкой, чтобы применить сеть.' 'info'
        } else {
            Start-Engine 'On' 'Применяю новое имя Wi-Fi…'
        }
    }
})

$Window.FindName('BtnToggle').Add_Click({
    if ($script:Busy) { return }
    if ($script:SettingsOpen) { Close-Settings }
    # glow burst on power button
    try {
        $powerGlow = $Window.FindName('PowerGlow')
        if ($powerGlow) {
            $burst = New-Object System.Windows.Media.Animation.DoubleAnimation
            $burst.From = 0.6; $burst.To = 0.12
            $burst.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(500))
            $burst.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
            $powerGlow.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $burst)
        }
    } catch { }
    $state = Get-State
    if ($state.Connected) {
        Start-Engine 'Off' 'Выключаю VPN для телевизора…'
    } else {
        Start-Engine 'On' 'Включаю шлюз… Если VPN выключен, это может занять до 2 минут.'
    }
})

$Window.FindName('BtnRefresh').Add_Click({
    Update-Ui
    Show-Toast 'Статус обновлён.' 'info'
})

$Window.FindName('BtnCopy').Add_Click({
    $s = Get-State
    Set-Clipboard -Value $s.Pass
    Show-Toast 'Пароль скопирован в буфер обмена.' 'ok'
})

    $Window.FindName('PillConflict').Add_Click({
        if ($script:Busy) { return }
        Set-Busy $true 'Убираю конфликты (zapret, Cloudflare WARP):'
        Start-Sleep -Milliseconds 300
        $killed = Stop-Conflicts
        Set-Busy $false ''
        Update-Ui
        if ($killed) {
            $note = ''
            if ($killed -contains 'warp-svc') { $note = ' Служба WARP отключена (она всё равно ломала VPN).' }
            Show-Toast ('Убито: ' + ($killed -join ', ') + '.' + $note + ' Если YouTube не ожил — нажмите кнопку заново.') 'ok'
        } else {
            Show-Toast 'Конфликтов больше нет.' 'ok'
        }
    })
    $Window.FindName('BtnGuide').Add_Click({
    if (Test-Path $Guide) { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $Guide + '"') }
    else { Show-Toast 'Файл инструкции не найден.' 'err' }
})

$Window.FindName('BtnOffAll').Add_Click({
    if ($script:Busy) { return }
    $r = [System.Windows.MessageBox]::Show(
        'Выключить VPN и Wi-Fi хот-спот? Телевизор потеряет сеть.',
        'Aegis TV', 'YesNo', 'Question')
    if ($r -eq [System.Windows.MessageBoxResult]::Yes) {
        Start-Engine 'OffAll' 'Выключаю всё…'
    }
})

$Window.Add_KeyDown({
    if ($_.Key -eq [System.Windows.Input.Key]::Escape) {
        if ($script:SettingsOpen) { Close-Settings } else { Hide-ToTray }
    }
    $ctrl = ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control)
    if ($_.Key -eq [System.Windows.Input.Key]::F5 -or ($_.Key -eq [System.Windows.Input.Key]::R -and $ctrl)) {
        Repair-Ui
        Show-Toast 'Окно восстановлено.' 'ok'
    }
})

$Window.Add_Closing({
    if (-not $script:Exiting) {
        $_.Cancel = $true
        # Если идёт подключение, закрытие окна отменяет его. Движок не
        # должен продолжать включать VPN/прокси после закрытия.
        if ($script:Busy) { Cancel-EngineForClose }
        Hide-ToTray
    }
})

# ---------- вступительная анимация ----------
function Play-Intro {
    $root = $Window.FindName('Root')
    # Окно непрозрачное, поэтому затемняем содержимое, а не Window.Opacity.
    # Если анимация сорвётся, окно всё равно останется видимым.
    $root.Opacity = 0
    $root.RenderTransformOrigin = New-Object System.Windows.Point(0.5, 0.5)
    $sc = New-Object System.Windows.Media.ScaleTransform(0.965, 0.965)
    $root.RenderTransform = $sc

    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.From = 0; $fade.To = 1
    $fade.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(180))
    $fade.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
    $root.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)

    $zoom = New-Object System.Windows.Media.Animation.DoubleAnimation
    $zoom.From = 0.975; $zoom.To = 1
    $zoom.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(220))
    $zoom.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
    $sc.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $zoom)
    $sc.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $zoom)

    Initialize-Stars
    Set-StarsMode $script:SettingsData.stars
    Set-Theme $script:SettingsData.theme
    Start-StarTwinkle
    Start-Breathe
    Start-AmbientGlow

    $cards = @('CardPower', 'CardWifi', 'CardStatus')
    $directions = @(-18, 18, 18)
    for ($i = 0; $i -lt $cards.Count; $i++) {
        $card = $Window.FindName($cards[$i])
        $delay = 60 + ($i * 70)
        $a = New-Object System.Windows.Media.Animation.DoubleAnimation
        $a.From = 0; $a.To = 1
        $a.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(320))
        $a.BeginTime = [TimeSpan]::FromMilliseconds($delay)
        $a.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
        $card.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $a)
        $tg = $card.RenderTransform
        if ($tg -and $tg.Children.Count -gt 1) {
            $ty = New-Object System.Windows.Media.Animation.DoubleAnimation
            $ty.From = $directions[$i]; $ty.To = 0
            $ty.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(360))
            $ty.BeginTime = [TimeSpan]::FromMilliseconds($delay)
            $ty.EasingFunction = New-Object System.Windows.Media.Animation.BackEase
            $ty.EasingFunction.Amplitude = 0.3
            $tg.Children[1].BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $ty)
            $sc = New-Object System.Windows.Media.Animation.DoubleAnimation
            $sc.From = 0.96; $sc.To = 1
            $sc.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(340))
            $sc.BeginTime = [TimeSpan]::FromMilliseconds($delay)
            $sc.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
            $tg.Children[0].BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $sc)
            $tg.Children[0].BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $sc)
        }
    }
}

# ---------- автообновление: опрос состояния в фоновом потоке ----------
# Get-State тяжёлый (CIM-запросы), на UI-потоке он фризил окно и анимации.
$script:StateShell = $null
$script:StateJob = $null

$script:GetStateScript = {
    param($Targets, $Ssid, $Pass)
    $ErrorActionPreference = 'SilentlyContinue'
    Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction SilentlyContinue
    [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime] | Out-Null
    $s = [ordered]@{
        Hotspot = $false; Alias = ''; Clients = 0
        Ssid = $Ssid; Pass = $Pass
        Vpn = $false; Port = 0
        Tun = $false; TunStatus = 'нет'
        Routes = 0; Connected = $false
    }
    $addr = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq '192.168.137.1' } | Select-Object -First 1
    if ($addr) { $s.Hotspot = $true; $s.Alias = $addr.InterfaceAlias }
    try {
        $conn = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
        if ($conn) {
            $tm = [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($conn)
            $cfg = $tm.GetCurrentAccessPointConfiguration()
            $s.Ssid = [string]$cfg.Ssid
            $s.Pass = [string]$cfg.Passphrase
            $s.Clients = [int]$tm.ClientCount
            if ([string]$tm.TetheringOperationalState -eq 'On') { $s.Hotspot = $true }
        }
    } catch { }
    foreach ($p in @(10808, 1080)) {
        $c = New-Object System.Net.Sockets.TcpClient
        try {
            $t = $c.ConnectAsync('127.0.0.1', $p)
            if ($t.Wait(300) -and $c.Connected) { $s.Vpn = $true; $s.Port = $p; break }
        } catch { } finally { $c.Close() }
    }
    $ad = Get-NetAdapter -Name 'AegisTvTun' -ErrorAction SilentlyContinue
    if ($ad) {
        $s.Tun = ($ad.Status -eq 'Up')
        $s.TunStatus = [string]$ad.Status
    }
    $s.Routes = @(Get-NetRoute -InterfaceAlias 'AegisTvTun' -ErrorAction SilentlyContinue |
        Where-Object { $Targets -contains $_.DestinationPrefix }).Count
    $s.Connected = ($s.Hotspot -and $s.Vpn -and $s.Tun -and ($s.Routes -gt 0))
    return $s
}

function Start-StateQuery {
    if ($script:StateJob -and -not $script:StateJob.IsCompleted) { return }
    $script:StateShell = [powershell]::Create()
    $null = $script:StateShell.AddScript($script:GetStateScript).
        AddArgument($Targets).
        AddArgument($script:SettingsData.ssid).
        AddArgument($script:SettingsData.password)
    $script:StateJob = $script:StateShell.BeginInvoke()
}

$script:RefreshTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:RefreshTimer.Interval = [TimeSpan]::FromSeconds(3)
$script:RefreshTimer.Add_Tick({
    try {
        if ($script:Busy -or $script:SettingsOpen -or $script:Dragging) { return }
        if (-not $script:StateJob) { Start-StateQuery; return }
        if ($script:StateJob.IsCompleted) {
            $st = $script:StateShell.EndInvoke($script:StateJob)
            $script:StateShell.Dispose()
            $script:StateShell = $null
            $script:StateJob = $null
            if ($st) { Update-Ui -State $st }
        }
    } catch {
        Write-GLog ('refresh tick error: ' + $_.Exception.Message)
        try { if ($script:StateShell) { $script:StateShell.Dispose() } } catch { }
        $script:StateShell = $null
        $script:StateJob = $null
    }
})
$script:RefreshTimer.Start()

# ---------- автопроверка каждые 3 минуты: сервер жив? путь телика жив? ----------
# Всё тяжёлое — в фоновом потокe (UI не замирает). При проблемах лечит само:
# мёртвый сервер — переключает на живой; залипший хот-спот — полный перезапуск.
$script:HealShell = $null
$script:HealJob = $null
$script:HealManualOffShown = $false

$script:HealScript = {
    param($HealTargets)
    $ErrorActionPreference = 'SilentlyContinue'
    $r = [ordered]@{ VpnLive = $false; PortOpen = $false; Fixed = $false; TvPath = $false; HasHotspot = $false }
    # Если порт 10808 закрыт — VPN выключен вручную. Его нельзя поднимать
    # автоматически: пользователь явно его выключил.
    $listen = Get-NetTCPConnection -LocalPort 10808 -State Listen -ErrorAction SilentlyContinue
    $r.PortOpen = [bool]$listen
    $code = & curl.exe -s -o NUL -w '%{http_code}' --max-time 8 --socks5-hostname 127.0.0.1:10808 https://www.youtube.com/generate_204 2>$null
    $r.VpnLive = ($code -eq '204' -or $code -eq '200')
    if (-not $r.VpnLive -and $r.PortOpen) {
        # сервер мёртв, но VPN включён — переключаемся на живой узел
        $sel = Join-Path $env:LOCALAPPDATA 'vpn\vpn-select-youtube.ps1'
        if (Test-Path $sel) {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $sel -Force 2>$null | Out-Null
        }
        Start-Sleep 3
        $code = & curl.exe -s -o NUL -w '%{http_code}' --max-time 8 --socks5-hostname 127.0.0.1:10808 https://www.youtube.com/generate_204 2>$null
        $r.VpnLive = ($code -eq '204' -or $code -eq '200')
        $r.Fixed = $r.VpnLive
        if ($r.VpnLive) { return $r }
    }
    # путь телика: пакет с адреса хот-спота должен доходить до Google через туннель
    $addr = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq '192.168.137.1' } | Select-Object -First 1
    if ($addr) {
        $r.HasHotspot = $true
        $c = New-Object System.Net.Sockets.TcpClient
        try {
            $c.Client.Bind((New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse('192.168.137.1')), 0))
            $t = $c.ConnectAsync('142.250.0.100', 443)
            if ($t.Wait(5000) -and $c.Connected) { $r.TvPath = $true }
        } catch { }
        finally { $c.Close() }
    }
    return $r
}

function Start-HealCheck {
    if ($script:HealJob -and -not $script:HealJob.IsCompleted) { return }
    $script:HealShell = [powershell]::Create()
    $null = $script:HealShell.AddScript($script:HealScript).AddArgument($Targets)
    $script:HealJob = $script:HealShell.BeginInvoke()
}

$script:HealTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:HealTimer.Interval = [TimeSpan]::FromSeconds(180)
$script:HealTimer.Add_Tick({
    try {
        if ($script:Busy -or $script:Dragging -or $script:SettingsOpen) { return }
        # лечим только когда шлюз должен работать; выключенный пользователем не трогаем
        if (-not ($script:LastState -and $script:LastState.Connected)) { return }
        # Явное "выключено" главнее любых проверок порта: не запускаем
        # включение, даже если старый sing-box ещё держит порт пару секунд.
        if (Test-VpnOffIntent) {
            if (-not $script:HealManualOffShown) {
                $script:HealManualOffShown = $true
                Show-Toast 'VPN отключён. Aegis TV сам его не включает — нажмите кнопку при необходимости.' 'info'
            }
            return
        }
        if (-not $script:HealJob) { Start-HealCheck; return }
        if ($script:HealJob.IsCompleted) {
            $r = $script:HealShell.EndInvoke($script:HealJob)
            $script:HealShell.Dispose()
            $script:HealShell = $null
            $script:HealJob = $null
            if (-not $r) { return }
            if ($r.VpnLive) { $script:HealManualOffShown = $false }
            if (-not $r.VpnLive) {
                if ($r.PortOpen) {
                    Show-Toast 'Автоисправление: сервер не отвечает, переподключаю…' 'info'
                    Start-Engine 'On' 'Автоисправление: переподключаю VPN-сервер…'
                } elseif (-not $script:HealManualOffShown) {
                    # VPN выключили руками — уважаем это и ничего не запускаем.
                    $script:HealManualOffShown = $true
                    Show-Toast 'VPN отключён. Aegis TV сам его не включает — нажмите кнопку при необходимости.' 'info'
                }
            } elseif ($r.Fixed) {
                Show-Toast ('Автоисправление: мёртвый сервер заменён на живой.') 'ok'
            } elseif ($r.HasHotspot -and -not $r.TvPath) {
                Show-Toast 'Автоисправление: путь телевизора отвис, перезапускаю шлюз…' 'info'
                $script:PendingRestart = $true
                $script:PendingRestartHeal = $true
                Start-Engine 'OffAll' 'Автоисправление: полный перезапуск шлюза…' -KeepVpn
            }
        }
    } catch {
        Write-GLog ('heal tick error: ' + $_.Exception.Message)
        try { if ($script:HealShell) { $script:HealShell.Dispose() } } catch { }
        $script:HealShell = $null; $script:HealJob = $null
    }
})
$script:HealTimer.Start()

# ---------- сторож конфликтов: показывает/прячет пилюлю ----------
$script:ConflictTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:ConflictTimer.Interval = [TimeSpan]::FromSeconds(5)
$script:ConflictTimer.Add_Tick({
    try {
        # GPU мог заняться игрой/оверлеем уже после запуска — следим постоянно
        if (-not $script:EffectsStripped -and -not $Render) {
            $t = [System.Windows.Media.RenderCapability]::Tier -shr 16
            if ($t -lt 2) {
                Write-GLog ('render tier dropped to ' + $t + ' — снимаю эффекты')
                Strip-Effects
            }
        }
        $found = @(Test-Conflicts)
        if ($found.Count -gt 0) {
            $names = @($found | ForEach-Object { 'zapret (winws)' })
            $pill = $Window.FindName('PillConflict')
            $tb = $pill.Template.FindName('PillText', $pill)
            if ($tb) { $tb.Text = ($names -join ' и ') + ' рвут VPN' }
            Show-Pill
        } else {
            Hide-Pill
        }
    } catch {
        Write-GLog ('conflict tick error: ' + $_.Exception.Message)
    }
})
$script:ConflictTimer.Start()

# ---------- страховка от «пустого» окна ----------
# Раньше здесь была заморозка анимаций и снимок окна на время переноса.
# Прозрачный слой WPF рисуется программно и давал лаги/чёрные кадры,
# поэтому окно теперь непрозрачное, а перенос делает сам DWM.
$script:Dragging = $false
$script:MotionPaused = $false

# Пока окно тащат, DWM двигает его сам. Если в этот момент на UI-потоке
# продолжают тикать таймеры и «вечные» анимации, WPF заново перерисовывает
# всё содержимое каждый кадр — отсюда ощущение лага. На время переноса
# останавливаем движение и снимаем бесконечные анимации, после — включаем.
function Suspend-VisualMotion {
    if ($script:MotionPaused) { return }
    $script:MotionPaused = $true
    $script:Dragging = $true
    Write-GLog 'drag start: animations paused'
    try { if ($script:StarTimer) { $script:StarTimer.Stop() } } catch { }
    try { if ($script:ThemeTimer) { $script:ThemeTimer.Stop() } } catch { }
    try { if ($script:RainbowTimer) { $script:RainbowTimer.Stop() } } catch { }
    try { if ($script:UptimeTimer) { $script:UptimeTimer.Stop() } } catch { }
    try { if ($script:GlitchTimer) { $script:GlitchTimer.Stop() } } catch { }
    try {
        $star = $Window.FindName('StarField')
        if ($star) { $star.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null) }
        $pg = $Window.FindName('PowerGlow')
        if ($pg) { $pg.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null) }
        foreach ($n in @('GlowA', 'GlowB')) {
            $g = $Window.FindName($n)
            if ($g) {
                $g.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
                if ($g.RenderTransform) {
                    $g.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $null)
                    $g.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $null)
                }
            }
        }
        $fd = $Window.FindName('FooterDot')
        if ($fd) { $fd.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null) }
        $pill = $Window.FindName('PillGlow')
        if ($pill) { $pill.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $null) }
        $lb = $Window.FindName('LogoBox')
        if ($lb) {
            if ($lb.Effect) {
                $lb.Effect.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $null)
                $lb.Effect.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $null)
            }
            if ($lb.RenderTransform) {
                $lb.RenderTransform.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $null)
                $lb.RenderTransform.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $null)
            }
        }
    } catch { }
}

function Resume-VisualMotion {
    if (-not $script:MotionPaused) { return }
    $script:MotionPaused = $false
    $script:Dragging = $false
    Write-GLog 'drag end: animations resumed'
    try {
        if ($script:ActiveTheme -ne 'stars') {
            if ($script:ThemeTimer) { $script:ThemeTimer.Start() }
        } elseif ($script:StarMode -eq 'anim') {
            Start-StarAnim
        }
    } catch { }
    try {
        if ($script:RainbowTimer -and -not $script:RainbowTimer.IsEnabled) { $script:RainbowTimer.Start() }
    } catch { }
    try {
        if ($script:UptimeTimer -and -not $script:UptimeTimer.IsEnabled) { $script:UptimeTimer.Start() }
    } catch { }
    try { $script:StarsTwinkle = $false; Start-StarTwinkle } catch { }
    try { $script:BreatheStarted = $false; Start-Breathe } catch { }
    try { $script:AmbientStarted = $false; Start-AmbientGlow } catch { }
    try { Set-FooterPulse ([bool]$script:DotPulsing) } catch { }
    try { if ($script:PillShown) { Start-PillPulse } } catch { }
    try {
        $connected = $false
        if ($script:LastState) { $connected = [bool]$script:LastState.Connected }
        if ($connected) { Start-LogoAnim $true }
    } catch { }
}

function Repair-Ui {
    try {
        $root = $Window.FindName('Root')
        if ($root) { $root.CacheMode = $null; $root.Visibility = 'Visible'; $root.Opacity = 1 }
        Update-Ui -ErrorAction SilentlyContinue
        Write-GLog 'ui repaired'
    } catch { Write-GLog ('ui repair error: ' + $_.Exception.Message) }
}

function Save-WindowPng {
    param([string]$Path)
    $root = $Window.FindName('Root')
    $root.UpdateLayout()
    $w = [int][Math]::Ceiling($root.ActualWidth)
    $h = [int][Math]::Ceiling($root.ActualHeight)
    $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($root)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Create)
    $enc.Save($fs)
    $fs.Close()
}

# Если WPF рендерит программно (Tier < 2 — GPU занят игрой, оверлеем или
# драйвер перегружен), тени-эффекты рисуются с квадратными артефактами.
# В этом режиме снимаем все эффекты, оставляя чистые градиенты — вид почти
# тот же, а артефактов нет.
function Strip-Effects {
    if ($script:EffectsStripped) { return }
    $script:EffectsStripped = $true
    try {
        $stack = New-Object System.Collections.Stack
        $stack.Push($Window)
        while ($stack.Count -gt 0) {
            $dep = $stack.Pop()
            foreach ($child in [System.Windows.Media.VisualTreeHelper]::GetChildren($dep)) {
                $stack.Push($child)
            }
            if ($dep.Effect) { $dep.Effect = $null }
        }
        Write-GLog 'software render: все тени-эффекты сняты'
    } catch { Write-GLog ('strip effects error: ' + $_.Exception.Message) }
}

$Window.Add_Loaded({
    Write-GLog 'window loaded'
    # Окно непрозрачное — значит WPF рисует через DWM аппаратно.
    # Углы скругляет сам DWM (Windows 11), без прозрачного слоя.
    if (-not $Render) {
        $Window.Activate()
        $Window.Topmost = $true
        $Window.Topmost = $false
        try {
            $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
            $round = 2   # DWMWCP_ROUND
            [void][AegisAppId]::DwmSetWindowAttribute($hwnd, 33, [ref]$round, 4)
            $dark = 1    # DWMWA_USE_IMMERSIVE_DARK_MODE
            [void][AegisAppId]::DwmSetWindowAttribute($hwnd, 20, [ref]$dark, 4)
            Write-GLog 'dwm corners applied'
        } catch { Write-GLog ('dwm corners: ' + $_.Exception.Message) }
    }
    # Хук на начало/конец переноса окна: пока окно тащат, анимации стоят.
    try {
        $hwndHook = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
        $src = [System.Windows.Interop.HwndSource]::FromHwnd($hwndHook)
        if ($src) {
            $src.AddHook([System.Windows.Interop.HwndSourceHook]{
                param([IntPtr]$h, [int]$msg, [IntPtr]$wParam, [IntPtr]$lParam, [ref]$handled)
                try {
                    if ($msg -eq 0x0231) { Suspend-VisualMotion }      # WM_ENTERSIZEMOVE
                    elseif ($msg -eq 0x0232) { Resume-VisualMotion }  # WM_EXITSIZEMOVE
                } catch { }
                return [IntPtr]::Zero
            })
            Write-GLog 'drag hook installed'
        }
    } catch { Write-GLog ('drag hook error: ' + $_.Exception.Message) }
    try {
        # в .NET Framework класс называется RenderCapability, Tier хранится в старших 16 битах
        $script:RenderTier = [System.Windows.Media.RenderCapability]::Tier -shr 16
        Write-GLog ('render tier: ' + $script:RenderTier + ' (2 = аппаратное ускорение)')
        if ($script:RenderTier -lt 2 -and -not $Render) { Strip-Effects }
    } catch { Write-GLog ('tier check error: ' + $_.Exception.Message) }
    Play-Intro

    # Свёрнутое окно не должно тратить кадры: останавливаем анимации.
    $Window.Add_StateChanged({
        try {
            if ($Window.WindowState -eq 'Minimized') { Suspend-VisualMotion }
            elseif ($Window.WindowState -eq 'Normal') { Resume-VisualMotion }
        } catch { }
    })

    # hover glow на карточках
    foreach ($cardName in @('CardPower', 'CardWifi', 'CardStatus')) {
        $card = $Window.FindName($cardName)
        if ($card) {
            $card.Add_MouseEnter({ Animate-CardGlow $this.Name $true }.GetNewClosure())
            $card.Add_MouseLeave({ Animate-CardGlow $this.Name $false }.GetNewClosure())
        }
    }

    # анимация Wi-Fi иконки
    $wifiIcon = $Window.FindName('CardWifi')
    if ($wifiIcon) {
        $wifiIcon.Add_MouseEnter({
            try {
                $chipDot = $Window.FindName('WifiChipDot')
                if ($chipDot -and $chipDot.RenderTransform.GetType().Name -ne 'ScaleTransform') {
                    $chipDot.RenderTransformOrigin = New-Object System.Windows.Point(0.5, 0.5)
                    $chipDot.RenderTransform = New-Object System.Windows.Media.ScaleTransform(1, 1)
                }
                if ($chipDot) {
                    $pulse = New-Object System.Windows.Media.Animation.DoubleAnimation
                    $pulse.From = 1; $pulse.To = 1.5
                    $pulse.Duration = New-Object System.Windows.Duration([TimeSpan]::FromMilliseconds(400))
                    $pulse.AutoReverse = $true
                    $chipDot.RenderTransform.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $pulse)
                    $chipDot.RenderTransform.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $pulse)
                }
            } catch { }
        })
    }

    if ($Render) {
        Update-Ui
        if ($RenderSettings) {
            Open-Settings
            Write-GLog ('render boxes: [' + $Window.FindName('ProfileBox').Text + '] [' + $Window.FindName('SsidBox').Text + '] [' + $Window.FindName('PassBox').Text + ']')
        }
        $script:RenderTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:RenderTimer.Interval = [TimeSpan]::FromMilliseconds(1300)
        $script:RenderTimer.Add_Tick({
            $script:RenderTimer.Stop()
            Save-WindowPng $Render
            $script:Exiting = $true
            $Window.Close()
        })
        $script:RenderTimer.Start()
        return
    }
    # скруглённая обрезка содержимого: панель настроек не должна торчать
    # из-за угла окна квадратным хвостом
    try {
        $rootEl = $Window.FindName('Root')
        $clipHost = $Window.FindName('RootClipHost')
        $script:ApplyRootClip = {
            try {
                $geo = New-Object System.Windows.Media.RectangleGeometry
                $geo.RadiusX = 20; $geo.RadiusY = 20
                $geo.Rect = New-Object System.Windows.Rect(0, 0, $rootEl.ActualWidth, $rootEl.ActualHeight)
                $clipHost.Clip = $geo
            } catch { }
        }
        $rootEl.Add_SizeChanged($script:ApplyRootClip)
        & $script:ApplyRootClip
        Write-GLog 'root clip applied'
    } catch { Write-GLog ('root clip: ' + $_.Exception.Message) }
    Initialize-Tray
    Update-Ui
    $script:UiReady = $true
    # Самопроверка после старта: содержимое окна не должно остаться скрытым.
    $script:StartupHeal = New-Object System.Windows.Threading.DispatcherTimer
    $script:StartupHeal.Interval = [TimeSpan]::FromSeconds(3)
    $script:StartupHeal.Add_Tick({
        $script:StartupHeal.Stop()
        try {
            $r = $Window.FindName('Root')
            if ($r -and ($r.Visibility -ne 'Visible' -or $r.Opacity -lt 0.5)) { Repair-Ui }
        } catch { }
    })
    $script:StartupHeal.Start()
    # пульс чипа и футера убран: у футера свой дышащий пульс через Set-FooterPulse,
    # статичные точки дешевле для рендера (не сбрасывают BitmapCache карточек)
    $s = Get-State
    if ($NoStart) {
        Show-Toast 'Тестовый запуск: VPN не трогаю.' 'info'
    }
    elseif ($s.Connected) {
        Show-Toast 'Шлюз уже работает. Можно смотреть YouTube.' 'ok'
    } else {
        # Сами VPN не включаем: пользователь мог специально его выключить.
        # Включение — только по кнопке или через меню в трее.
        Show-Toast 'VPN выключен. Нажмите кнопку, чтобы включить.' 'info'
    }
})

if ($Render) {
    $Window.ShowActivated = $false
    $Window.WindowStartupLocation = 'Manual'
    $Window.Left = -4000
    $Window.Top = 80
    $Window.ShowInTaskbar = $false
}

Write-GLog 'showing window'
try {
    Write-GLog ('render tier: ' + [System.Windows.Media.RenderCapabilities]::Tier + ' (2 = аппаратное ускорение)')
} catch { }

# глобальный предохранитель: неперехваченное исключение не должно ронять окно
$globalErrHandler = [System.Windows.Threading.DispatcherUnhandledExceptionEventHandler] {
    param($s, $e)
    try { Write-GLog ('dispatcher error: ' + $e.Exception.ToString() + ' | ' + $e.Exception.ScriptStackTrace) } catch { }
    $e.Handled = $true
}
[System.Windows.Threading.Dispatcher]::CurrentDispatcher.add_UnhandledException($globalErrHandler)

# чёрный ящик: закрываться окно может только через «Выход» в трее (или тестовый рендер).
# Всё остальное — логируем и отменяем, чтобы окно не исчезало молча.
$Window.Add_Closing({
    param($sender, $e)
    if (-not $script:Exiting) {
        try { Write-GLog 'UNEXPECTED close заблокирован (не было команды Выход)' } catch { }
        $e.Cancel = $true
    }
})

[void]$Window.ShowDialog()
# Любой путь выхода (трей, крестик, аварийное закрытие) сначала гасит движок.
Stop-EngineProcess
if ($script:Tray) { try { $script:Tray.Visible = $false; $script:Tray.Dispose() } catch { } }
Write-GLog 'window closed'
