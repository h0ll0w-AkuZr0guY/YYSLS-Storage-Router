[CmdletBinding()]
param(
    [ValidateSet('Snapshot', 'Compare')]
    [string]$Action = 'Snapshot',
    [string]$GameRoot = '',
    [ValidatePattern('^[a-z0-9_]+$')]
    [string]$Package = 'pvp',
    [string]$SnapshotPath = '',
    [string]$ReportPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $MyInvocation.MyCommand.Path -Parent

function Resolve-GameRoot {
    param([string]$RequestedRoot)
    if (-not [string]::IsNullOrWhiteSpace($RequestedRoot)) {
        return [IO.Path]::GetFullPath($RequestedRoot).TrimEnd('\')
    }
    $projectParent = Split-Path $projectRoot -Parent
    foreach ($candidate in @($projectParent, (Get-Location).Path, 'D:\yysls') | Select-Object -Unique) {
        if (Test-Path -LiteralPath (Join-Path $candidate 'yysls_medium\LocalData\Patch') -PathType Container) {
            return [IO.Path]::GetFullPath($candidate).TrimEnd('\')
        }
    }
    throw '无法自动识别游戏根目录，请显式提供 -GameRoot。'
}

function Get-ArrayProperty {
    param($Object, [string]$Name)
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return @() }
    return @($property.Value | ForEach-Object { [string]$_ })
}

function Test-ContainsString {
    param([string[]]$Values, [string]$Expected)
    return @($Values | Where-Object { $_ -eq $Expected }).Count -gt 0
}

function Get-EffectiveFileState {
    param([Parameter(Mandatory = $true)][IO.FileInfo]$Item)
    $isReparse = (($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
    $linkTarget = ''
    $effectivePath = $Item.FullName
    if ($isReparse) {
        $targetProperty = $Item.PSObject.Properties['Target']
        if ($null -ne $targetProperty -and $null -ne $targetProperty.Value) {
            $linkTarget = [string]@($targetProperty.Value)[0]
            if (-not [IO.Path]::IsPathRooted($linkTarget)) {
                $linkTarget = [IO.Path]::GetFullPath((Join-Path $Item.DirectoryName $linkTarget))
            }
            $effectivePath = $linkTarget
        }
    }

    [long]$logicalBytes = -1
    try {
        $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $stream = [IO.File]::Open($Item.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        try { $logicalBytes = $stream.Length } finally { $stream.Dispose() }
    }
    catch {
        $logicalBytes = -1
    }

    $effectiveWriteTime = $Item.LastWriteTimeUtc
    if (Test-Path -LiteralPath $effectivePath -PathType Leaf) {
        $effectiveWriteTime = (Get-Item -LiteralPath $effectivePath -Force).LastWriteTimeUtc
    }
    return [pscustomobject]@{
        SourcePath                = $Item.FullName
        Name                      = $Item.Name
        IsReparsePoint            = $isReparse
        LinkTarget                = $linkTarget
        LogicalBytes              = $logicalBytes
        SourceLastWriteTimeUtc     = $Item.LastWriteTimeUtc.ToString('o')
        EffectiveLastWriteTimeUtc  = $effectiveWriteTime.ToString('o')
    }
}

function Get-VolumeState {
    param([string]$Path)
    $root = [IO.Path]::GetPathRoot($Path)
    $drive = New-Object IO.DriveInfo($root)
    return [pscustomobject]@{
        Root       = $root
        FileSystem = $drive.DriveFormat
        FreeBytes  = [long]$drive.AvailableFreeSpace
        TotalBytes = [long]$drive.TotalSize
    }
}

function Get-ProbeState {
    param([string]$ResolvedGameRoot, [string]$PackageKey)
    $localData = Join-Path $ResolvedGameRoot 'yysls_medium\LocalData'
    $patchRoot = Join-Path $localData 'Patch'
    $configPath = Join-Path $localData 'patch_conf.json'
    if (-not (Test-Path -LiteralPath $patchRoot -PathType Container)) { throw "未找到资源目录：$patchRoot" }
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw "未找到分包状态：$configPath" }

    $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $installed = @(Get-ArrayProperty $config 'pkg_name_list')
    $downloading = @(Get-ArrayProperty $config 'downloading_list')
    $waiting = @(Get-ArrayProperty $config 'waiting_list')
    $files = @()
    foreach ($item in (Get-ChildItem -LiteralPath $patchRoot -Filter 'Patch*.mpk' -File -Force | Sort-Object Name)) {
        if ($item.BaseName -notmatch '^Patch\d+$') { continue }
        $files += Get-EffectiveFileState $item
    }
    $logs = @(Get-ChildItem -LiteralPath (Join-Path $localData 'patch_log') -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 8 |
        ForEach-Object {
            [pscustomobject]@{
                Path             = $_.FullName
                Bytes            = [long]$_.Length
                LastWriteTimeUtc = $_.LastWriteTimeUtc.ToString('o')
            }
        })

    return [pscustomobject]@{
        SchemaVersion = 1
        CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
        GameRoot      = $ResolvedGameRoot
        Package       = $PackageKey
        PackageState  = [pscustomobject]@{
            Installed   = Test-ContainsString $installed $PackageKey
            Downloading = Test-ContainsString $downloading $PackageKey
            Waiting     = Test-ContainsString $waiting $PackageKey
        }
        GameVolume    = Get-VolumeState $patchRoot
        PatchFiles    = $files
        PatchLogs     = $logs
    }
}

function Write-JsonAtomic {
    param([Parameter(Mandatory = $true)]$Value, [Parameter(Mandatory = $true)][string]$Path)
    $fullPath = [IO.Path]::GetFullPath($Path)
    $directory = Split-Path $fullPath -Parent
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }
    $temporaryPath = "$fullPath.partial"
    $Value | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temporaryPath -Encoding UTF8
    Move-Item -LiteralPath $temporaryPath -Destination $fullPath -Force
}

function New-ComparisonReport {
    param($Before, $After)
    $beforeByPath = @{}
    foreach ($file in @($Before.PatchFiles)) { $beforeByPath[[string]$file.SourcePath] = $file }
    $changed = @()
    $lostLinks = @()
    foreach ($afterFile in @($After.PatchFiles)) {
        $beforeFile = $beforeByPath[[string]$afterFile.SourcePath]
        if ($null -eq $beforeFile) { continue }
        if ([bool]$beforeFile.IsReparsePoint -and -not [bool]$afterFile.IsReparsePoint) {
            $lostLinks += $afterFile.SourcePath
        }
        if ([long]($beforeFile.LogicalBytes) -ne [long]($afterFile.LogicalBytes) -or
            [string]$beforeFile.EffectiveLastWriteTimeUtc -ne [string]$afterFile.EffectiveLastWriteTimeUtc) {
            $changed += [pscustomobject]@{
                Name             = $afterFile.Name
                WasRouted        = [bool]$beforeFile.IsReparsePoint
                IsRouted         = [bool]$afterFile.IsReparsePoint
                BeforeBytes      = [long]$beforeFile.LogicalBytes
                AfterBytes       = [long]$afterFile.LogicalBytes
                DeltaBytes       = [long]$afterFile.LogicalBytes - [long]$beforeFile.LogicalBytes
                LinkTarget       = [string]$afterFile.LinkTarget
            }
        }
    }
    $changedRouted = @($changed | Where-Object WasRouted)
    $changedLocal = @($changed | Where-Object { -not $_.WasRouted })
    [long]$routedDelta = 0
    [long]$localDelta = 0
    foreach ($file in $changedRouted) { $routedDelta += [long]$file.DeltaBytes }
    foreach ($file in $changedLocal) { $localDelta += [long]$file.DeltaBytes }
    return [pscustomobject]@{
        SchemaVersion       = 1
        Package             = [string]$After.Package
        BeforeCapturedAtUtc = [string]$Before.CapturedAtUtc
        AfterCapturedAtUtc  = [string]$After.CapturedAtUtc
        BeforePackageState  = $Before.PackageState
        AfterPackageState   = $After.PackageState
        GameFreeBytesDelta  = [long]$After.GameVolume.FreeBytes - [long]$Before.GameVolume.FreeBytes
        ChangedFileCount    = $changed.Count
        ChangedRoutedCount  = $changedRouted.Count
        ChangedRoutedBytes  = $routedDelta
        ChangedLocalCount   = $changedLocal.Count
        ChangedLocalBytes   = $localDelta
        LostLinkCount       = $lostLinks.Count
        LostLinks           = $lostLinks
        ChangedFiles        = $changed
        LatestPatchLogs     = $After.PatchLogs
    }
}

$resolvedGameRoot = Resolve-GameRoot $GameRoot
if ([string]::IsNullOrWhiteSpace($SnapshotPath)) {
    $SnapshotPath = Join-Path $projectRoot ".local\download-probe-$Package-before.json"
}

if ($Action -eq 'Snapshot') {
    $state = Get-ProbeState $resolvedGameRoot $Package
    Write-JsonAtomic $state $SnapshotPath
    Write-Host "官方下载基线已保存：$([IO.Path]::GetFullPath($SnapshotPath))" -ForegroundColor Green
    Write-Host "容器：$(@($state.PatchFiles).Count)，包状态：installed=$($state.PackageState.Installed) downloading=$($state.PackageState.Downloading) waiting=$($state.PackageState.Waiting)"
    exit 0
}

if (-not (Test-Path -LiteralPath $SnapshotPath -PathType Leaf)) {
    throw "未找到下载前基线：$SnapshotPath"
}
$before = Get-Content -LiteralPath $SnapshotPath -Raw -Encoding UTF8 | ConvertFrom-Json
$after = Get-ProbeState $resolvedGameRoot $Package
$report = New-ComparisonReport $before $after
if (-not [string]::IsNullOrWhiteSpace($ReportPath)) { Write-JsonAtomic $report $ReportPath }
$report | ConvertTo-Json -Depth 8
