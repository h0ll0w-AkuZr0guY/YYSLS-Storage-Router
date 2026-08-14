[CmdletBinding()]
param(
    [ValidateSet('Analyze', 'Migrate', 'Verify', 'Audit', 'Reconcile', 'Restore')]
    [string]$Action = 'Analyze',

    [string]$GameRoot = 'D:\yysls',

    [string]$StoreRoot = 'E:\yysls_extend\YYSLS-Storage-Router-data',

    [double]$MoveGiB = 0,

    [long]$MoveBytes = 0,

    [switch]$Execute,

    [switch]$AcceptCompatibilityRisk,

    [switch]$QuickVerify,

    [switch]$AcceptOfficialUpdates,

    [switch]$RepairMissingLinks,

    [string]$PlanLabel = '',

    [switch]$Interactive
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:ToolName = 'YYSLS Storage Router'
$script:ToolVersion = '0.3.0'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host "== $Text ==" -ForegroundColor Cyan
}

function Format-Bytes {
    param([long]$Bytes)

    if ($Bytes -ge 1TB) { return ('{0:N2} TiB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} KiB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Get-PropertySum {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][array]$Items,
        [Parameter(Mandatory = $true)][string]$PropertyName
    )

    [long]$sum = 0
    foreach ($item in $Items) {
        $sum += [long]$item.$PropertyName
    }
    return $sum
}

function Set-ObjectPropertyValue {
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        $Value
    )

    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) {
        $Object | Add-Member -MemberType NoteProperty -Name $Name -Value $Value
    }
    else {
        $property.Value = $Value
    }
}

function Get-NormalizedPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    $expanded = [Environment]::ExpandEnvironmentVariables($Path)
    return [IO.Path]::GetFullPath($expanded).TrimEnd('\')
}

function Test-PathInside {
    param(
        [Parameter(Mandatory = $true)][string]$Candidate,
        [Parameter(Mandatory = $true)][string]$Parent
    )

    $candidatePath = (Get-NormalizedPath $Candidate) + '\'
    $parentPath = (Get-NormalizedPath $Parent) + '\'
    return $candidatePath.StartsWith($parentPath, [StringComparison]::OrdinalIgnoreCase)
}

function Get-DriveInfoForPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    $root = [IO.Path]::GetPathRoot((Get-NormalizedPath $Path))
    if ([string]::IsNullOrWhiteSpace($root)) {
        throw "无法确定路径所在卷：$Path"
    }
    return New-Object IO.DriveInfo($root)
}

function Test-ReparsePoint {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $attributes = [IO.File]::GetAttributes($Path)
    return (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Get-PathItemLexical {
    param([Parameter(Mandatory = $true)][string]$Path)

    $normalizedPath = Get-NormalizedPath $Path
    $parent = Split-Path $normalizedPath -Parent
    $leaf = Split-Path $normalizedPath -Leaf
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { return $null }
    return @(Get-ChildItem -LiteralPath $parent -Force -ErrorAction Stop |
        Where-Object { $_.Name -ceq $leaf } |
        Select-Object -First 1)[0]
}

function Get-LinkTargetFromItem {
    param([Parameter(Mandatory = $true)]$Item)

    $targetProperty = $Item.PSObject.Properties['Target']
    if ($null -eq $targetProperty -or $null -eq $targetProperty.Value) { return $null }
    $target = @($targetProperty.Value)[0]
    if ([string]::IsNullOrWhiteSpace([string]$target)) { return $null }
    if (-not [IO.Path]::IsPathRooted([string]$target)) {
        $target = Join-Path $Item.DirectoryName ([string]$target)
    }
    return Get-NormalizedPath ([string]$target)
}

function Get-ReadableFileLength {
    param([Parameter(Mandatory = $true)][string]$Path)

    $stream = [IO.File]::Open(
        $Path,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Read,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        return [long]$stream.Length
    }
    finally {
        $stream.Dispose()
    }
}

function Get-LinkTargetPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    $item = Get-Item -LiteralPath $Path -Force
    $targetProperty = $item.PSObject.Properties['Target']
    if ($null -eq $targetProperty -or $null -eq $targetProperty.Value) { return $null }

    $target = $targetProperty.Value
    if ($target -is [array]) { $target = $target[0] }
    if ([string]::IsNullOrWhiteSpace([string]$target)) { return $null }
    return Get-NormalizedPath ([string]$target)
}

function Initialize-SymbolicLinkApi {
    if ('YyslsStorageRouter.NativeMethods' -as [type]) { return }

    $typeDefinition = @'
using System;
using System.Runtime.InteropServices;

namespace YyslsStorageRouter
{
    public static class NativeMethods
    {
        [DllImport("kernel32.dll", EntryPoint = "CreateSymbolicLinkW",
            CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.I1)]
        public static extern bool CreateSymbolicLink(
            string symbolicLinkName,
            string targetFileName,
            int flags);
    }
}
'@
    Add-Type -TypeDefinition $typeDefinition
}

function New-FileSymbolicLink {
    param(
        [Parameter(Mandatory = $true)][string]$LinkPath,
        [Parameter(Mandatory = $true)][string]$TargetPath
    )

    Initialize-SymbolicLinkApi

    # 0x2 requests unprivileged creation when Windows Developer Mode is enabled.
    # On an elevated shell this also succeeds. A second call without the flag
    # keeps compatibility with older supported Windows builds.
    $created = [YyslsStorageRouter.NativeMethods]::CreateSymbolicLink($LinkPath, $TargetPath, 0x2)
    if (-not $created) {
        $firstError = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $created = [YyslsStorageRouter.NativeMethods]::CreateSymbolicLink($LinkPath, $TargetPath, 0)
        if (-not $created) {
            $secondError = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            throw "创建文件符号链接失败（Win32: $secondError，首次: $firstError）。请以管理员身份运行，或开启 Windows 开发者模式。"
        }
    }
}

function Get-InstallationId {
    param([Parameter(Mandatory = $true)][string]$GameRootPath)

    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($GameRootPath.ToLowerInvariant())
        $hash = $sha.ComputeHash($bytes)
        $hex = -join ($hash | ForEach-Object { $_.ToString('x2') })
        return $hex.Substring(0, 12)
    }
    finally {
        $sha.Dispose()
    }
}

