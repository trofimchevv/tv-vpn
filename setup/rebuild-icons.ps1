param(
  [string]$VpnDir
)
# Пересобирает .ico: кадры 16..128 в BMP (DIB), 256 - PNG.
# Причина: иконки, где все размеры PNG, Explorer показывает как "белый лист"
# в мелком/списочном виде.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

function Get-IcoFrames([string]$path) {
  $b = [IO.File]::ReadAllBytes($path)
  $count = [BitConverter]::ToUInt16($b, 4)
  $result = @()
  for ($i = 0; $i -lt $count; $i++) {
    $o = 6 + 16 * $i
    $w = [int]$b[$o]; if ($w -eq 0) { $w = 256 }
    $h = [int]$b[$o + 1]; if ($h -eq 0) { $h = 256 }
    $bytes = [int][BitConverter]::ToUInt32($b, $o + 8)
    $off = [int][BitConverter]::ToUInt32($b, $o + 12)
    $fmt = 'other'
    if ($b[$off] -eq 0x89 -and $b[$off + 1] -eq 0x50) { $fmt = 'png' }
    elseif ($b[$off] -eq 0x28 -and $b[$off + 1] -eq 0) { $fmt = 'bmp' }
    $result += [pscustomobject]@{ Size = $w; Width = $w; Height = $h; Format = $fmt; Offset = $off; Bytes = $bytes }
  }
  return $result
}

function Get-FrameBitmap([byte[]]$all, [object]$frame) {
  $slice = New-Object byte[] $frame.Bytes
  [Array]::Copy($all, $frame.Offset, $slice, 0, $frame.Bytes)
  $ms = New-Object IO.MemoryStream(, $slice)
  try {
    $img = [System.Drawing.Image]::FromStream($ms)
    # Всегда 32bppArgb копия
    $bmp = New-Object System.Drawing.Bitmap($frame.Width, $frame.Height, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.DrawImage($img, 0, 0, $frame.Width, $frame.Height)
    $g.Dispose(); $img.Dispose()
    return $bmp
  } finally { $ms.Dispose() }
}

function Get-DibFrame([System.Drawing.Bitmap]$bmp) {
  $w = $bmp.Width; $h = $bmp.Height
  $rect = New-Object System.Drawing.Rectangle(0, 0, $w, $h)
  $data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  try {
    $stride = $data.Stride
    $raw = New-Object byte[] ($stride * $h)
    [Runtime.InteropServices.Marshal]::Copy($data.Scan0, $raw, 0, $raw.Length)
  } finally { $bmp.UnlockBits($data) }

  $xor = New-Object byte[] ($w * $h * 4)
  for ($y = 0; $y -lt $h; $y++) {
    $srcRow = $h - 1 - $y
    [Array]::Copy($raw, $srcRow * $stride, $xor, $y * $w * 4, $w * 4)
  }
  $andStride = ([int][Math]::Floor(($w + 31) / 32)) * 4
  $andMask = New-Object byte[] ($andStride * $h)

  $ms = New-Object IO.MemoryStream
  $bw = New-Object IO.BinaryWriter($ms)
  try {
    $bw.Write([uint32]40)
    $bw.Write([int32]$w)
    $bw.Write([int32]($h * 2))
    $bw.Write([uint16]1)
    $bw.Write([uint16]32)
    $bw.Write([uint32]0)
    $bw.Write([uint32]($w * $h * 4))
    $bw.Write([int32]0); $bw.Write([int32]0)
    $bw.Write([uint32]0); $bw.Write([uint32]0)
    $bw.Write($xor)
    $bw.Write($andMask)
    return $ms.ToArray()
  } finally { $bw.Dispose(); $ms.Dispose() }
}

function Convert-Icon([string]$path) {
  $all = [IO.File]::ReadAllBytes($path)
  $frames = Get-IcoFrames $path
  # исходные кадры по размеру (PNG или BMP)
  $sizes = @(16, 20, 24, 32, 40, 48, 64, 96, 128, 256)
  $prepared = @()
  foreach ($size in $sizes) {
    $f = $frames | Where-Object { $_.Size -eq $size } | Select-Object -First 1
    if (-not $f) { continue }
    $bmp = Get-FrameBitmap $all $f
    try {
      if ($size -eq 256) {
        # 256 оставляем PNG (оригинальные байты)
        $slice = New-Object byte[] $f.Bytes
        [Array]::Copy($all, $f.Offset, $slice, 0, $f.Bytes)
        $prepared += [pscustomobject]@{ Size = $size; Bytes = $slice }
      } else {
        $prepared += [pscustomobject]@{ Size = $size; Bytes = (Get-DibFrame $bmp) }
      }
    } finally { $bmp.Dispose() }
  }

  $ms = New-Object IO.MemoryStream
  $bw = New-Object IO.BinaryWriter($ms)
  try {
    $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$prepared.Count)
    $offset = 6 + 16 * $prepared.Count
    foreach ($p in $prepared) {
      $dim = if ($p.Size -ge 256) { 0 } else { $p.Size }
      $bw.Write([byte]$dim); $bw.Write([byte]$dim)
      $bw.Write([byte]0); $bw.Write([byte]0)
      $bw.Write([uint16]1); $bw.Write([uint16]32)
      $bw.Write([uint32]$p.Bytes.Length)
      $bw.Write([uint32]$offset)
      $offset += $p.Bytes.Length
    }
    foreach ($p in $prepared) { $bw.Write([byte[]]$p.Bytes) }
    $bw.Flush()
    $out = $ms.ToArray()
  } finally { $bw.Dispose(); $ms.Dispose() }

  [IO.File]::WriteAllBytes($path, $out)
  return [pscustomobject]@{ Path = $path; Sizes = ($prepared.Size -join ','); Length = $out.Length }
}

$icons = @('AegisTV-dark.ico', 'AegisTV-dark2.ico', 'app.ico')
foreach ($n in $icons) {
  $p = Join-Path $VpnDir $n
  if (-not (Test-Path -LiteralPath $p)) { Write-Output "skip $n (нет файла)"; continue }
  $r = Convert-Icon $p
  Write-Output ("{0}: {1} байт, кадры {2}" -f $n, $r.Length, $r.Sizes)
}
