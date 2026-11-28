param([switch]$StartHidden)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$ErrorActionPreference = 'Stop'

$guiMutex = New-Object System.Threading.Mutex($false, 'Global\aegis-vpn-gui')
$guiAcquired = $false
try { $guiAcquired = $guiMutex.WaitOne(0) } catch { $guiAcquired = $true }
if (-not $guiAcquired) {
  if (-not $StartHidden) {
    try { Set-Content -Path (Join-Path $PSScriptRoot 'show.flag') -Value '1' -Encoding ASCII } catch {}
  }
  exit 0
}
Remove-Item (Join-Path $PSScriptRoot 'show.flag') -Force -ErrorAction SilentlyContinue

Add-Type @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

public class RoundPanel : Panel {
    public int Radius = 16;
    public Color FillColor = Color.FromArgb(22, 27, 34);
    public Color BorderColor = Color.FromArgb(48, 54, 61);
    public bool DrawBorder = true;
    public RoundPanel() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BackColor = Color.FromArgb(13, 16, 21);
    }
    public Color EffectiveBack() {
        Control p = Parent;
        while (p != null) {
            RoundPanel rp = p as RoundPanel;
            if (rp != null) return rp.FillColor;
            if (p.BackColor != Color.Transparent) return p.BackColor;
            p = p.Parent;
        }
        return BackColor;
    }
    public static GraphicsPath RoundF(RectangleF r, float rad) {
        float d = rad * 2f;
        GraphicsPath p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
    public static GraphicsPath Round(Rectangle r, int rad) {
        return RoundF(new RectangleF(r.X, r.Y, r.Width, r.Height), rad);
    }
    protected override void OnPaintBackground(PaintEventArgs e) {
        using (SolidBrush b = new SolidBrush(EffectiveBack())) e.Graphics.FillRectangle(b, ClientRectangle);
    }
    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        e.Graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
        RectangleF rf = new RectangleF(0.5f, 0.5f, Width - 1f, Height - 1f);
        using (GraphicsPath p = RoundF(rf, Radius)) {
            using (SolidBrush b = new SolidBrush(FillColor)) e.Graphics.FillPath(b, p);
            if (DrawBorder) using (Pen pen = new Pen(BorderColor, 1f)) e.Graphics.DrawPath(pen, p);
        }
    }
}