function Get-Paths {
    param(
        [Parameter(Mandatory = $true)][string]$GameRootPath,
        [Parameter(Mandatory = $true)][string]$StoreRootPath
    )

    $normalizedGameRoot = Get-NormalizedPath $GameRootPath
    $normalizedStoreRoot = Get-NormalizedPath $StoreRootPath
    $patchPath = Join-Path (Join-Path (Join-Path $normalizedGameRoot 'yysls_medium') 'LocalData') 'Patch'
    $installationId = Get-InstallationId $normalizedGameRoot
    $installStore = Join-Path $normalizedStoreRoot ("install-$installationId")
    $payloadPath = Join-Path $installStore 'Patch'
    $metadataPath = Join-Path $installStore '.yysls-router'

    return [pscustomobject]@{
        GameRoot      = $normalizedGameRoot
        StoreRoot     = $normalizedStoreRoot
        PatchPath     = $patchPath
        InstallStore  = $installStore
        PayloadPath   = $payloadPath
        MetadataPath  = $metadataPath
        ManifestPath  = Join-Path $metadataPath 'manifest.json'
        InstallId     = $installationId
    }
}

function Assert-Environment {
    param(
        [Parameter(Mandatory = $true)]$Paths,
        [switch]$RequireStore
    )

    if (-not (Test-Path -LiteralPath $Paths.GameRoot -PathType Container)) {
        throw "游戏根目录不存在：$($Paths.GameRoot)"
    }
    if (-not (Test-Path -LiteralPath $Paths.PatchPath -PathType Container)) {
        throw "未找到官方资源目录：$($Paths.PatchPath)"
    }
    if (Test-ReparsePoint $Paths.PatchPath) {
        throw "整个 Patch 目录已经是重解析点，本工具拒绝在未知链接结构上叠加迁移。"
    }
    if ((Test-PathInside $Paths.StoreRoot $Paths.GameRoot) -or
        (Test-PathInside $Paths.GameRoot $Paths.StoreRoot)) {
        throw '游戏目录和存储目录不能互相包含。'
    }

    $gameDrive = Get-DriveInfoForPath $Paths.GameRoot
    $storeDrive = Get-DriveInfoForPath $Paths.StoreRoot
    if ($gameDrive.DriveFormat -ne 'NTFS' -or $storeDrive.DriveFormat -ne 'NTFS') {
        throw "源卷和目标卷都必须是 NTFS。当前：$($gameDrive.Name) $($gameDrive.DriveFormat)，$($storeDrive.Name) $($storeDrive.DriveFormat)"
    }
    if ($gameDrive.Name -eq $storeDrive.Name) {
        throw '源目录和目标目录位于同一个卷，迁移不会释放源卷空间。'
    }
    if ($RequireStore -and -not (Test-Path -LiteralPath $Paths.StoreRoot -PathType Container)) {
        throw "存储目录不存在：$($Paths.StoreRoot)"
    }
}

function Get-RunningGameProcesses {
    param([Parameter(Mandatory = $true)][string]$GameRootPath)

    $result = @()
    foreach ($process in (Get-Process -ErrorAction SilentlyContinue)) {
        try {
            $path = $process.Path
            if (-not [string]::IsNullOrWhiteSpace($path) -and (Test-PathInside $path $GameRootPath)) {
                $result += [pscustomobject]@{
                    Name = $process.ProcessName
                    Id   = $process.Id
                    Path = $path
                }
            }
        }
        catch {
            # Protected system processes may not expose Path. They are unrelated
            # unless their executable can be proven to live under the game root.
        }
    }
    return @($result)
}

