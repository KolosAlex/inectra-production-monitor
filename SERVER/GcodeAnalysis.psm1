Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:AnalysisVersion = 6

if (-not ('InectraGcodeFastScanner' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

public sealed class InectraCutBlockFast {
    public double PlungeZ, MinX, MaxX, MinY, MaxY, MinZ, MaxZ;
    public int PointCount;
    public InectraCutBlockFast(double plungeZ, double x, double y) {
        PlungeZ = MinZ = MaxZ = plungeZ;
        MinX = MaxX = x; MinY = MaxY = y; PointCount = 1;
    }
    public void Add(double x, double y, double z) {
        if (x < MinX) MinX = x; if (x > MaxX) MaxX = x;
        if (y < MinY) MinY = y; if (y > MaxY) MaxY = y;
        if (z < MinZ) MinZ = z; if (z > MaxZ) MaxZ = z;
        PointCount++;
    }
}

public sealed class InectraGcodeScanFast {
    public List<InectraCutBlockFast> Blocks = new List<InectraCutBlockFast>();
    public double MinCutZ = double.PositiveInfinity;
    public double MaxCutZ = double.NegativeInfinity;
}

public static class InectraGcodeFastScanner {
    static readonly Regex Axis = new Regex("([XYZ])\\s*(-?\\d+(?:[.,]\\d+)?)", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    static readonly Regex Motion = new Regex("(?:^|\\s)G(0|1)(?=\\s|[XYZ])", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    static double Number(string value) { return double.Parse(value.Replace(',', '.'), CultureInfo.InvariantCulture); }

    public static InectraGcodeScanFast Scan(string path, double materialTop, double toolDiameter) {
        var result = new InectraGcodeScanFast();
        var mode = "G0"; double x = 0, y = 0, z = 0;
        var safeZ = materialTop + Math.Max(0.5, toolDiameter * 0.05);
        InectraCutBlockFast block = null;
        using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        using (var reader = new StreamReader(stream, Encoding.GetEncoding(1251), true)) {
            string line;
            while ((line = reader.ReadLine()) != null) {
                if (line.Length == 0 || line.TrimStart().StartsWith("(")) continue;
                double previousZ = z;
                var motion = Motion.Match(line);
                if (motion.Success) mode = "G" + motion.Groups[1].Value;
                var axes = Axis.Matches(line);
                if (axes.Count == 0) continue;
                bool hasX = false, hasY = false, hasZ = false;
                foreach (Match match in axes) {
                    char axis = char.ToUpperInvariant(match.Groups[1].Value[0]);
                    double value = Number(match.Groups[2].Value);
                    if (axis == 'X') { x = value; hasX = true; }
                    else if (axis == 'Y') { y = value; hasY = true; }
                    else if (axis == 'Z') { z = value; hasZ = true; }
                }
                if (block != null && hasZ && z >= safeZ) { result.Blocks.Add(block); block = null; }
                if (block == null && mode == "G1" && hasZ && z < materialTop - 0.05 && previousZ >= safeZ)
                    block = new InectraCutBlockFast(z, x, y);
                if (mode == "G1" && z < materialTop - 0.05) {
                    if (z < result.MinCutZ) result.MinCutZ = z;
                    if (z > result.MaxCutZ) result.MaxCutZ = z;
                }
                if (block != null && (hasX || hasY) && z < safeZ) block.Add(x, y, z);
            }
        }
        if (block != null) result.Blocks.Add(block);
        return result;
    }
}
'@
}

function Convert-InectraGcodeNumber {
    param([object]$Value)
    if ($null -eq $Value -or [string]$Value -eq '') { return 0.0 }
    $text = ([string]$Value).Trim().Replace(',', '.')
    $number = 0.0
    if ([double]::TryParse($text, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$number)) {
        return $number
    }
    return 0.0
}

function Get-InectraMedian {
    param([double[]]$Values)
    $ordered = @($Values | Sort-Object)
    if ($ordered.Count -eq 0) { return 0.0 }
    $middle = [int][math]::Floor($ordered.Count / 2)
    if (($ordered.Count % 2) -eq 1) { return [double]$ordered[$middle] }
    return ([double]$ordered[$middle - 1] + [double]$ordered[$middle]) / 2.0
}

function Get-InectraAnalysisKey {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function New-InectraCutBlock {
    param([double]$PlungeZ, [double]$X, [double]$Y)
    return [pscustomobject][ordered]@{
        PlungeZ = $PlungeZ
        MinX = $X
        MaxX = $X
        MinY = $Y
        MaxY = $Y
        MinZ = $PlungeZ
        MaxZ = $PlungeZ
        PointCount = 1
    }
}

function Add-InectraCutPoint {
    param([object]$Block, [double]$X, [double]$Y, [double]$Z)
    if ($X -lt [double]$Block.MinX) { $Block.MinX = $X }
    if ($X -gt [double]$Block.MaxX) { $Block.MaxX = $X }
    if ($Y -lt [double]$Block.MinY) { $Block.MinY = $Y }
    if ($Y -gt [double]$Block.MaxY) { $Block.MaxY = $Y }
    if ($Z -lt [double]$Block.MinZ) { $Block.MinZ = $Z }
    if ($Z -gt [double]$Block.MaxZ) { $Block.MaxZ = $Z }
    $Block.PointCount = [int]$Block.PointCount + 1
}

function Read-InectraGcodeMetadata {
    param([string]$Path)
    $metadata = [ordered]@{
        MaterialWidthMm = 0.0
        MaterialLengthMm = 0.0
        MaterialHeightMm = 0.0
        ToolDiameterMm = 0.0
        ToolDescription = ''
        FilenamePieces = 0
    }
    $nameText = [IO.Path]::GetFileNameWithoutExtension($Path)
    $quantityMatch = [regex]::Match($nameText, '(?i)(\d+)\s*ШТ')
    if ($quantityMatch.Success) { $metadata.FilenamePieces = [int]$quantityMatch.Groups[1].Value }

    $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::GetEncoding(1251), $true)
        try {
            for ($index = 0; $index -lt 100 -and -not $reader.EndOfStream; $index++) {
                $line = $reader.ReadLine()
                $materialMatch = [regex]::Match($line, '\(Material Size\)\s*\(X=([-\d.,]+),\s*Y=([-\d.,]+),\s*Z=([-\d.,]+)\)', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if ($materialMatch.Success) {
                    $metadata.MaterialWidthMm = Convert-InectraGcodeNumber $materialMatch.Groups[1].Value
                    $metadata.MaterialLengthMm = Convert-InectraGcodeNumber $materialMatch.Groups[2].Value
                    $metadata.MaterialHeightMm = Convert-InectraGcodeNumber $materialMatch.Groups[3].Value
                }
                $toolMatch = [regex]::Match($line, '\(Tool Number:\s*\d+\)\s*\(([-\d.,]+)\s*(?:мм|mm)\s*([^)]*)\)', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if ($toolMatch.Success) {
                    $metadata.ToolDiameterMm = Convert-InectraGcodeNumber $toolMatch.Groups[1].Value
                    $metadata.ToolDescription = $toolMatch.Groups[2].Value.Trim()
                }
            }
        }
        finally { $reader.Dispose() }
    }
    finally { $stream.Dispose() }
    return [pscustomobject]$metadata
}

function Get-InectraGcodeAnalysis {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$CacheRoot,
        [int64]$MaxBytes = 26214400
    )

    # Resolve-Path.Path adds a provider prefix to UNC paths in Windows
    # PowerShell 5 (Microsoft.PowerShell.Core\FileSystem::\\server\share).
    # System.IO APIs need the native provider path instead.
    $resolved = (Resolve-Path -LiteralPath $Path).ProviderPath
    $file = Get-Item -LiteralPath $resolved
    New-Item -ItemType Directory -Path $CacheRoot -Force | Out-Null
    $identity = '{0}|v{1}|{2}|{3}' -f $resolved.ToLowerInvariant(), $script:AnalysisVersion, $file.Length, $file.LastWriteTimeUtc.Ticks
    $cachePath = Join-Path $CacheRoot ((Get-InectraAnalysisKey $identity) + '.json')
    if (Test-Path -LiteralPath $cachePath) {
        try { return (Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch {}
    }

    $metadata = Read-InectraGcodeMetadata $resolved
    $result = [ordered]@{
        AnalysisVersion = $script:AnalysisVersion
        Path = $resolved
        ProgramName = [IO.Path]::GetFileNameWithoutExtension($resolved)
        FileLength = $file.Length
        LastWriteTimeUtc = $file.LastWriteTimeUtc.ToString('o')
        MaterialWidthMm = [double]$metadata.MaterialWidthMm
        MaterialLengthMm = [double]$metadata.MaterialLengthMm
        MaterialHeightMm = [double]$metadata.MaterialHeightMm
        MaterialAreaM2 = [math]::Round(([double]$metadata.MaterialWidthMm * [double]$metadata.MaterialLengthMm / 1000000.0), 6)
        ToolDiameterMm = [double]$metadata.ToolDiameterMm
        ToolDescription = [string]$metadata.ToolDescription
        FilenamePieces = [int]$metadata.FilenamePieces
        FirstPassZ = 0.0
        StepDownMm = 0.0
        MinCutZ = 0.0
        MaxCutZ = 0.0
        ProductHeightMm = 0.0
        FirstPassBlockCount = 0
        PackingZones = 0
        DetectedZones = [int]$metadata.FilenamePieces
        GeometryWidthMm = 0.0
        GeometryHeightMm = 0.0
        PieceAreaM2 = 0.0
        PieceVolumeM3 = 0.0
        ZoneConfidence = $(if ([int]$metadata.FilenamePieces -gt 0) { 'MEDIUM' } else { 'LOW' })
        AnalysisBasis = $(if ([int]$metadata.FilenamePieces -gt 0) { 'в имени УП: ' + [int]$metadata.FilenamePieces + ' шт' } else { '' })
        AnalyzedAtIso = [DateTimeOffset]::Now.ToString('o')
    }

    $materialTop = [double]$metadata.MaterialHeightMm
    if ($file.Length -le $MaxBytes -and $materialTop -gt 0) {
        $scan = [InectraGcodeFastScanner]::Scan($resolved, $materialTop, [double]$metadata.ToolDiameterMm)
        $blocks = $scan.Blocks
        $minCutZ = [double]$scan.MinCutZ
        $maxCutZ = [double]$scan.MaxCutZ

        if ($blocks.Count -gt 0) {
            $firstPassZ = [double](($blocks | Measure-Object -Property PlungeZ -Maximum).Maximum)
            $tolerance = [math]::Max(0.05, $materialTop * 0.002)
            $firstBlocks = @($blocks | Where-Object { [math]::Abs([double]$_.PlungeZ - $firstPassZ) -le $tolerance })
            $prepared = foreach ($block in $firstBlocks) {
                $width = [math]::Max(0, [double]$block.MaxX - [double]$block.MinX) + [double]$metadata.ToolDiameterMm
                $height = [math]::Max(0, [double]$block.MaxY - [double]$block.MinY) + [double]$metadata.ToolDiameterMm
                [pscustomobject]@{
                    WidthMm = $width
                    HeightMm = $height
                    Area = $width * $height
                    CenterX = ([double]$block.MinX + [double]$block.MaxX) / 2.0
                    CenterY = ([double]$block.MinY + [double]$block.MaxY) / 2.0
                    PointCount = [int]$block.PointCount
                }
            }
            $maxArea = if (@($prepared).Count) { [double](($prepared | Measure-Object -Property Area -Maximum).Maximum) } else { 0.0 }
            $maxPoints = if (@($prepared).Count) { [int](($prepared | Measure-Object -Property PointCount -Maximum).Maximum) } else { 0 }
            $valid = @($prepared | Where-Object {
                $_.WidthMm -gt [math]::Max(5, [double]$metadata.ToolDiameterMm) -and
                $_.HeightMm -gt [math]::Max(5, [double]$metadata.ToolDiameterMm) -and
                $_.PointCount -ge 10 -and
                ($maxArea -le 0 -or $_.Area -ge ($maxArea * 0.08)) -and
                ($maxPoints -le 0 -or $_.PointCount -ge [math]::Max(10, $maxPoints * 0.03))
            })

            $clusters = New-Object System.Collections.Generic.List[object]
            foreach ($block in @($valid | Sort-Object CenterY,CenterX)) {
                $found = $null
                foreach ($cluster in $clusters) {
                    $distance = [math]::Sqrt([math]::Pow([double]$cluster.CenterX - [double]$block.CenterX, 2) + [math]::Pow([double]$cluster.CenterY - [double]$block.CenterY, 2))
                    $mergeDistance = [math]::Max(2.0, [double]$metadata.ToolDiameterMm * 1.5)
                    if ($distance -le $mergeDistance) { $found = $cluster; break }
                }
                if ($null -eq $found) {
                    $clusters.Add([pscustomobject]@{
                        CenterX = [double]$block.CenterX
                        CenterY = [double]$block.CenterY
                        WidthMm = [double]$block.WidthMm
                        HeightMm = [double]$block.HeightMm
                        Area = [double]$block.Area
                    })
                }
                elseif ([double]$block.Area -gt [double]$found.Area) {
                    $found.CenterX = [double]$block.CenterX
                    $found.CenterY = [double]$block.CenterY
                    $found.WidthMm = [double]$block.WidthMm
                    $found.HeightMm = [double]$block.HeightMm
                    $found.Area = [double]$block.Area
                }
            }

            $geometryDetected = $clusters.Count
            $detected = $geometryDetected
            $basisParts = New-Object System.Collections.Generic.List[string]
            if ($detected -gt 0) { $basisParts.Add(('блоков первого прохода: ' + $detected)) }
            if ([int]$metadata.FilenamePieces -gt 0) { $basisParts.Add(('в имени УП: ' + [int]$metadata.FilenamePieces + ' шт')) }
            # Operators often put an explicit quantity in the roughing program
            # name (for example, "6ШТ"). It is more reliable than incidental
            # islands in the toolpath, so it wins while the geometric count is
            # retained in FirstPassBlockCount and the explanation.
            if ([int]$metadata.FilenamePieces -gt 0) { $detected = [int]$metadata.FilenamePieces }

            $geometryWidth = 0.0
            $geometryHeight = 0.0
            if ($clusters.Count -gt 0) {
                $geometryWidth = Get-InectraMedian @($clusters | ForEach-Object { [double]$_.WidthMm })
                $geometryHeight = Get-InectraMedian @($clusters | ForEach-Object { [double]$_.HeightMm })
            }
            $packingZones = 0
            if ($geometryWidth -gt 0 -and $geometryHeight -gt 0) {
                $packingTolerance = [math]::Max(2.0, [double]$metadata.ToolDiameterMm)
                $normalPacking = [math]::Floor(([double]$metadata.MaterialWidthMm + $packingTolerance) / $geometryWidth) * [math]::Floor(([double]$metadata.MaterialLengthMm + $packingTolerance) / $geometryHeight)
                $rotatedPacking = [math]::Floor(([double]$metadata.MaterialWidthMm + $packingTolerance) / $geometryHeight) * [math]::Floor(([double]$metadata.MaterialLengthMm + $packingTolerance) / $geometryWidth)
                $packingZones = [int][math]::Max($normalPacking, $rotatedPacking)
            }
            # Relief icons in the 300 mm class are laid out three per roughly
            # one-metre shield. Their toolpath may omit a safe retract between
            # repeated areas, so the block detector can see only two islands.
            # Cross-check the count against the stock layout for this size class.
            $longSide = [math]::Max($geometryWidth, $geometryHeight)
            $stockLongSide = [math]::Max([double]$metadata.MaterialWidthMm, [double]$metadata.MaterialLengthMm)
            if ([int]$metadata.FilenamePieces -le 0 -and $longSide -ge 270 -and $longSide -le 340 -and $stockLongSide -ge 900 -and $packingZones -eq 3) {
                if ($detected -ne 3) { $basisParts.Add(('раскладка щита: 3 изделия (' + [math]::Round($stockLongSide, 0) + ' / ' + [math]::Round($longSide, 0) + ' мм)')) }
                $detected = 3
            }
            $productHeight = if ([double]::IsInfinity($minCutZ)) { 0.0 } else { [math]::Min($materialTop, [math]::Max(0, $materialTop - $minCutZ)) }
            $confidence = 'LOW'
            if ($detected -gt 0 -and $clusters.Count -gt 0) { $confidence = 'MEDIUM' }
            if ($clusters.Count -ge 2 -and ([int]$metadata.FilenamePieces -le 0 -or [int]$metadata.FilenamePieces -eq $clusters.Count)) { $confidence = 'HIGH' }
            if ($clusters.Count -eq 1 -and [int]$metadata.FilenamePieces -eq 1) { $confidence = 'HIGH' }
            if ([int]$metadata.FilenamePieces -gt 0) { $confidence = 'HIGH' }
            if ($detected -eq 3 -and $packingZones -eq 3 -and $longSide -ge 270 -and $longSide -le 340) { $confidence = 'HIGH' }
            if ([int]$metadata.FilenamePieces -gt 0 -and $clusters.Count -gt 0 -and [int]$metadata.FilenamePieces -ne $clusters.Count) {
                $basisParts.Add(('расхождение: геометрия ' + $clusters.Count + ', имя ' + [int]$metadata.FilenamePieces))
            }

            $result.FirstPassZ = [math]::Round($firstPassZ, 4)
            $result.StepDownMm = [math]::Round($materialTop - $firstPassZ, 4)
            $result.MinCutZ = $(if ([double]::IsInfinity($minCutZ)) { 0.0 } else { [math]::Round($minCutZ, 4) })
            $result.MaxCutZ = $(if ([double]::IsInfinity($maxCutZ)) { 0.0 } else { [math]::Round($maxCutZ, 4) })
            $result.ProductHeightMm = [math]::Round($productHeight, 3)
            $result.FirstPassBlockCount = $firstBlocks.Count
            $result.PackingZones = $packingZones
            $result.DetectedZones = $detected
            $result.GeometryWidthMm = [math]::Round($geometryWidth, 3)
            $result.GeometryHeightMm = [math]::Round($geometryHeight, 3)
            $result.PieceAreaM2 = [math]::Round(($geometryWidth * $geometryHeight / 1000000.0), 6)
            $result.PieceVolumeM3 = [math]::Round(($geometryWidth * $geometryHeight * $productHeight / 1000000000.0), 8)
            $result.ZoneConfidence = $confidence
            $result.AnalysisBasis = $basisParts -join '; '
        }
    }
    elseif ($file.Length -gt $MaxBytes) {
        $result.AnalysisBasis = 'Файл больше лимита полного анализа; прочитан только заголовок'
    }
    else {
        $result.AnalysisBasis = 'В заголовке не найдена высота материала'
    }

    $result | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $cachePath -Encoding UTF8
    return [pscustomobject]$result
}

Export-ModuleMember -Function Get-InectraGcodeAnalysis
