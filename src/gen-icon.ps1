$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$dir = (Join-Path $env:LOCALAPPDATA 'vpn')
$icoPath = "$dir\app.ico"
$pngPath = "$dir\app.png"

function New-IconBitmap([int]$size) {
  $bmp = New-Object System.Drawing.Bitmap($size, $size)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = 'AntiAlias'
  $g.InterpolationMode = 'HighQualityBicubic'
  $g.PixelOffsetMode = 'HighQuality'
  $g.Clear([System.Drawing.Color]::Transparent)

  $rect = New-Object System.Drawing.Rectangle(0, 0, $size, $size)
  $path = New-Object System.Drawing.Drawing2D.GraphicsPath
  $r = [Math]::Max(2, [int]($size * 0.22))
  $d = $r * 2
  $path.AddArc(0, 0, $d, $d, 180, 90)
  $path.AddArc($size - $d, 0, $d, $d, 270, 90)
  $path.AddArc($size - $d, $size - $d, $d, $d, 0, 90)
  $path.AddArc(0, $size - $d, $d, $d, 90, 90)
  $path.CloseFigure()

  $c1 = [System.Drawing.Color]::FromArgb(37, 99, 235)
  $c2 = [System.Drawing.Color]::FromArgb(34, 211, 238)
  $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, $c1, $c2, 45.0)
  $g.FillPath($brush, $path)

  $s = $size
  $cx = $s / 2.0
  $shield = New-Object System.Drawing.Drawing2D.GraphicsPath
  $top = $s * 0.16
  $bottom = $s * 0.86
  $left = $s * 0.22
  $right = $s * 0.78
  $shield.AddLine($cx, $top, $right, $top + $s * 0.10)
  $shield.AddLine($right, $top + $s * 0.10, $right, $s * 0.48)
  $shield.AddBezier($right, $s * 0.48, $right, $s * 0.68, $cx + $s * 0.13, $bottom - $s * 0.06, $cx, $bottom)
  $shield.AddBezier($cx, $bottom, $cx - $s * 0.13, $bottom - $s * 0.06, $left, $s * 0.68, $left, $s * 0.48)
  $shield.AddLine($left, $s * 0.48, $left, $top + $s * 0.10)
  $shield.CloseFigure()

  $white = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
  $g.FillPath($white, $shield)

  $penW = [Math]::Max(1.4, $s * 0.075)
  $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(37, 99, 235), $penW)
  $pen.StartCap = 'Round'
  $pen.EndCap = 'Round'
  $pen.LineJoin = 'Round'
  $p1 = New-Object System.Drawing.PointF(($cx - $s * 0.14), ($s * 0.50))
  $p2 = New-Object System.Drawing.PointF(($cx - $s * 0.03), ($s * 0.61))
  $p3 = New-Object System.Drawing.PointF(($cx + $s * 0.16), ($s * 0.38))
  $g.DrawLines($pen, @($p1, $p2, $p3))

  $g.Dispose()
  $brush.Dispose()
  $white.Dispose()
  $pen.Dispose()
  $path.Dispose()
  $shield.Dispose()
  return $bmp
}

$png = New-IconBitmap 512
$png.Save($pngPath, [System.Drawing.Imaging.ImageFormat]::Png)
$png.Dispose()

$sizes = @(16, 24, 32, 48, 64, 128, 256)
$blobs = @()
foreach ($sz in $sizes) {
  $bmp = New-IconBitmap $sz
  $ms = New-Object System.IO.MemoryStream
  $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
  $blobs += ,@($sz, $ms.ToArray())
  $bmp.Dispose()
  $ms.Dispose()
}

$fs = [System.IO.File]::Create($icoPath)
$bw = New-Object System.IO.BinaryWriter($fs)
$bw.Write([UInt16]0)
$bw.Write([UInt16]1)
$bw.Write([UInt16]$blobs.Count)
$offset = 6 + 16 * $blobs.Count
foreach ($b in $blobs) {
  $sz = $b[0]
  $data = $b[1]
  $bw.Write([Byte]$(if ($sz -ge 256) { 0 } else { $sz }))
  $bw.Write([Byte]$(if ($sz -ge 256) { 0 } else { $sz }))
  $bw.Write([Byte]0)
  $bw.Write([Byte]0)
  $bw.Write([UInt16]1)
  $bw.Write([UInt16]32)
  $bw.Write([UInt32]$data.Length)
  $bw.Write([UInt32]$offset)
  $offset += $data.Length
}
foreach ($b in $blobs) { $bw.Write($b[1]) }
$bw.Flush()
$bw.Close()
$fs.Close()

Write-Output "icon: $icoPath"
Write-Output "png:  $pngPath"