function Assert-GameStopped {
    param([Parameter(Mandatory = $true)][string]$GameRootPath)

    $running = @(Get-RunningGameProcesses $GameRootPath)
    if ($running.Count -gt 0) {
        $description = ($running | ForEach-Object { "$($_.Name) (PID $($_.Id))" }) -join ', '
        throw "检测到游戏目录内程序仍在运行：$description。请先正常退出游戏和启动器。"
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function New-Manifest {
    param([Parameter(Mandatory = $true)]$Paths)

    return [pscustomobject][ordered]@{
        SchemaVersion = 1
        ToolVersion   = $script:ToolVersion
        InstallationId = $Paths.InstallId
        GameRoot      = $Paths.GameRoot
        StoreRoot     = $Paths.StoreRoot
        CreatedUtc    = [DateTime]::UtcNow.ToString('o')
        UpdatedUtc    = [DateTime]::UtcNow.ToString('o')
        Entries       = @()
    }
}

function Read-Manifest {
    param(
        [Parameter(Mandatory = $true)]$Paths,
        [switch]$AllowMissing
    )

    if (-not (Test-Path -LiteralPath $Paths.ManifestPath -PathType Leaf)) {
        if ($AllowMissing) { return New-Manifest $Paths }
        throw "迁移清单不存在：$($Paths.ManifestPath)"
    }
    $manifest = Get-Content -LiteralPath $Paths.ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($manifest.SchemaVersion -ne 1) {
        throw "不支持的迁移清单版本：$($manifest.SchemaVersion)"
    }
    if ($manifest.InstallationId -ne $Paths.InstallId) {
        throw '迁移清单与当前游戏目录不匹配。'
    }
    if ($null -eq $manifest.Entries) { $manifest.Entries = @() }
    return $manifest
}

function Save-Manifest {
    param(
        [Parameter(Mandatory = $true)]$Manifest,
        [Parameter(Mandatory = $true)]$Paths
    )

    if (-not (Test-Path -LiteralPath $Paths.MetadataPath)) {
        New-Item -ItemType Directory -Path $Paths.MetadataPath -Force | Out-Null
    }
    $Manifest.UpdatedUtc = [DateTime]::UtcNow.ToString('o')
    $json = $Manifest | ConvertTo-Json -Depth 8
    $temporaryPath = $Paths.ManifestPath + '.tmp'
    [IO.File]::WriteAllText($temporaryPath, $json, $script:Utf8NoBom)
    Move-Item -LiteralPath $temporaryPath -Destination $Paths.ManifestPath -Force
}

function Get-RoutedEntries {
    param([Parameter(Mandatory = $true)]$Manifest)
    return @($Manifest.Entries | Where-Object { $_.Status -eq 'Routed' })
}

function Test-EntryPlanLabel {
    param(
        [Parameter(Mandatory = $true)]$Entry,
        [Parameter(Mandatory = $true)][string]$Label
    )

    $property = $Entry.PSObject.Properties['PlanLabel']
    if ($null -eq $property -or $null -eq $property.Value) { return $false }
    return ([string]$property.Value).Equals($Label, [StringComparison]::OrdinalIgnoreCase)
}

function Get-EntryPlanLabel {
    param([Parameter(Mandatory = $true)]$Entry)

    $property = $Entry.PSObject.Properties['PlanLabel']
    if ($null -eq $property -or $null -eq $property.Value) { return '' }
    return [string]$property.Value
}

function Select-RoutedEntries {
    param(
        [Parameter(Mandatory = $true)]$Manifest,
        [string]$Label = ''
    )

    $entries = @(Get-RoutedEntries $Manifest)
    if ([string]::IsNullOrWhiteSpace($Label)) { return $entries }
    return @($entries | Where-Object { Test-EntryPlanLabel -Entry $_ -Label $Label })
}

function Get-Candidates {
    param(
        [Parameter(Mandatory = $true)]$Paths,
        [Parameter(Mandatory = $true)]$Manifest
    )

    $alreadyRouted = @{}
    foreach ($entry in (Get-RoutedEntries $Manifest)) {
        $alreadyRouted[(Get-NormalizedPath $entry.SourcePath).ToLowerInvariant()] = $true
    }

    $candidates = @()
    foreach ($file in (Get-ChildItem -LiteralPath $Paths.PatchPath -File -Filter 'Patch*.mpk' -Force)) {
        if ($file.BaseName -notmatch '^Patch\d+$') { continue }
        if ($file.Length -lt 64MB) { continue }
        if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        if ($alreadyRouted.ContainsKey($file.FullName.ToLowerInvariant())) { continue }
        $candidates += $file
    }
    return @($candidates | Sort-Object -Property @{ Expression = 'Length'; Descending = $true }, Name)
}

function Select-CandidatesBySize {
    param(
        [Parameter(Mandatory = $true)][array]$Candidates,
        [Parameter(Mandatory = $true)][long]$TargetBytes
    )

    if ($TargetBytes -le 0) { throw '迁移目标大小必须大于 0。' }

    $remaining = New-Object Collections.ArrayList
    foreach ($candidate in $Candidates) { [void]$remaining.Add($candidate) }
    $selected = New-Object Collections.ArrayList
    [long]$selectedBytes = 0

    while ($selectedBytes -lt $TargetBytes -and $remaining.Count -gt 0) {
        [long]$need = $TargetBytes - $selectedBytes
        $fit = @($remaining | Where-Object { $_.Length -le $need } | Sort-Object Length -Descending | Select-Object -First 1)
        if ($fit.Count -eq 0) {
            $fit = @($remaining | Sort-Object Length | Select-Object -First 1)
        }
        $chosen = $fit[0]
        [void]$selected.Add($chosen)
        [void]$remaining.Remove($chosen)
        $selectedBytes += [long]$chosen.Length
    }

    if ($selectedBytes -lt $TargetBytes) {
        throw "可迁移候选文件不足：目标 $(Format-Bytes $TargetBytes)，候选合计 $(Format-Bytes $selectedBytes)。"
    }
    return @($selected)
}

function Get-RequestedMoveBytes {
    if ($MoveBytes -gt 0) { return [long]$MoveBytes }
    if ($MoveGiB -gt 0) { return [long][Math]::Ceiling($MoveGiB * 1GB) }
    return 4GB
}

function Show-Analysis {
    param([Parameter(Mandatory = $true)]$Paths)

    Assert-Environment $Paths
    $manifest = Read-Manifest $Paths -AllowMissing
    $candidates = @(Get-Candidates $Paths $manifest)
    $routed = @(Get-RoutedEntries $manifest)
    [long]$candidateBytes = Get-PropertySum -Items $candidates -PropertyName 'Length'
    [long]$routedBytes = Get-PropertySum -Items $routed -PropertyName 'Bytes'
    $gameDrive = Get-DriveInfoForPath $Paths.GameRoot
    $storeDrive = Get-DriveInfoForPath $Paths.StoreRoot

    Write-Section '环境'
    Write-Host "游戏目录：$($Paths.GameRoot)"
    Write-Host "资源目录：$($Paths.PatchPath)"
    Write-Host "扩展存储：$($Paths.StoreRoot)"
    Write-Host "源卷可用：$(Format-Bytes $gameDrive.AvailableFreeSpace)"
    Write-Host "目标卷可用：$(Format-Bytes $storeDrive.AvailableFreeSpace)"

    Write-Section '可迁移资源'
    Write-Host "候选容器：$($candidates.Count) 个，共 $(Format-Bytes $candidateBytes)"
    Write-Host "已路由容器：$($routed.Count) 个，共 $(Format-Bytes $routedBytes)"

    $sizeTag = Join-Path $Paths.PatchPath 'fenbao_sizes.tag'
    if (Test-Path -LiteralPath $sizeTag -PathType Leaf) {
        try {
            $sizes = Get-Content -LiteralPath $sizeTag -Raw -Encoding UTF8 | ConvertFrom-Json
            Write-Section '启动器逻辑包大小（只读）'
            foreach ($property in ($sizes.PSObject.Properties | Sort-Object Name)) {
                Write-Host ('{0,-12} {1,12}' -f $property.Name, (Format-Bytes ([long][double]$property.Value)))
            }
        }
        catch {
            Write-Warning "无法读取 fenbao_sizes.tag：$($_.Exception.Message)"
        }
    }
}

function Invoke-MigrateFile {
    param(
        [Parameter(Mandatory = $true)][IO.FileInfo]$File,
        [Parameter(Mandatory = $true)]$Manifest,
        [Parameter(Mandatory = $true)]$Paths,
        [string]$Label = ''
    )

    $sourcePath = Get-NormalizedPath $File.FullName
    $targetPath = Join-Path $Paths.PayloadPath $File.Name
    $partialPath = $targetPath + '.partial'
    $backupPath = Join-Path $Paths.PatchPath ('.yyslsrouter-backup-' + [guid]::NewGuid().ToString('N') + '-' + $File.Name)
    $entry = [pscustomobject][ordered]@{
        SourcePath          = $sourcePath
        TargetPath          = $targetPath
        Bytes               = [long]$File.Length
        Sha256              = $null
        PlanLabel           = $Label
        OriginalLastWriteUtc = $File.LastWriteTimeUtc.ToString('o')
        Status              = 'Copying'
        UpdatedUtc          = [DateTime]::UtcNow.ToString('o')
    }
    $Manifest.Entries += $entry
    Save-Manifest $Manifest $Paths

    try {
        if (Test-Path -LiteralPath $targetPath) {
            throw "目标文件已存在，拒绝覆盖：$targetPath"
        }
        if (Test-Path -LiteralPath $partialPath) {
            Remove-Item -LiteralPath $partialPath -Force
        }

        Write-Host "复制并校验 $($File.Name) ($(Format-Bytes $File.Length)) ..." -ForegroundColor Yellow
        Copy-Item -LiteralPath $sourcePath -Destination $partialPath
        [IO.File]::SetLastWriteTimeUtc($partialPath, $File.LastWriteTimeUtc)

        $sourceHash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash.ToLowerInvariant()
        $targetHash = (Get-FileHash -LiteralPath $partialPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($sourceHash -ne $targetHash) {
            throw "复制后 SHA-256 不一致：$($File.Name)"
        }
        if ((Get-Item -LiteralPath $partialPath).Length -ne $File.Length) {
            throw "复制后长度不一致：$($File.Name)"
        }

        Move-Item -LiteralPath $partialPath -Destination $targetPath
        $entry.Sha256 = $sourceHash
        $entry.Status = 'Copied'
        $entry.UpdatedUtc = [DateTime]::UtcNow.ToString('o')
        Save-Manifest $Manifest $Paths

        Move-Item -LiteralPath $sourcePath -Destination $backupPath
        try {
            New-FileSymbolicLink -LinkPath $sourcePath -TargetPath $targetPath
            if (-not (Test-ReparsePoint $sourcePath)) {
                throw "创建后的路径不是重解析点：$sourcePath"
            }
            $resolvedTarget = Get-LinkTargetPath $sourcePath
            if ($null -eq $resolvedTarget -or $resolvedTarget -ne (Get-NormalizedPath $targetPath)) {
                throw "符号链接目标不正确：$sourcePath"
            }
            if ((Get-ReadableFileLength $sourcePath) -ne $File.Length) {
                throw "通过链接读取到的长度不一致：$($File.Name)"
            }
        }
        catch {
            if (Test-Path -LiteralPath $sourcePath) {
                if (Test-ReparsePoint $sourcePath) { [IO.File]::Delete($sourcePath) }
            }
            Move-Item -LiteralPath $backupPath -Destination $sourcePath
            throw
        }

        Remove-Item -LiteralPath $backupPath -Force
        $entry.Status = 'Routed'
        $entry.UpdatedUtc = [DateTime]::UtcNow.ToString('o')
        $Manifest.Entries = @($Manifest.Entries | Where-Object {
            -not ($_.Status -eq 'Failed' -and
                (Get-NormalizedPath $_.SourcePath) -eq $sourcePath)
        })
        Save-Manifest $Manifest $Paths
        Write-Host "已路由：$($File.Name)" -ForegroundColor Green
    }
    catch {
        if (Test-Path -LiteralPath $partialPath) {
            Remove-Item -LiteralPath $partialPath -Force
        }
        if ((Test-Path -LiteralPath $backupPath) -and -not (Test-Path -LiteralPath $sourcePath)) {
            Move-Item -LiteralPath $backupPath -Destination $sourcePath
        }
        if ((Test-Path -LiteralPath $targetPath -PathType Leaf) -and
            (Test-Path -LiteralPath $sourcePath -PathType Leaf) -and
            -not (Test-ReparsePoint $sourcePath)) {
            Remove-Item -LiteralPath $targetPath -Force
        }
        if ($entry.Status -ne 'Routed') {
            $entry.Status = 'Failed'
            $entry.UpdatedUtc = [DateTime]::UtcNow.ToString('o')
            Save-Manifest $Manifest $Paths
        }
        throw
    }
}

function Invoke-Migrate {
    param([Parameter(Mandatory = $true)]$Paths)

    Assert-Environment $Paths
    Assert-GameStopped $Paths.GameRoot
    $manifest = Read-Manifest $Paths -AllowMissing
    $requestedBytes = Get-RequestedMoveBytes
    [long]$alreadyMappedBytes = 0
    if (-not [string]::IsNullOrWhiteSpace($PlanLabel)) {
        $labelEntries = @(Select-RoutedEntries -Manifest $manifest -Label $PlanLabel)
        $alreadyMappedBytes = Get-PropertySum -Items $labelEntries -PropertyName 'Bytes'
    }
    [long]$targetBytes = [Math]::Max([long]0, ([long]$requestedBytes - [long]$alreadyMappedBytes))
    if ($targetBytes -eq 0) {
        Write-Section '迁移计划'
        Write-Host "逻辑包标签：$PlanLabel"
        Write-Host "目标 $(Format-Bytes $requestedBytes) 已由现有映射满足（当前 $(Format-Bytes $alreadyMappedBytes)），不会重复迁移。" -ForegroundColor Green
        return
    }
    $candidates = @(Get-Candidates $Paths $manifest)
    $selected = @(Select-CandidatesBySize -Candidates $candidates -TargetBytes $targetBytes)
    [long]$selectedBytes = Get-PropertySum -Items $selected -PropertyName 'Length'
    $storeDrive = Get-DriveInfoForPath $Paths.StoreRoot
    [long]$requiredSpace = $selectedBytes + 256MB

    if ($storeDrive.AvailableFreeSpace -lt $requiredSpace) {
        throw "目标卷空间不足：需要至少 $(Format-Bytes $requiredSpace)，当前可用 $(Format-Bytes $storeDrive.AvailableFreeSpace)。"
    }

    Write-Section '迁移计划'
    if (-not [string]::IsNullOrWhiteSpace($PlanLabel)) {
        Write-Host "逻辑包标签：$PlanLabel"
        if ($alreadyMappedBytes -gt 0) {
            Write-Host "已有映射：$(Format-Bytes $alreadyMappedBytes)；本次补足：$(Format-Bytes $targetBytes)"
        }
    }
    Write-Host "计划迁移：$($selected.Count) 个完整 .mpk 容器，共 $(Format-Bytes $selectedBytes)"
    Write-Host "目标位置：$($Paths.PayloadPath)"
    $selected | Select-Object Name, @{N = 'Size'; E = { Format-Bytes $_.Length } } | Format-Table -AutoSize

    if (-not $Execute) {
        Write-Host '当前为预演，没有移动任何文件。确认后加 -Execute -AcceptCompatibilityRisk。' -ForegroundColor Yellow
        return
    }
    if (-not $AcceptCompatibilityRisk) {
        throw '执行迁移必须显式添加 -AcceptCompatibilityRisk，表示理解官方未书面承诺兼容符号链接。'
    }
    if (-not (Test-IsAdministrator)) {
        Write-Warning '当前进程没有管理员权限。只有已开启 Windows 开发者模式时，文件符号链接才可能创建成功。'
    }

    if (-not (Test-Path -LiteralPath $Paths.PayloadPath)) {
        New-Item -ItemType Directory -Path $Paths.PayloadPath -Force | Out-Null
    }

    foreach ($file in $selected) {
        Invoke-MigrateFile -File $file -Manifest $manifest -Paths $Paths -Label $PlanLabel
    }

    Write-Section '迁移完成'
    Write-Host "本次释放源卷空间约 $(Format-Bytes $selectedBytes)。"
    Write-Host '请先运行 Verify，再打开官方启动器执行一次资源校验。'
}

function Invoke-Verify {
    param([Parameter(Mandatory = $true)]$Paths)

    Assert-Environment $Paths -RequireStore
    if ($AcceptOfficialUpdates -and $QuickVerify) {
        throw '接受官方更新必须执行完整 SHA-256 校验，不能与 -QuickVerify 同时使用。'
    }
    if ($AcceptOfficialUpdates -and -not $Execute) {
        throw '刷新官方更新基线会写入迁移清单，必须同时提供 -Execute。'
    }
    if ($AcceptOfficialUpdates) {
        Assert-GameStopped $Paths.GameRoot
    }
    $manifest = Read-Manifest $Paths
    $routed = @(Select-RoutedEntries -Manifest $manifest -Label $PlanLabel)
    if ($routed.Count -eq 0) {
        Write-Host '迁移清单中没有 Routed 条目。'
        return
    }

    [long]$verifiedBytes = 0
    $errors = New-Object Collections.ArrayList
    $acceptedUpdates = New-Object Collections.ArrayList
    foreach ($entry in $routed) {
        $sourcePath = Get-NormalizedPath $entry.SourcePath
        $targetPath = Get-NormalizedPath $entry.TargetPath
        try {
            if (-not (Test-Path -LiteralPath $sourcePath)) { throw "源路径不存在：$sourcePath" }
            if (-not (Test-ReparsePoint $sourcePath)) { throw "源路径不再是符号链接：$sourcePath" }
            $resolvedTarget = Get-LinkTargetPath $sourcePath
            if ($resolvedTarget -ne $targetPath) { throw "链接目标不匹配：$sourcePath" }
            if (-not (Test-Path -LiteralPath $targetPath -PathType Leaf)) { throw "目标文件不存在：$targetPath" }
            $targetFile = Get-Item -LiteralPath $targetPath
            [long]$currentBytes = [long]$targetFile.Length
            if ((Get-ReadableFileLength $sourcePath) -ne $currentBytes) {
                throw "通过链接读取到的长度与目标不一致：$sourcePath"
            }
            if ($QuickVerify) {
                if ($currentBytes -ne [long]$entry.Bytes) {
                    throw "文件长度已变化，需要完整校验：$targetPath"
                }
            }
            else {
                $sourceHash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash.ToLowerInvariant()
                $targetHash = (Get-FileHash -LiteralPath $targetPath -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($sourceHash -ne $targetHash) { throw "源路径与目标 SHA-256 不一致：$sourcePath" }
                $baselineChanged = $currentBytes -ne [long]$entry.Bytes -or
                    $targetHash -ne ([string]$entry.Sha256).ToLowerInvariant()
                if ($baselineChanged) {
                    if (-not $AcceptOfficialUpdates) {
                        throw "文件已被官方更新或外部修改：$sourcePath。确认官方更新完成后，使用 -Execute -AcceptOfficialUpdates 刷新基线。"
                    }
                    [void]$acceptedUpdates.Add([pscustomobject]@{
                        Entry       = $entry
                        Bytes       = $currentBytes
                        Sha256      = $targetHash
                    })
                }
            }
            $verifiedBytes += $currentBytes
            Write-Host "正常：$([IO.Path]::GetFileName($sourcePath))" -ForegroundColor Green
        }
        catch {
            [void]$errors.Add($_.Exception.Message)
            Write-Host "异常：$($_.Exception.Message)" -ForegroundColor Red
        }
    }

    Write-Section '校验结果'
    Write-Host "正常读取：$(Format-Bytes $verifiedBytes)"
    if ($errors.Count -gt 0) {
        throw "发现 $($errors.Count) 个异常。不要启动下载，请先恢复或排查。"
    }
    if ($acceptedUpdates.Count -gt 0) {
        $acceptedAt = [DateTime]::UtcNow.ToString('o')
        foreach ($update in $acceptedUpdates) {
            $entry = $update.Entry
            $historyProperty = $entry.PSObject.Properties['VersionHistory']
            $history = if ($null -eq $historyProperty -or $null -eq $historyProperty.Value) {
                @()
            }
            else {
                @($historyProperty.Value)
            }
            $history += [pscustomobject]@{
                Bytes         = [long]$entry.Bytes
                Sha256        = [string]$entry.Sha256
                SupersededUtc = $acceptedAt
                Reason        = 'official-update-accepted'
            }
            Set-ObjectPropertyValue $entry 'VersionHistory' $history
            $entry.Bytes = [long]$update.Bytes
            $entry.Sha256 = [string]$update.Sha256
            $entry.UpdatedUtc = $acceptedAt
        }
        Save-Manifest $manifest $Paths
        Write-Host "已接受并记录 $($acceptedUpdates.Count) 个官方更新后的新基线。" -ForegroundColor Yellow
    }
    if ($QuickVerify) {
        Write-Host '完成快速结构校验；本次未重算 SHA-256。'
    }
    else {
        Write-Host '所有迁移文件均通过完整 SHA-256 校验。'
    }
}

function Get-EntryLifecycleState {
    param([Parameter(Mandatory = $true)]$Entry)

    $sourcePath = Get-NormalizedPath $Entry.SourcePath
    $targetPath = Get-NormalizedPath $Entry.TargetPath
    $sourceItem = Get-PathItemLexical $sourcePath
    $sourcePresent = $null -ne $sourceItem
    $targetPresent = Test-Path -LiteralPath $targetPath -PathType Leaf
    $sourceIsReparse = $false
    $linkTarget = $null
    if ($sourcePresent) {
        $sourceIsReparse = (($sourceItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
        if ($sourceIsReparse) { $linkTarget = Get-LinkTargetFromItem $sourceItem }
    }

    $state = 'BothMissing'
    if (-not $sourcePresent -and $targetPresent) { $state = 'SourceMissingTargetPresent' }
    elseif ($sourcePresent -and $sourceIsReparse) {
        if ($linkTarget -ne $targetPath) { $state = 'MisdirectedLink' }
        elseif ($targetPresent) { $state = 'Healthy' }
        else { $state = 'BrokenLink' }
    }
    elseif ($sourcePresent -and -not $sourceIsReparse -and $targetPresent) {
        $state = 'RegularSourceTargetPresent'
    }
    elseif ($sourcePresent -and -not $sourceIsReparse -and -not $targetPresent) {
        $state = 'RegularSourceOnly'
    }

    [long]$sourceBytes = -1
    [long]$targetBytes = -1
    if ($sourcePresent -and -not $sourceIsReparse -and $sourceItem -is [IO.FileInfo]) {
        $sourceBytes = [long]$sourceItem.Length
    }
    if ($targetPresent) { $targetBytes = [long](Get-Item -LiteralPath $targetPath -Force).Length }
    return [pscustomobject]@{
        Entry           = $Entry
        Name            = [IO.Path]::GetFileName($sourcePath)
        PlanLabel       = Get-EntryPlanLabel $Entry
        State           = $state
        SourcePath      = $sourcePath
        TargetPath      = $targetPath
        LinkTarget      = $linkTarget
        SourceBytes     = $sourceBytes
        TargetBytes     = $targetBytes
        ManifestBytes   = [long]$Entry.Bytes
    }
}

function Get-LifecycleStates {
    param([Parameter(Mandatory = $true)]$Manifest)

    $entries = @(Select-RoutedEntries -Manifest $Manifest -Label $PlanLabel)
    $states = @()
    foreach ($entry in $entries) { $states += Get-EntryLifecycleState $entry }
    return @($states)
}

function Write-LifecycleTable {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][array]$States)

    $states | Select-Object Name, PlanLabel, State,
        @{N = 'TargetSize'; E = { if ($_.TargetBytes -ge 0) { Format-Bytes $_.TargetBytes } else { '—' } } },
        @{N = 'Source'; E = { $_.SourcePath } },
        @{N = 'Target'; E = { $_.TargetPath } } | Format-Table -AutoSize
    $groups = @($states | Group-Object State | Sort-Object Name)
    if ($groups.Count -gt 0) {
        Write-Host (($groups | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join '；')
    }
}

function Remove-EmptyPayloadDirectory {
    param([Parameter(Mandatory = $true)]$Paths)

    if (-not (Test-Path -LiteralPath $Paths.PayloadPath -PathType Container)) { return }
    $firstChild = Get-ChildItem -LiteralPath $Paths.PayloadPath -Force | Select-Object -First 1
    if ($null -eq $firstChild) {
        Remove-Item -LiteralPath $Paths.PayloadPath
        Write-Host '已移除空的扩展卷载荷目录；迁移清单仍保留用于审计。' -ForegroundColor Green
    }
}

function Invoke-Audit {
    param([Parameter(Mandatory = $true)]$Paths)

    Assert-Environment $Paths -RequireStore
    $manifest = Read-Manifest $Paths
    $states = @(Get-LifecycleStates $manifest)
    Write-Section '映射环境检查'
    if ($states.Count -eq 0) {
        Write-Host '当前筛选范围内没有 Routed 条目。'
        return
    }
    Write-LifecycleTable $states
    $healthyCount = @($states | Where-Object State -eq 'Healthy').Count
    if ($healthyCount -eq $states.Count) {
        Write-Host '映射环境完整，没有发现残留或断链。' -ForegroundColor Green
    }
    else {
        Write-Warning '发现需要协调的映射状态。先保持游戏和启动器关闭，再运行 Reconcile 预演。'
    }
}

function Invoke-Reconcile {
    param([Parameter(Mandatory = $true)]$Paths)

    Assert-Environment $Paths -RequireStore
    if ($Execute) { Assert-GameStopped $Paths.GameRoot }
    $manifest = Read-Manifest $Paths
    $states = @(Get-LifecycleStates $manifest)
    $plans = @()
    foreach ($state in $states) {
        $operation = 'None'
        $detail = '映射完整'
        switch ($state.State) {
            'Healthy' { }
            'BrokenLink' {
                $operation = 'RemoveBrokenLink'
                $detail = '目标已不存在；删除断链并把清单标为 Removed'
            }
            'BothMissing' {
                $operation = 'MarkRemoved'
                $detail = '两端均不存在；只清理清单状态'
            }
            'RegularSourceOnly' {
                $operation = 'MarkRestored'
                $detail = 'D 盘已有普通文件且 E 盘目标不存在；把清单标为 Restored'
            }
            'SourceMissingTargetPresent' {
                if ($RepairMissingLinks) {
                    $operation = 'RepairMissingLink'
                    $detail = '显式恢复指向现有 E 盘目标的链接'
                }
                else {
                    $operation = 'ManualOrphan'
                    $detail = 'E 盘目标仍占空间；需选择恢复链接或在确认官方卸载后处理孤儿文件'
                }
            }
            'RegularSourceTargetPresent' {
                if ($state.SourceBytes -eq $state.TargetBytes) {
                    $sourceHash = (Get-FileHash -LiteralPath $state.SourcePath -Algorithm SHA256).Hash.ToLowerInvariant()
                    $targetHash = (Get-FileHash -LiteralPath $state.TargetPath -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ($sourceHash -eq $targetHash) {
                        $operation = 'RemoveDuplicateTarget'
                        $detail = 'D/E 内容完全相同；保留 D 盘官方文件并删除 E 盘重复副本'
                    }
                    else {
                        $operation = 'ManualConflict'
                        $detail = 'D/E 长度相同但哈希不同；禁止自动删除'
                    }
                }
                else {
                    $operation = 'ManualConflict'
                    $detail = 'D/E 文件内容不同；禁止自动删除'
                }
            }
            'MisdirectedLink' {
                $operation = 'ManualConflict'
                $detail = '链接指向与清单不一致；禁止自动修改'
            }
        }
        $plans += [pscustomobject]@{ State = $state; Operation = $operation; Detail = $detail }
    }

    Write-Section '映射环境协调计划'
    $plans | Select-Object @{N = 'Name'; E = { $_.State.Name } },
        @{N = 'State'; E = { $_.State.State } }, Operation, Detail | Format-Table -AutoSize
    $actionable = @($plans | Where-Object { $_.Operation -notin @('None', 'ManualOrphan', 'ManualConflict') })
    $manual = @($plans | Where-Object { $_.Operation -in @('ManualOrphan', 'ManualConflict') })
    if (-not $Execute) {
        Write-Host "当前为预演：可安全协调 $($actionable.Count) 项；需人工判断 $($manual.Count) 项。"
        if (@($plans | Where-Object Operation -eq 'ManualOrphan').Count -gt 0) {
            Write-Host '若要保留 E 盘内容并重建缺失链接，请加 -RepairMissingLinks；该操作通常需要管理员权限。' -ForegroundColor Yellow
        }
        return
    }

    $changed = $false
    foreach ($plan in $actionable) {
        $state = $plan.State
        $entry = $state.Entry
        switch ($plan.Operation) {
            'RemoveBrokenLink' {
                [IO.File]::Delete($state.SourcePath)
                if ($null -ne (Get-PathItemLexical $state.SourcePath)) { throw "无法删除断链：$($state.SourcePath)" }
                $entry.Status = 'Removed'
            }
            'MarkRemoved' {
                $entry.Status = 'Removed'
            }
            'MarkRestored' {
                $entry.Status = 'Restored'
            }
            'RepairMissingLink' {
                if ($null -ne (Get-PathItemLexical $state.SourcePath)) { throw "源路径已经出现，停止重建：$($state.SourcePath)" }
                if (-not (Test-Path -LiteralPath $state.TargetPath -PathType Leaf)) { throw "目标已不存在：$($state.TargetPath)" }
                New-FileSymbolicLink -LinkPath $state.SourcePath -TargetPath $state.TargetPath
                if ((Get-LinkTargetPath $state.SourcePath) -ne $state.TargetPath) { throw "重建链接验证失败：$($state.SourcePath)" }
            }
            'RemoveDuplicateTarget' {
                Remove-Item -LiteralPath $state.TargetPath -Force
                $entry.Status = 'Restored'
            }
        }
        $entry.UpdatedUtc = [DateTime]::UtcNow.ToString('o')
        $changed = $true
        Write-Host "已协调：$($state.Name) / $($plan.Operation)" -ForegroundColor Green
    }
    if ($changed) {
        Save-Manifest $manifest $Paths
        Remove-EmptyPayloadDirectory $Paths
    }
    if ($manual.Count -gt 0) {
        Write-Warning "仍有 $($manual.Count) 项需要人工判断；为保护数据，工具没有删除对应 E 盘文件。"
    }
    else {
        Write-Host '映射环境协调完成，没有未决残留。' -ForegroundColor Green
    }
}

function Invoke-RestoreEntry {
    param(
        [Parameter(Mandatory = $true)]$Entry,
        [Parameter(Mandatory = $true)]$Manifest,
        [Parameter(Mandatory = $true)]$Paths
    )

    $sourcePath = Get-NormalizedPath $Entry.SourcePath
    $targetPath = Get-NormalizedPath $Entry.TargetPath
    $restoreTemp = $sourcePath + '.yyslsrouter-restore-' + [guid]::NewGuid().ToString('N')

    if (-not (Test-Path -LiteralPath $sourcePath) -or -not (Test-ReparsePoint $sourcePath)) {
        throw "源路径不是可恢复的符号链接：$sourcePath"
    }
    if (-not (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
        throw "扩展盘文件不存在：$targetPath"
    }

    Write-Host "恢复 $([IO.Path]::GetFileName($sourcePath)) ..." -ForegroundColor Yellow
    Copy-Item -LiteralPath $targetPath -Destination $restoreTemp
    $restoredHash = (Get-FileHash -LiteralPath $restoreTemp -Algorithm SHA256).Hash.ToLowerInvariant()
    $targetHash = (Get-FileHash -LiteralPath $targetPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($restoredHash -ne $targetHash) {
        Remove-Item -LiteralPath $restoreTemp -Force
        throw "恢复副本校验失败：$sourcePath"
    }

    [IO.File]::Delete($sourcePath)
    try {
        Move-Item -LiteralPath $restoreTemp -Destination $sourcePath
    }
    catch {
        if (-not (Test-Path -LiteralPath $sourcePath)) {
            New-FileSymbolicLink -LinkPath $sourcePath -TargetPath $targetPath
        }
        throw
    }

    Remove-Item -LiteralPath $targetPath -Force
    $Entry.Status = 'Restored'
    $Entry.UpdatedUtc = [DateTime]::UtcNow.ToString('o')
    Save-Manifest $Manifest $Paths
    Write-Host "已恢复：$([IO.Path]::GetFileName($sourcePath))" -ForegroundColor Green
}

function Invoke-Restore {
    param([Parameter(Mandatory = $true)]$Paths)

    Assert-Environment $Paths -RequireStore
    Assert-GameStopped $Paths.GameRoot
    $manifest = Read-Manifest $Paths
    $routed = @(Select-RoutedEntries -Manifest $manifest -Label $PlanLabel)
    if ($routed.Count -eq 0) {
        Write-Host '没有需要恢复的文件。'
        return
    }

    [long]$restoreBytes = Get-PropertySum -Items $routed -PropertyName 'Bytes'
    $gameDrive = Get-DriveInfoForPath $Paths.GameRoot
    if ($gameDrive.AvailableFreeSpace -lt ($restoreBytes + 256MB)) {
        throw "源卷空间不足，恢复需要至少 $(Format-Bytes ($restoreBytes + 256MB))。"
    }

    Write-Section '恢复计划'
    Write-Host "将恢复 $($routed.Count) 个文件，共 $(Format-Bytes $restoreBytes)。"
    if (-not $Execute) {
        Write-Host '当前为预演。确认后加 -Execute。' -ForegroundColor Yellow
        return
    }

    foreach ($entry in $routed) {
        Invoke-RestoreEntry -Entry $entry -Manifest $manifest -Paths $Paths
    }
    Remove-EmptyPayloadDirectory $Paths
    Write-Host '恢复完成。原路径已经变回普通文件。' -ForegroundColor Green
}

function Invoke-InteractiveMenu {
    Write-Host "$script:ToolName v$script:ToolVersion" -ForegroundColor Cyan
    Write-Host '请先完全退出《燕云十六声》和官方启动器。'
    $inputGameRoot = Read-Host "游戏根目录 [$GameRoot]"
    if (-not [string]::IsNullOrWhiteSpace($inputGameRoot)) { $script:GameRoot = $inputGameRoot }
    $inputStoreRoot = Read-Host "扩展存储目录 [$StoreRoot]"
    if (-not [string]::IsNullOrWhiteSpace($inputStoreRoot)) { $script:StoreRoot = $inputStoreRoot }

    Write-Host ''
    Write-Host '1. 分析（只读）'
    Write-Host '2. 预演迁移 4 GiB'
    Write-Host '3. 执行迁移 4 GiB'
    Write-Host '4. 完整校验'
    Write-Host '5. 预演全部恢复'
    Write-Host '6. 执行全部恢复'
    Write-Host '7. 检查映射环境（只读）'
    Write-Host '8. 预演残留协调'
    Write-Host '9. 执行安全残留协调'
    $choice = Read-Host '请选择'

    switch ($choice) {
        '1' { $script:Action = 'Analyze' }
        '2' { $script:Action = 'Migrate'; $script:MoveGiB = 4 }
        '3' {
            $ack = Read-Host '输入“我理解兼容性风险”后执行'
            if ($ack -ne '我理解兼容性风险') { throw '未确认，操作取消。' }
            $script:Action = 'Migrate'
            $script:MoveGiB = 4
            $script:Execute = $true
            $script:AcceptCompatibilityRisk = $true
        }
        '4' { $script:Action = 'Verify' }
        '5' { $script:Action = 'Restore' }
        '6' {
            $ack = Read-Host '输入“恢复”后执行'
            if ($ack -ne '恢复') { throw '未确认，操作取消。' }
            $script:Action = 'Restore'
            $script:Execute = $true
        }
        '7' { $script:Action = 'Audit' }
        '8' { $script:Action = 'Reconcile' }
        '9' {
            $ack = Read-Host '输入“协调”后执行'
            if ($ack -ne '协调') { throw '未确认，操作取消。' }
            $script:Action = 'Reconcile'
            $script:Execute = $true
        }
        default { throw '无效选择。' }
    }
}

try {
    if ($Interactive) { Invoke-InteractiveMenu }
    $paths = Get-Paths -GameRootPath $GameRoot -StoreRootPath $StoreRoot

    Write-Host "$script:ToolName v$script:ToolVersion" -ForegroundColor Cyan
    switch ($Action) {
        'Analyze' { Show-Analysis $paths }
        'Migrate' { Invoke-Migrate $paths }
        'Verify'  { Invoke-Verify $paths }
        'Audit'   { Invoke-Audit $paths }
        'Reconcile' { Invoke-Reconcile $paths }
        'Restore' { Invoke-Restore $paths }
    }
}
catch {
    Write-Host ''
    Write-Host "失败：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