public class GlowButton : Button {
    public Color Accent = Color.FromArgb(59, 130, 246);
    public Color Accent2 = Color.FromArgb(34, 211, 238);
    public bool Secondary = false;
    private bool hover = false;
    private bool press = false;
    public GlowButton() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, false);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        BackColor = Color.FromArgb(13, 16, 21);
        ForeColor = Color.White;
        Font = new Font("Segoe UI", 9.5f, FontStyle.Bold);
        Cursor = Cursors.Hand;
        TabStop = false;
    }
    private Color EffectiveBack() {
        Control p = Parent;
        while (p != null) {
            RoundPanel rp = p as RoundPanel;
            if (rp != null) return rp.FillColor;
            if (p.BackColor != Color.Transparent) return p.BackColor;
            p = p.Parent;
        }
        return BackColor;
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; press = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { press = true; Invalidate(); base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { press = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnPaintBackground(PaintEventArgs e) {
        using (SolidBrush b = new SolidBrush(EffectiveBack())) e.Graphics.FillRectangle(b, ClientRectangle);
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        g.ResetClip();
        using (SolidBrush bg = new SolidBrush(EffectiveBack())) g.FillRectangle(bg, ClientRectangle);
        RectangleF rf = new RectangleF(0f, 0f, Width, Height);
        using (GraphicsPath p = RoundPanel.RoundF(rf, 10f)) {
            GraphicsState st = g.Save();
            g.SetClip(p, CombineMode.Replace);
            if (Secondary) {
                Color fill = Color.FromArgb(30, 36, 44);
                if (hover) fill = Color.FromArgb(38, 46, 56);
                if (press) fill = Color.FromArgb(24, 30, 38);
                using (SolidBrush b = new SolidBrush(fill)) g.FillPath(b, p);
            } else {
                Color c1 = press ? Color.FromArgb(29, 78, 216) : (hover ? Color.FromArgb(96, 165, 250) : Accent);
                Color c2 = press ? Color.FromArgb(14, 165, 183) : (hover ? Color.FromArgb(56, 224, 248) : Accent2);
                using (LinearGradientBrush b = new LinearGradientBrush(new RectangleF(0, 0, Width, Height), c1, c2, 25.0f)) g.FillPath(b, p);
            }
            g.Restore(st);
        }
        if (!Enabled) {
            using (SolidBrush b = new SolidBrush(Color.FromArgb(110, 13, 16, 21))) g.FillRectangle(b, ClientRectangle);
        }
        Color tc = Enabled ? ForeColor : Color.FromArgb(120, 126, 136);
        TextRenderer.DrawText(g, Text, Font, new Rectangle(0, 0, Width, Height), tc, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding);
    }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
}

public class StatusOrb : Control {
    public bool Active = true;
    public bool Busy = false;
    public StatusOrb() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BackColor = Color.FromArgb(22, 27, 34);
        Cursor = Cursors.Hand;
    }
    private Color EffectiveBack() {
        Control p = Parent;
        while (p != null) {
            RoundPanel rp = p as RoundPanel;
            if (rp != null) return rp.FillColor;
            if (p.BackColor != Color.Transparent) return p.BackColor;
            p = p.Parent;
        }
        return BackColor;
    }
    protected override void OnPaintBackground(PaintEventArgs e) {
        using (SolidBrush b = new SolidBrush(EffectiveBack())) e.Graphics.FillRectangle(b, ClientRectangle);
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        int s = Math.Min(Width, Height);
        float cx = Width / 2f, cy = Height / 2f;
        float R = s * 0.32f;
        Color inner1 = Active ? Color.FromArgb(34, 197, 94) : Color.FromArgb(100, 106, 116);
        Color inner2 = Active ? Color.FromArgb(21, 128, 61) : Color.FromArgb(64, 70, 80);
        if (Busy) { inner1 = Color.FromArgb(59, 130, 246); inner2 = Color.FromArgb(29, 78, 216); }
        for (int i = 7; i >= 1; i--) {
            float rr = R + i * (s * 0.022f);
            int alpha = Active ? 12 + i : 6 + i / 2;
            using (SolidBrush b = new SolidBrush(Color.FromArgb(alpha, inner1.R, inner1.G, inner1.B))) {
                g.FillEllipse(b, cx - rr, cy - rr, rr * 2, rr * 2);
            }
        }
        RectangleF cr = new RectangleF(cx - R, cy - R, R * 2, R * 2);
        using (LinearGradientBrush b = new LinearGradientBrush(cr, inner1, inner2, 60f)) g.FillEllipse(b, cr);
        using (Pen pen = new Pen(Color.FromArgb(60, 255, 255, 255), Math.Max(1f, s * 0.012f))) g.DrawEllipse(pen, cr);

        float top = cy - R * 0.52f, bot = cy + R * 0.56f, lef = cx - R * 0.40f, rig = cx + R * 0.40f;
        GraphicsPath sh = new GraphicsPath();
        sh.AddLine(cx, top, rig, top + R * 0.16f);
        sh.AddLine(rig, top + R * 0.16f, rig, cy + R * 0.02f);
        sh.AddBezier(rig, cy + R * 0.02f, rig, cy + R * 0.30f, cx + R * 0.18f, bot - R * 0.06f, cx, bot);
        sh.AddBezier(cx, bot, cx - R * 0.18f, bot - R * 0.06f, lef, cy + R * 0.30f, lef, cy + R * 0.02f);
        sh.AddLine(lef, cy + R * 0.02f, lef, top + R * 0.16f);
        sh.CloseFigure();
        using (SolidBrush b = new SolidBrush(Color.FromArgb(235, 255, 255, 255))) g.FillPath(b, sh);
        using (Pen pen = new Pen(Active ? Color.FromArgb(21, 128, 61) : Color.FromArgb(80, 86, 96), Math.Max(2f, s * 0.045f))) {
            pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round; pen.LineJoin = LineJoin.Round;
            g.DrawLines(pen, new PointF[] {
                new PointF(cx - R * 0.20f, cy - R * 0.02f),
                new PointF(cx - R * 0.02f, cy + R * 0.16f),
                new PointF(cx + R * 0.24f, cy - R * 0.18f)
            });
        }
        sh.Dispose();
    }
}
"@ -ReferencedAssemblies System.Drawing, System.Windows.Forms

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class ConsoleHider {
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
}
public class Dwm {
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int val, int size);
    public static void Dark(IntPtr h) {
        int on = 1;
        DwmSetWindowAttribute(h, 20, ref on, 4);
        DwmSetWindowAttribute(h, 19, ref on, 4);
        int cap = 0x0015100D;
        int txt = 0x00FFFFFF;
        DwmSetWindowAttribute(h, 35, ref cap, 4);
        DwmSetWindowAttribute(h, 36, ref txt, 4);
    }
}
"@
$cw = [ConsoleHider]::GetConsoleWindow()
if ($cw -ne [IntPtr]::Zero) { [void][ConsoleHider]::ShowWindow($cw, 0) }
$ErrorActionPreference = 'Continue'

[System.Windows.Forms.Application]::EnableVisualStyles()

$dir = (Join-Path $env:LOCALAPPDATA 'vpn')
$log = "$dir\watchdog.log"
$guiLog = "$dir\gui.log"
$node = 'C:\Program Files\nodejs\node.exe'
$keyFile = "$env:USERPROFILE\.ssh\lg_webos"
$icoPath = "$dir\app.ico"
$stateFile = "$dir\vpn-state.json"
$opLog = "$dir\vpn-op.log"
$serverFile = "$dir\server-youtube.json"

function GLog($m) { Add-Content $guiLog "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" }
[System.Windows.Forms.Application]::add_ThreadException({
  param($s, $e)
  GLog ("UI ERROR: " + $e.Exception.ToString())
})
[System.AppDomain]::CurrentDomain.add_UnhandledException({
  param($s, $e)
  Add-Content $guiLog "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') UNHANDLED: $($e.ExceptionObject.ToString())"
})

$cBg = [System.Drawing.Color]::FromArgb(13, 16, 21)
$cPanel = [System.Drawing.Color]::FromArgb(22, 27, 34)
$cText = [System.Drawing.Color]::FromArgb(230, 237, 243)
$cDim = [System.Drawing.Color]::FromArgb(139, 148, 158)
$cGreen = [System.Drawing.Color]::FromArgb(34, 197, 94)
$cRed = [System.Drawing.Color]::FromArgb(239, 68, 68)
$cYellow = [System.Drawing.Color]::FromArgb(245, 158, 11)
$cAccent = [System.Drawing.Color]::FromArgb(59, 130, 246)

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Aegis VPN'
$form.ClientSize = New-Object System.Drawing.Size(980, 720)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.BackColor = $cBg
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
if (Test-Path $icoPath) { $form.Icon = New-Object System.Drawing.Icon($icoPath) }

function L($text, $x, $y, $w, $h, $size, $bold, $color, $parent) {
  $l = New-Object System.Windows.Forms.Label
  $l.Text = $text
  $l.Location = New-Object System.Drawing.Point($x, $y)
  $l.Size = New-Object System.Drawing.Size($w, $h)
  $l.Font = New-Object System.Drawing.Font('Segoe UI', $size, $(if ($bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }))
  $l.ForeColor = $color
  $l.BackColor = [System.Drawing.Color]::Transparent
  if ($parent) { $parent.Controls.Add($l) } else { $form.Controls.Add($l) }
  return $l
}

# ---------- header ----------
$logo = New-Object System.Windows.Forms.PictureBox
$logo.Location = New-Object System.Drawing.Point(24, 20)
$logo.Size = New-Object System.Drawing.Size(42, 42)
$logo.SizeMode = 'Zoom'
$logo.BackColor = [System.Drawing.Color]::Transparent
if (Test-Path "$dir\app.png") {
  $img = [System.Drawing.Image]::FromFile("$dir\app.png")
  $logo.Image = $img
}
$form.Controls.Add($logo)
[void](L 'Aegis VPN' 76 18 300 26 15 $true $cText $null)
[void](L 'Защищённый доступ · домашняя сеть' 76 44 400 18 8.5 $false $cDim $null)

$topBadge = New-Object RoundPanel
$topBadge.Location = New-Object System.Drawing.Point(790, 22)
$topBadge.Size = New-Object System.Drawing.Size(166, 34)
$topBadge.FillColor = [System.Drawing.Color]::FromArgb(20, 42, 30)
$topBadge.BorderColor = [System.Drawing.Color]::FromArgb(34, 92, 56)
$topBadge.Radius = 17
$form.Controls.Add($topBadge)
$badgeText = L '●  ЗАЩИЩЕНО' 0 7 166 20 8.5 $true $cGreen $topBadge
$badgeText.TextAlign = 'MiddleCenter'

# ---------- hero ----------
$hero = New-Object RoundPanel
$hero.Location = New-Object System.Drawing.Point(24, 86)
$hero.Size = New-Object System.Drawing.Size(932, 262)
$hero.Radius = 18
$form.Controls.Add($hero)

$orb = New-Object StatusOrb
$orb.Location = New-Object System.Drawing.Point(10, 36)
$orb.Size = New-Object System.Drawing.Size(190, 190)
$hero.Controls.Add($orb)

$heroTitle = L 'VPN выключен' 218 34 480 32 18 $true $cText $hero
$heroSub = L 'Трафик идёт напрямую' 220 72 480 22 10 $false $cDim $hero
$heroIp = L 'IP: —' 220 104 400 22 11 $true $cText $hero
$heroPing = L 'Пинг: —     Скорость: —' 220 132 420 20 9 $false $cDim $hero
$heroNote = L 'Кнопка включает и выключает VPN. В играх оставляйте VPN выключенным.' 220 180 480 18 8 $false ([System.Drawing.Color]::FromArgb(90, 97, 108)) $hero

$btnToggle = New-Object GlowButton
$btnToggle.Text = 'Включить VPN'
$btnToggle.Location = New-Object System.Drawing.Point(718, 40)
$btnToggle.Size = New-Object System.Drawing.Size(180, 46)
$hero.Controls.Add($btnToggle)

$btnServer = New-Object GlowButton
$btnServer.Text = 'Сервер YouTube'
$btnServer.Secondary = $true
$btnServer.Location = New-Object System.Drawing.Point(718, 96)
$btnServer.Size = New-Object System.Drawing.Size(180, 36)
$btnServer.Enabled = $false
$hero.Controls.Add($btnServer)

$btnSpeed = New-Object GlowButton
$btnSpeed.Text = 'Тест скорости'
$btnSpeed.Secondary = $true
$btnSpeed.Location = New-Object System.Drawing.Point(718, 140)
$btnSpeed.Size = New-Object System.Drawing.Size(180, 34)
$btnSpeed.Enabled = $false
$hero.Controls.Add($btnSpeed)

# ---------- stat cards ----------
$statCards = @()
$statDefs = @(
  @{ Key = 'dns';   Title = 'DNS-СЕРВЕР' },
  @{ Key = 'tv';    Title = 'ТЕЛЕВИЗОР' },
  @{ Key = 'tvpx';  Title = 'ПРОКСИ НА ТВ' },
  @{ Key = 'chan';  Title = 'КАНАЛ VPN' }
)
$x = 24
foreach ($d in $statDefs) {
  $card = New-Object RoundPanel
  $card.Location = New-Object System.Drawing.Point($x, 362)
  $card.Size = New-Object System.Drawing.Size(224, 92)
  $card.Radius = 14
  $form.Controls.Add($card)
  [void](L $d.Title 18 14 188 16 7.5 $true $cDim $card)
  $val = L '—' 18 36 188 24 12 $true $cText $card
  $sub = L '' 18 62 188 16 8 $false $cDim $card
  $statCards += [pscustomobject]@{ Key = $d.Key; Value = $val; Sub = $sub }
  $x += 236
}

# ---------- actions ----------
$btnSetup = New-Object GlowButton
$btnSetup.Text = 'Настроить ТВ'
$btnSetup.Location = New-Object System.Drawing.Point(24, 470)
$btnSetup.Size = New-Object System.Drawing.Size(220, 44)
$form.Controls.Add($btnSetup)

$btnUnset = New-Object GlowButton
$btnUnset.Text = 'Снять прокси с ТВ'
$btnUnset.Secondary = $true
$btnUnset.Location = New-Object System.Drawing.Point(256, 470)
$btnUnset.Size = New-Object System.Drawing.Size(200, 44)
$form.Controls.Add($btnUnset)

$btnFolder = New-Object GlowButton
$btnFolder.Text = 'Папка с файлами'
$btnFolder.Secondary = $true
$btnFolder.Location = New-Object System.Drawing.Point(468, 470)
$btnFolder.Size = New-Object System.Drawing.Size(180, 44)
$form.Controls.Add($btnFolder)

$btnClearLog = New-Object GlowButton
$btnClearLog.Text = 'Очистить журнал'
$btnClearLog.Secondary = $true
$btnClearLog.Location = New-Object System.Drawing.Point(660, 470)
$btnClearLog.Size = New-Object System.Drawing.Size(160, 44)
$form.Controls.Add($btnClearLog)

$btnHide = New-Object GlowButton
$btnHide.Text = 'Скрыть'
$btnHide.Secondary = $true
$btnHide.Location = New-Object System.Drawing.Point(832, 470)
$btnHide.Size = New-Object System.Drawing.Size(124, 44)
$form.Controls.Add($btnHide)

# ---------- log ----------
$logCard = New-Object RoundPanel
$logCard.Location = New-Object System.Drawing.Point(24, 528)
$logCard.Size = New-Object System.Drawing.Size(932, 154)
$logCard.Radius = 14
$form.Controls.Add($logCard)
[void](L 'ЖУРНАЛ СОБЫТИЙ' 18 12 300 16 7.5 $true $cDim $logCard)

$logBox = New-Object System.Windows.Forms.TextBox
$logBox.Location = New-Object System.Drawing.Point(16, 32)
$logBox.Size = New-Object System.Drawing.Size(900, 108)
$logBox.Multiline = $true
$logBox.ReadOnly = $true
$logBox.ScrollBars = 'None'
$logBox.BackColor = [System.Drawing.Color]::FromArgb(16, 20, 26)
$logBox.ForeColor = [System.Drawing.Color]::FromArgb(170, 178, 190)
$logBox.Font = New-Object System.Drawing.Font('Consolas', 8.2)
$logBox.BorderStyle = 'None'
$logCard.Controls.Add($logBox)

$footer = L 'Aegis VPN · локальный шлюз 192.168.1.2 · DNS-over-HTTPS' 24 692 600 18 8 $false $cDim $null
$footerRight = L 'v1.0' 900 692 56 18 8 $false $cDim $null
$footerRight.TextAlign = 'MiddleRight'

# ---------- tray ----------
$tray = New-Object System.Windows.Forms.NotifyIcon
if (Test-Path $icoPath) { $tray.Icon = New-Object System.Drawing.Icon($icoPath) }
$tray.Text = 'Aegis VPN'
$tray.Visible = $true
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('Открыть панель')
$miToggle = $menu.Items.Add('Включить VPN')
$miServer = $menu.Items.Add('Сервер YouTube')
$miCheck = $menu.Items.Add('Проверить подключение')
$menu.Items.Add('-') | Out-Null
$miExit = $menu.Items.Add('Выход')
$tray.ContextMenuStrip = $menu

$script:exiting = $false
$script:ticks = 0
$script:jobCheck = $null
$script:jobTV = $null
$script:jobSpeed = $null
$script:actionJob = $null
$script:lastTV = $null
$script:lastPing = [datetime]::MinValue
$script:tvOnline = $false
$script:proxyUp = $false
$script:opProc = $null
$script:opBusy = $false
$script:serverName = ''

function Set-Stat($key, $value, $color, $sub) {
  $c = $statCards | Where-Object { $_.Key -eq $key }
  if ($c) {
    $c.Value.Text = $value
    $c.Value.ForeColor = $color
    $c.Sub.Text = $sub
  }
}

function Append-Log($text) {
  $logBox.AppendText("[$((Get-Date).ToString('HH:mm:ss'))] $text`r`n")
  $logBox.SelectionStart = $logBox.TextLength
  $logBox.ScrollToCaret()
}

function Get-State {
  try {
    $j = Get-Content $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json
    if ($j.state -in @('on', 'off', 'connecting')) { return $j }
  } catch {}
  return [pscustomobject]@{ state = 'off'; updated = '2000-01-01T00:00:00' }
}

function Set-State($s, $reason) {
  $m = $null
  try {
    $m = New-Object System.Threading.Mutex($false, 'Local\aegis-vpn-state')
    try { [void]$m.WaitOne([TimeSpan]::FromSeconds(5)) } catch [System.Threading.AbandonedMutexException] { }
    $o = [ordered]@{ state = $s; updated = (Get-Date).ToString('o') }
    if ($reason) { $o['reason'] = $reason }
    $o | ConvertTo-Json -Compress | Set-Content $stateFile -Encoding UTF8
  } finally {
    if ($m) { try { [void]$m.ReleaseMutex() } catch {}; try { $m.Dispose() } catch {} }
  }
}

function Stop-VpnForExit {
  # Закрытие панели = выключить VPN. Иначе watchdog продолжит держать
  # Happ/sing-box, и кажется, что VPN "сам включается" после закрытия.
  Set-State 'off' 'user'
  if ($script:opProc -and -not $script:opProc.HasExited) {
    try { & taskkill.exe /PID $script:opProc.Id /T /F 2>$null | Out-Null } catch {}
  }
  $offArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
    '-File', (Join-Path $dir 'vpn-toggle.ps1'), '-Action', 'off')
  try {
    Start-Process -FilePath 'powershell.exe' -ArgumentList $offArgs -WindowStyle Hidden | Out-Null
    Append-Log 'Выход: VPN выключается.'
  } catch {
    Append-Log ('Выход: не удалось запустить выключение: ' + $_.Exception.Message)
  }
}

function Get-ServerInfo {
  try {
    $j = Get-Content $serverFile -Raw -ErrorAction Stop | ConvertFrom-Json
    if ($j.server) { return $j }
  } catch {}
  return $null
}

function Start-VpnOp($action) {
  if ($script:opProc -and -not $script:opProc.HasExited) {
    if ($action -eq 'off') {
      # "Выключить" во время подключения = отмена. Гасим текущую
      # операцию, чтобы она не включила прокси после закрытия/отмены.
      Append-Log 'Отмена текущего подключения…'
      Set-State 'off' 'user'
      try { & taskkill.exe /PID $script:opProc.Id /T /F 2>$null | Out-Null } catch {}
    } else {
      Append-Log 'Дождитесь завершения текущей операции.'
      return
    }
  }
  if ($action -eq 'off') { Set-State 'off' 'user' } else { Set-State 'connecting' }
  $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (Join-Path $dir 'vpn-toggle.ps1'), '-Action', $action)
  if ($action -eq 'on') {
    # Время клика: "выключить", нажатое позже, отменит этот запуск,
    # даже если сам процесс on успел стартовать с задержкой.
    $args += @('-RequestedAt', (Get-Date).ToString('o'))
  }
  $script:opProc = Start-Process -FilePath 'powershell.exe' -ArgumentList $args -WindowStyle Hidden -PassThru
  $script:opBusy = $true
  $orb.Busy = $true
  $orb.Invalidate()
  $btnToggle.Enabled = $false
  $btnServer.Enabled = $false
  $btnSpeed.Enabled = $false
  $label = if ($action -eq 'off') { 'Выключение VPN…' } elseif ($action -eq 'select') { 'Выбор сервера YouTube…' } else { 'Подключение VPN…' }
  Append-Log $label
  $heroTitle.Text = $label
  $heroTitle.ForeColor = $cAccent
  $heroSub.Text = 'Это может занять до минуты'
  $badgeText.Text = '●  ПОДКЛЮЧЕНИЕ'
  $badgeText.ForeColor = $cAccent
  $topBadge.FillColor = [System.Drawing.Color]::FromArgb(18, 26, 45)
  $topBadge.BorderColor = [System.Drawing.Color]::FromArgb(37, 64, 120)
  $topBadge.Invalidate()
}

function Toggle-Vpn {
  $st = Get-State
  # Пока идёт подключение (в том числе из Aegis TV), кнопка должна
  # выключать/отменять его, а не запускать второе "включить".
  if ($st.state -eq 'on' -or $st.state -eq 'connecting') {
    Start-VpnOp 'off'
  } else {
    Start-VpnOp 'on'
  }
}

function Test-Port($port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try { $t = $c.ConnectAsync('127.0.0.1', $port); if ($t.Wait(600) -and $c.Connected) { return $true } } catch {}
  finally { $c.Close() }
  return $false
}

function Get-Tail($path, $n, $maxChars) {
  if (-not (Test-Path $path)) { return '' }
  $lines = Get-Content $path -Tail $n -ErrorAction SilentlyContinue
  $txt = ($lines -join "`r`n")
  if ($txt.Length -gt $maxChars) { $txt = $txt.Substring($txt.Length - $maxChars) }
  return $txt
}

function Country-Ru($code) {
  $map = @{ 'DE'='Германия'; 'NL'='Нидерланды'; 'US'='США'; 'GB'='Великобритания'; 'FR'='Франция'; 'FI'='Финляндия'; 'SE'='Швеция'; 'PL'='Польша'; 'TR'='Турция'; 'CH'='Швейцария'; 'AT'='Австрия'; 'CA'='Канада'; 'JP'='Япония'; 'SG'='Сингапур'; 'LV'='Латвия'; 'LT'='Литва'; 'EE'='Эстония'; 'RO'='Румыния'; 'BG'='Болгария'; 'CZ'='Чехия' }
  if ($code -and $map.ContainsKey($code.ToUpper())) { return $map[$code.ToUpper()] }
  return $code
}

$checkScript = {
  param($dir)
  $out = @{ proxy = $false; youtube = 0; dns = $false; ip = ''; geo = ''; cc = ''; ping = 0 }
  try {
    $r = & curl.exe -s -x http://127.0.0.1:1080 --connect-timeout 6 -m 12 -o NUL -w "%{http_code}" "https://cp.cloudflare.com/generate_204"
    $out.proxy = ($r -eq '204')
  } catch {}
  try {
    $r = & curl.exe -s -x http://127.0.0.1:1080 --connect-timeout 6 -m 20 -o NUL -w "%{http_code}" "https://www.youtube.com/"
    $out.youtube = [int]$r
  } catch {}
  try {
    $j = & curl.exe -s -x http://127.0.0.1:1080 --connect-timeout 6 -m 20 "https://ipinfo.io/json" | ConvertFrom-Json
    $out.ip = $j.ip
    $out.geo = $j.city
    $out.cc = $j.country
  } catch {}
  try {
    $d = Resolve-DnsName -Name 'www.youtube.com' -Server 127.0.0.1 -Type A -QuickTimeout -ErrorAction Stop
    $out.dns = [bool]($d | Where-Object { $_.IPAddress })
  } catch {}
  try {
    $vals = @()
    for ($k = 0; $k -lt 3; $k++) {
      $t = & curl.exe -s -o NUL -w "%{time_appconnect}" --connect-timeout 5 -m 8 -x http://127.0.0.1:1080 "https://cp.cloudflare.com/generate_204"
      $d = 0.0
      if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d) -and $d -gt 0) { $vals += $d }
    }
    if ($vals.Count -gt 0) {
      $sorted = $vals | Sort-Object
      $med = $sorted[[int][Math]::Floor($sorted.Count / 2)]
      $out.ping = [int][Math]::Round($med * 1000)
    }
  } catch {}
  $out | ConvertTo-Json -Compress
}

function Start-Check {
  if ($script:jobCheck -and $script:jobCheck.State -eq 'Running') { return }
  $script:jobCheck = Start-Job -ScriptBlock $checkScript -ArgumentList $dir
}

$tvScript = {
  param($node, $dir)
  & $node "$dir\tv-status.js" 2>&1 | Out-String
}

function Start-TVCheck {
  if ($script:jobTV -and $script:jobTV.State -eq 'Running') { return }
  if (-not (Test-Path $keyFile)) {
    Set-Stat 'tvpx' 'нет ключа' $cYellow 'нажмите «Настроить ТВ»'
    return
  }
  $script:jobTV = Start-Job -ScriptBlock $tvScript -ArgumentList $node, $dir
}

function Start-Action($name, $sb, $args) {
  if ($script:actionJob -and $script:actionJob.State -eq 'Running') {
    Append-Log 'Дождитесь завершения текущей операции.'
    return
  }
  Append-Log "[...] $name"
  $script:actionJob = Start-Job -ScriptBlock $sb -ArgumentList $args
  $script:actionJob | Add-Member -NotePropertyName ActionName -NotePropertyValue $name -Force
}

# ---------- events ----------
$btnToggle.Add_Click({ Toggle-Vpn })
$orb.Add_Click({ Toggle-Vpn })
$btnServer.Add_Click({
  $st = Get-State
  if ($st.state -ne 'on') {
    Append-Log 'Сначала включите VPN.'
    return
  }
  Start-VpnOp 'select'
})

$btnSpeed.Add_Click({
  if ($script:jobSpeed -and $script:jobSpeed.State -eq 'Running') { return }
  Append-Log 'Замер скорости через VPN (до 15 МБ)…'
  $btnSpeed.Enabled = $false
  $script:jobSpeed = Start-Job -ScriptBlock {
    param($dir)
    $r = & curl.exe -s -x http://127.0.0.1:1080 --connect-timeout 8 -m 40 -o NUL -w "%{speed_download}" "https://speed.cloudflare.com/__down?bytes=15000000"
    $r
  } -ArgumentList $dir
})

$btnSetup.Add_Click({
  $sb = {
    param($node, $dir)
    if (Test-Path "$env:USERPROFILE\.ssh\lg_webos") { $env:TV_WAIT_MIN = '0' } else { $env:TV_WAIT_MIN = '3' }
    & $node "$dir\tv-setup.js" 2>&1 | Out-String
  }
  Start-Action 'Настройка телевизора' $sb @($node, $dir)
})

$btnUnset.Add_Click({
  $sb = {
    param($node, $dir)
    & $node "$dir\tv-unset.js" 2>&1 | Out-String
  }
  Start-Action 'Снятие прокси с телевизора' $sb @($node, $dir)
})

$btnFolder.Add_Click({ Start-Process explorer.exe $dir })
$btnClearLog.Add_Click({ $logBox.Text = '' })
$btnHide.Add_Click({ $form.Hide() })

$tray.Add_DoubleClick({ $form.Show(); $form.WindowState = 'Normal'; $form.Activate() })
$miOpen.Add_Click({ $form.Show(); $form.WindowState = 'Normal'; $form.Activate() })
$miToggle.Add_Click({ Toggle-Vpn })
$miServer.Add_Click({ $st = Get-State; if ($st.state -eq 'on') { Start-VpnOp 'select' } })
$miCheck.Add_Click({ if ((Get-State).state -eq 'on') { Start-Check }; Start-TVCheck; $form.Show(); $form.Activate() })
$miExit.Add_Click({
  $script:exiting = $true
  Stop-VpnForExit
  $tray.Visible = $false
  $form.Close()
})

$form.Add_Activated({ try { [Dwm]::Dark($form.Handle) } catch {} })
$form.Add_Shown({
  try { [Dwm]::Dark($form.Handle) } catch {}
  $srv = Get-ServerInfo
  if ($srv -and $srv.server) { $script:serverName = [string]$srv.server }
  $st = Get-State
  Append-Log "Панель запущена. VPN: $($st.state). Мониторинг каждые 3 секунды."
  $tailTxt = Get-Tail $log 8 1200
  if ($tailTxt) { Append-Log ('watchdog: ' + (($tailTxt -split "`r?`n") | Select-Object -Last 4) -join ' | ') }
  if ($st.state -eq 'on') { Start-Check }
  Start-TVCheck

  if ($env:AEGIS_SHOT) {
    $script:shotTimer = New-Object System.Windows.Forms.Timer
    $script:shotTimer.Interval = 5000
    $script:shotTimer.Add_Tick({
      $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
      $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
      $bmp.Save($env:AEGIS_SHOT, [System.Drawing.Imaging.ImageFormat]::Png)
      $bmp.Dispose()
      $script:shotTimer.Stop()
      $script:exiting = $true
      $form.Close()
    })
    $script:shotTimer.Start()
  } elseif ($StartHidden) {
    $form.Hide()
    $tray.ShowBalloonTip(2500, 'Aegis VPN', 'VPN выключен. Панель свёрнута в трей.', 'Info')
  }
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 3000
$timer.Add_Tick({
  $showFlag = Join-Path $dir 'show.flag'
  if (Test-Path $showFlag) {
    Remove-Item $showFlag -Force -ErrorAction SilentlyContinue
    $form.Show()
    $form.WindowState = 'Normal'
    $form.Activate()
  }
  if ($script:opProc -and $script:opProc.HasExited) {
    $script:opProc = $null
    $script:opBusy = $false
    $tail = ''
    try { $tail = ((Get-Content $opLog -Tail 4 -ErrorAction Stop) -join ' | ') } catch {}
    if ($tail) { Append-Log ('VPN: ' + $tail) }
    if ((Get-State).state -eq 'on') { Start-Check; $srv = Get-ServerInfo; if ($srv -and $srv.server) { $script:serverName = [string]$srv.server } }
  }

  $st = Get-State
  $opRunning = ($script:opProc -and -not $script:opProc.HasExited)
  $sbOk = [bool](Get-Process sing-box -ErrorAction SilentlyContinue)
  $happOk = (Test-Port 10808) -and [bool](Get-Process Happ -ErrorAction SilentlyContinue)
  $proxyOk = (Test-Port 1080) -and $sbOk

  if ($st.state -eq 'connecting' -or $opRunning) {
    $orb.Active = $false
    $orb.Busy = $true
    $badgeText.Text = '●  ПОДКЛЮЧЕНИЕ'
    $badgeText.ForeColor = $cAccent
    $topBadge.FillColor = [System.Drawing.Color]::FromArgb(18, 26, 45)
    $topBadge.BorderColor = [System.Drawing.Color]::FromArgb(37, 64, 120)
    $btnToggle.Text = 'Подключение…'
    $btnToggle.Enabled = $false
    $btnServer.Enabled = $false
    $btnSpeed.Enabled = $false
    $heroIp.Text = 'IP: —'
    $heroPing.Text = 'Пинг: —     Скорость: —'
  } elseif ($st.state -eq 'on' -and $proxyOk) {
    $orb.Active = $true
    $orb.Busy = $false
    $heroTitle.Text = 'Защита включена'
    $heroTitle.ForeColor = $cText
    if (-not $script:proxyUp) {
      $heroSub.Text = if ($script:serverName) { "$($script:serverName) · Трафик зашифрован" } else { 'Трафик зашифрован' }
    }
    $badgeText.Text = '●  ЗАЩИЩЕНО'
    $badgeText.ForeColor = $cGreen
    $topBadge.FillColor = [System.Drawing.Color]::FromArgb(20, 42, 30)
    $topBadge.BorderColor = [System.Drawing.Color]::FromArgb(34, 92, 56)
    $btnToggle.Text = 'Выключить VPN'
    $btnToggle.Enabled = $true
    $btnServer.Enabled = $true
    $btnSpeed.Enabled = ($null -eq $script:jobSpeed)
  } elseif ($st.state -eq 'on') {
    $orb.Active = $false
    $orb.Busy = $false
    $heroTitle.Text = 'Нет соединения'
    $heroTitle.ForeColor = $cYellow
    $heroSub.Text = 'Ожидание восстановления канала…'
    $heroIp.Text = 'IP: —'
    $badgeText.Text = '●  НЕТ СВЯЗИ'
    $badgeText.ForeColor = $cYellow
    $topBadge.FillColor = [System.Drawing.Color]::FromArgb(45, 36, 18)
    $topBadge.BorderColor = [System.Drawing.Color]::FromArgb(92, 70, 26)
    $btnToggle.Text = 'Выключить VPN'
    $btnToggle.Enabled = $true
    $btnServer.Enabled = $false
    $btnSpeed.Enabled = $false
  } else {
    $orb.Active = $false
    $orb.Busy = $false
    $heroTitle.Text = 'VPN выключен'
    $heroTitle.ForeColor = $cText
    $heroSub.Text = 'Трафик идёт напрямую'
    $heroIp.Text = 'IP: —'
    $heroPing.Text = 'Пинг: —     Скорость: —'
    $badgeText.Text = '●  VPN ВЫКЛЮЧЕН'
    $badgeText.ForeColor = $cDim
    $topBadge.FillColor = [System.Drawing.Color]::FromArgb(28, 32, 39)
    $topBadge.BorderColor = [System.Drawing.Color]::FromArgb(52, 58, 68)
    $btnToggle.Text = 'Включить VPN'
    $btnToggle.Enabled = $true
    $btnServer.Enabled = $false
    $btnSpeed.Enabled = $false
  }
  $orb.Invalidate()
  $topBadge.Invalidate()
  $miToggle.Text = if ($st.state -in @('on', 'connecting')) { 'Выключить VPN' } else { 'Включить VPN' }
  $miServer.Enabled = ($st.state -eq 'on' -and -not $opRunning)

  if ($st.state -eq 'on' -and $proxyOk -and $proxyOk -ne $script:wasProxyUp -and $script:wasProxyUp -ne $null -and -not $script:wasProxyUp) {
    $tray.ShowBalloonTip(3000, 'Aegis VPN', 'Защита восстановлена', 'Info')
  }
  $script:wasProxyUp = ($st.state -eq 'on' -and $proxyOk)

  Set-Stat 'dns' $(if (Test-Port 53) { 'Работает' } else { 'Нет ответа' }) $(if (Test-Port 53) { $cGreen } else { $cRed }) 'шифрованные запросы'
  if ($st.state -eq 'on') {
    Set-Stat 'chan' $(if ($happOk) { 'Happ · активен' } else { 'Нет связи' }) $(if ($happOk) { $cGreen } else { $cRed }) 'локальный шлюз 10808'
  } else {
    Set-Stat 'chan' 'Выключен' $cDim 'VPN не активен'
  }

  if (((Get-Date) - $script:lastPing).TotalSeconds -ge 12) {
    $script:lastPing = Get-Date
    $ping = New-Object System.Net.NetworkInformation.Ping
    try { $script:tvOnline = ($ping.Send('192.168.1.50', 900).Status -eq 'Success') } catch { $script:tvOnline = $false }
    $ping.Dispose()
  }
  if ($script:tvOnline) {
    Set-Stat 'tv' 'В сети' $cGreen '192.168.1.50'
  } else {
    Set-Stat 'tv' 'Выключен' $cYellow 'ожидаю включения'
  }

  if ($script:lastTV) {
    if ($script:lastTV.ok) {
      $m = $script:lastTV.proxy.method
      if ($m -eq 'manual') {
        $srv = ''
        if ($script:lastTV.proxy.servers) { $srv = ($script:lastTV.proxy.servers -join ', ') }
        Set-Stat 'tvpx' 'Включён' $cGreen $srv
      } elseif ($m -eq 'direct') {
        Set-Stat 'tvpx' 'Выключен' $cYellow 'нажмите «Настроить ТВ»'
      } else {
        Set-Stat 'tvpx' $m $cYellow ''
      }
    }
  } elseif ((Test-Path $keyFile) -and -not $script:tvOnline) {
    Set-Stat 'tvpx' 'ожидание' $cDim 'ТВ не в сети'
  }

  if ($script:jobCheck -and $script:jobCheck.State -ne 'Running') {
    $raw = Receive-Job $script:jobCheck -ErrorAction SilentlyContinue | Out-String
    Remove-Job $script:jobCheck -Force -ErrorAction SilentlyContinue
    $script:jobCheck = $null
    if ((Get-State).state -ne 'on') { $raw = '' }
    try {
      $r = $raw | ConvertFrom-Json
      if ($r.proxy) {
        $geo = Country-Ru $r.cc
        if ($r.geo) { $geo = "$geo, $($r.geo)" }
        if ($r.ip) { $heroIp.Text = "IP: $($r.ip)" }
        if ($geo) {
          if ($script:serverName) { $heroSub.Text = "$($script:serverName) · $geo" }
          else { $heroSub.Text = "Трафик зашифрован · $geo" }
        }
        if ($r.ping -gt 0) {
          $suffix = 'Скорость: -'
          if ($heroPing.Text -match 'Скорость: .*') { $suffix = $Matches[0] }
          $heroPing.Text = "Пинг: $($r.ping) мс     $suffix"
        }
        Append-Log "Проверка: защита OK · YouTube $($r.youtube) · IP $($r.ip) ($geo) · DNS $(if ($r.dns) { 'OK' } else { 'FAIL' })"
      } else {
        $heroIp.Text = 'IP: нет связи'
        $heroSub.Text = 'Канал недоступен — выключите и включите VPN'
        Append-Log 'Проверка: прокси не отвечает'
      }
    } catch {}
  }

  if ($script:jobTV -and $script:jobTV.State -ne 'Running') {
    $raw = Receive-Job $script:jobTV -ErrorAction SilentlyContinue | Out-String
    Remove-Job $script:jobTV -Force -ErrorAction SilentlyContinue
    $script:jobTV = $null
    $line = ($raw -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1)
    if ($line) {
      try {
        $t = $line | ConvertFrom-Json
        $script:lastTV = $t
        if ($t.ok) {
          $p = $t.proxy
          $srv = if ($p.servers) { ($p.servers -join ', ') } else { '' }
          Append-Log "ТВ: $($t.iface) $($t.state), IP $($t.ip), прокси: $($p.method) $srv"
        }
      } catch {}
    }
  }

  if ($script:jobSpeed -and $script:jobSpeed.State -ne 'Running') {
    $raw = Receive-Job $script:jobSpeed -ErrorAction SilentlyContinue | Out-String
    Remove-Job $script:jobSpeed -Force -ErrorAction SilentlyContinue
    $script:jobSpeed = $null
    $onNow = ((Get-State).state -eq 'on')
    $btnSpeed.Enabled = $onNow
    $bps = 0.0
    [void][double]::TryParse($raw.Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$bps)
    if ($onNow -and $bps -gt 0) {
      $mbps = [Math]::Round(($bps * 8) / 1000000, 1)
      if ($heroPing.Text -match 'Скорость: .*') {
        $heroPing.Text = ($heroPing.Text -replace 'Скорость: .*', "Скорость: $mbps Мбит/с")
      } else {
        $heroPing.Text = $heroPing.Text + "     Скорость: $mbps Мбит/с"
      }
      Set-Stat 'chan' 'Happ • активен' $cGreen "$mbps Мбит/с"
      Append-Log "Скорость через VPN: $mbps Мбит/с"
    } elseif ($onNow) {
      Append-Log 'Не удалось измерить скорость'
    }
  }

  if ($script:actionJob -and $script:actionJob.State -ne 'Running') {
    $raw = Receive-Job $script:actionJob -ErrorAction SilentlyContinue | Out-String
    $job = $script:actionJob
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    $script:actionJob = $null
    Append-Log ('Результат: ' + $raw.Trim())
    if ($job.ActionName -eq 'Настройка телевизора' -or $job.ActionName -eq 'Снятие прокси с телевизора') { Start-TVCheck }
    if ((Get-State).state -eq 'on') { Start-Check }
  }

  if ($logBox.Text.Length -gt 60000) { $logBox.Text = '' }

  $script:ticks++
  if (($script:ticks % 20) -eq 0 -and (Get-State).state -eq 'on') { Start-Check }
  if (($script:ticks % 40) -eq 0) { Start-TVCheck }
})
$timer.Start()

$form.Add_FormClosing({
  param($s, $e)
  if (-not $script:exiting) {
    # Закрытие панели во время подключения = отмена. Иначе VPN
    # доделает включение уже после того, как пользователь закрыл окно.
    $st = Get-State
    if ($st.state -eq 'connecting') { Stop-VpnForExit }
    $e.Cancel = $true
    $form.Hide()
    $tray.ShowBalloonTip(2000, 'Aegis VPN', 'Панель свёрнута в трей', 'Info')
  }
})

GLog "started pid=$PID"
try {
  [System.Windows.Forms.Application]::Run($form)
} catch {
  GLog ("FATAL: " + $_.Exception.ToString())
} finally {
  GLog 'closed'
  $timer.Stop()
  $tray.Visible = $false
  $tray.Dispose()
  try { $guiMutex.ReleaseMutex() } catch {}
  try { $guiMutex.Dispose() } catch {}
}