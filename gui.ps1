[CmdletBinding()]
param(
    [string]$GameRoot = '',
    [string]$StoreRoot = '',
    [switch]$NoAutoElevate,
    [switch]$HeadlessInventory,
    [string]$RenderPreviewPath = '',
    [string]$RenderPreviewPackage = '',
    [long]$RenderPreviewSourceFreeBytes = -1,
    [switch]$RenderPreviewBusy
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:AppTitle = '燕云资源分盘助手'
$script:AppVersion = '0.5.0'
$script:ProjectRoot = Split-Path $MyInvocation.MyCommand.Path -Parent
$script:RouterPath = Join-Path $script:ProjectRoot 'router.ps1'

function Resolve-DefaultGameRoot {
    param([string]$RequestedRoot)
    if (-not [string]::IsNullOrWhiteSpace($RequestedRoot)) {
        return [IO.Path]::GetFullPath($RequestedRoot).TrimEnd('\')
    }
    $projectParent = Split-Path $script:ProjectRoot -Parent
    $candidates = @($projectParent, (Get-Location).Path, 'D:\yysls') | Select-Object -Unique
    foreach ($candidate in $candidates) {
        $patchPath = Join-Path $candidate 'yysls_medium\LocalData\Patch'
        if (Test-Path -LiteralPath $patchPath -PathType Container) {
            return [IO.Path]::GetFullPath($candidate).TrimEnd('\')
        }
    }
    return [IO.Path]::GetFullPath($projectParent).TrimEnd('\')
}

function Resolve-DefaultStoreRoot {
    param([string]$RequestedRoot, [string]$ResolvedGameRoot)
    if (-not [string]::IsNullOrWhiteSpace($RequestedRoot)) {
        return [IO.Path]::GetFullPath($RequestedRoot).TrimEnd('\')
    }
    $gameVolume = [IO.Path]::GetPathRoot($ResolvedGameRoot)
    if ((Test-Path -LiteralPath 'E:\yysls_extend' -PathType Container) -and $gameVolume -ne 'E:\') {
        return 'E:\yysls_extend\YYSLS-Storage-Router-data'
    }
    $targetDrive = [IO.DriveInfo]::GetDrives() |
        Where-Object { $_.IsReady -and $_.DriveType -eq 'Fixed' -and $_.DriveFormat -eq 'NTFS' -and $_.Name -ne $gameVolume } |
        Sort-Object AvailableFreeSpace -Descending |
        Select-Object -First 1
    if ($null -ne $targetDrive) {
        return (Join-Path $targetDrive.RootDirectory.FullName 'YYSLS-Storage-Router-data').TrimEnd('\')
    }
    return (Join-Path $gameVolume 'YYSLS-Storage-Router-data').TrimEnd('\')
}

$script:GameRoot = Resolve-DefaultGameRoot $GameRoot
$script:StoreRoot = Resolve-DefaultStoreRoot $StoreRoot $script:GameRoot
$script:BackendProcess = $null
$script:BackendStage = ''
$script:PendingPackage = $null
$script:PendingOfficialDownload = $null
$script:PendingStoreRoot = $null
$script:BackendCancelFile = $null
$script:BackendOutputTask = $null
$script:BackendErrorTask = $null
$script:CancelRequested = $false
$script:DownloadSafetyReserveBytes = 2GB
$script:CurrentInventory = @()
$script:SelectedPackage = $null
$script:RenderPreviewPath = $RenderPreviewPath

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Quote-ProcessArgument {
    param([Parameter(Mandatory = $true)][string]$Value)
    return '"' + $Value.Replace('"', '\"') + '"'
}

if (-not $HeadlessInventory -and [string]::IsNullOrWhiteSpace($RenderPreviewPath) -and -not $NoAutoElevate -and -not (Test-IsAdministrator)) {
    $elevationArguments = @(
        '-NoLogo',
        '-NoProfile',
        '-WindowStyle',
        'Hidden',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        (Quote-ProcessArgument $MyInvocation.MyCommand.Path),
        '-GameRoot',
        (Quote-ProcessArgument $script:GameRoot),
        '-StoreRoot',
        (Quote-ProcessArgument $script:StoreRoot)
    ) -join ' '
    Start-Process powershell.exe -Verb RunAs -ArgumentList $elevationArguments | Out-Null
    exit 0
}

function Format-Bytes {
    param([long]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0:N2} TiB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} KiB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Get-InstallationId {
    param([Parameter(Mandatory = $true)][string]$RootPath)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($RootPath.ToLowerInvariant())
        $hash = $sha.ComputeHash($bytes)
        $hex = -join ($hash | ForEach-Object { $_.ToString('x2') })
        return $hex.Substring(0, 12)
    }
    finally {
        $sha.Dispose()
    }
}

function Get-StoragePaths {
    $patchPath = Join-Path (Join-Path (Join-Path $script:GameRoot 'yysls_medium') 'LocalData') 'Patch'
    $installId = Get-InstallationId $script:GameRoot
    $installStore = Join-Path $script:StoreRoot ("install-$installId")
    return [pscustomobject]@{
        PatchPath    = $patchPath
        InstallStore = $installStore
        PayloadPath  = Join-Path $installStore 'Patch'
        ManifestPath = Join-Path (Join-Path $installStore '.yysls-router') 'manifest.json'
        ConfigPath   = Join-Path (Split-Path $patchPath -Parent) 'patch_conf.json'
        SizeTagPath  = Join-Path $patchPath 'fenbao_sizes.tag'
    }
}

function Read-ManifestSafe {
    $paths = Get-StoragePaths
    if (-not (Test-Path -LiteralPath $paths.ManifestPath -PathType Leaf)) {
        return [pscustomobject]@{ Entries = @() }
    }
    try {
        $manifest = Get-Content -LiteralPath $paths.ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $manifest.Entries) { $manifest.Entries = @() }
        return $manifest
    }
    catch {
        throw "无法读取迁移清单：$($_.Exception.Message)"
    }
}

function Get-EntryCurrentBytes {
    param([Parameter(Mandatory = $true)]$Entry)

    $targetProperty = $Entry.PSObject.Properties['TargetPath']
    if ($null -ne $targetProperty -and
        -not [string]::IsNullOrWhiteSpace([string]$targetProperty.Value) -and
        (Test-Path -LiteralPath ([string]$targetProperty.Value) -PathType Leaf)) {
        return [long](Get-Item -LiteralPath ([string]$targetProperty.Value) -Force).Length
    }
    $bytesProperty = $Entry.PSObject.Properties['Bytes']
    if ($null -ne $bytesProperty -and $null -ne $bytesProperty.Value) {
        return [long]$bytesProperty.Value
    }
    return [long]0
}

function Get-EntryCurrentBytesSum {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][array]$Entries)

    [long]$sum = 0
    foreach ($entry in $Entries) { $sum += Get-EntryCurrentBytes $entry }
    return $sum
}

function Get-EntryPlanLabel {
    param([Parameter(Mandatory = $true)]$Entry)
    $property = $Entry.PSObject.Properties['PlanLabel']
    if ($null -eq $property -or $null -eq $property.Value) { return '' }
    return [string]$property.Value
}

function Get-FriendlyPackageDefinitions {
    return @(
        [pscustomobject]@{ Key = 'pkg';      Name = '核心资源'; Category = '核心地图'; Order = 10 },
        [pscustomobject]@{ Key = 'kaifeng';  Name = '开封';     Category = '核心地图'; Order = 20 },
        [pscustomobject]@{ Key = 'hexi';     Name = '河西';     Category = '核心地图'; Order = 30 },
        [pscustomobject]@{ Key = 'bjs';      Name = '不见山';   Category = '核心地图'; Order = 40 },
        [pscustomobject]@{ Key = 'qingzhou'; Name = '青州';     Category = '核心地图'; Order = 50 },
        [pscustomobject]@{ Key = 'jiangnan'; Name = '江南';     Category = '核心地图'; Order = 60 },
        [pscustomobject]@{ Key = 'cutscene'; Name = '剧情';     Category = '扩展资源'; Order = 110 },
        [pscustomobject]@{ Key = 'pvp';      Name = '止戈';     Category = '扩展资源'; Order = 120 },
        [pscustomobject]@{ Key = 'pve';      Name = '侠境';     Category = '扩展资源'; Order = 130 },
        [pscustomobject]@{ Key = 'waiguan';  Name = '外观';     Category = '扩展资源'; Order = 140 },
        [pscustomobject]@{ Key = 'world';    Name = '世界资源'; Category = '扩展资源'; Order = 150 },
        [pscustomobject]@{ Key = 'hexd';     Name = '河西兼容'; Category = '兼容数据'; Order = 210 },
        [pscustomobject]@{ Key = 'legacy';   Name = '历史兼容'; Category = '兼容数据'; Order = 220 }
    )
}

function Get-StringSetFromProperty {
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$PropertyName
    )
    $set = @{}
    $property = $Object.PSObject.Properties[$PropertyName]
    if ($null -ne $property -and $null -ne $property.Value) {
        foreach ($value in @($property.Value)) {
            $set[[string]$value] = $true
        }
    }
    return $set
}

function Get-PackageInventory {
    $paths = Get-StoragePaths
    if (-not (Test-Path -LiteralPath $paths.PatchPath -PathType Container)) {
        throw "未找到官方资源目录：$($paths.PatchPath)"
    }
    if (-not (Test-Path -LiteralPath $paths.SizeTagPath -PathType Leaf)) {
        throw "未找到官方包体大小清单：$($paths.SizeTagPath)"
    }
    if (-not (Test-Path -LiteralPath $paths.ConfigPath -PathType Leaf)) {
        throw "未找到启动器分包状态：$($paths.ConfigPath)"
    }

    $sizes = Get-Content -LiteralPath $paths.SizeTagPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $config = Get-Content -LiteralPath $paths.ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $manifest = Read-ManifestSafe
    $installed = Get-StringSetFromProperty -Object $config -PropertyName 'pkg_name_list'
    $downloading = Get-StringSetFromProperty -Object $config -PropertyName 'downloading_list'
    $waiting = Get-StringSetFromProperty -Object $config -PropertyName 'waiting_list'

    $mappedByLabel = @{}
    $mappedCountByLabel = @{}
    foreach ($entry in @($manifest.Entries | Where-Object { $_.Status -eq 'Routed' })) {
        $label = Get-EntryPlanLabel $entry
        if ([string]::IsNullOrWhiteSpace($label)) { continue }
        if (-not $mappedByLabel.ContainsKey($label)) {
            [long]$mappedByLabel[$label] = 0
            [int]$mappedCountByLabel[$label] = 0
        }
        $mappedByLabel[$label] += (Get-EntryCurrentBytes $entry)
        $mappedCountByLabel[$label] += 1
    }

    $inventory = @()
    foreach ($definition in (Get-FriendlyPackageDefinitions | Sort-Object Order)) {
        $sizeProperty = $sizes.PSObject.Properties[$definition.Key]
        if ($null -eq $sizeProperty) { continue }
        [long]$sizeBytes = [long][double]$sizeProperty.Value
        [long]$mappedBytes = 0
        [int]$mappedCount = 0
        if ($mappedByLabel.ContainsKey($definition.Key)) {
            $mappedBytes = [long]$mappedByLabel[$definition.Key]
            $mappedCount = [int]$mappedCountByLabel[$definition.Key]
        }

        $isInstalled = $installed.ContainsKey($definition.Key)
        $state = '未下载'
        if ($waiting.ContainsKey($definition.Key)) { $state = '等待下载' }
        if ($downloading.ContainsKey($definition.Key)) { $state = '下载中' }
        if ($isInstalled) { $state = '已下载' }
        if ($mappedBytes -gt 0) {
            if ($downloading.ContainsKey($definition.Key)) { $state = '下载中 · 有腾挪' }
            elseif ($waiting.ContainsKey($definition.Key)) { $state = '等待中 · 有腾挪' }
            elseif ($isInstalled) { $state = '已下载 · 有腾挪' }
            else { $state = '未安装 · 有腾挪' }
        }

        $inventory += [pscustomobject]@{
            Key          = $definition.Key
            Name         = $definition.Name
            Category     = $definition.Category
            SizeBytes    = $sizeBytes
            SizeText     = Format-Bytes $sizeBytes
            Installed    = $isInstalled
            State        = $state
            MappedBytes  = $mappedBytes
            MappedCount  = $mappedCount
            MappingText  = if ($mappedBytes -gt 0) { "$mappedCount 个共享容器 / $(Format-Bytes $mappedBytes)" } else { '无腾挪' }
            StorageAction = if ($mappedBytes -gt 0) { '释放 E' } else { '—' }
            TargetText   = if ($mappedBytes -gt 0) { $paths.PayloadPath } else { '—' }
        }
    }
    return @($inventory)
}

function Get-RoutedEntriesForLabel {
    param([Parameter(Mandatory = $true)][string]$Label)
    $manifest = Read-ManifestSafe
    return @($manifest.Entries | Where-Object {
        $_.Status -eq 'Routed' -and (Get-EntryPlanLabel $_) -eq $Label
    })
}

function Get-AllRoutedEntries {
    $manifest = Read-ManifestSafe
    return @($manifest.Entries | Where-Object { $_.Status -eq 'Routed' })
}

function Test-ReparsePoint {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    return (([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Select-PhysicalContainers {
    param([Parameter(Mandatory = $true)][long]$TargetBytes)
    if ($TargetBytes -le 0) { return @() }
    $paths = Get-StoragePaths
    $remaining = New-Object Collections.ArrayList
    foreach ($file in (Get-ChildItem -LiteralPath $paths.PatchPath -File -Filter 'Patch*.mpk' -Force)) {
        if ($file.BaseName -notmatch '^Patch\d+$') { continue }
        if ($file.Length -lt 64MB) { continue }
        if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        [void]$remaining.Add($file)
    }

    $selected = New-Object Collections.ArrayList
    [long]$selectedBytes = 0
    while ($selectedBytes -lt $TargetBytes -and $remaining.Count -gt 0) {
        [long]$need = $TargetBytes - $selectedBytes
        $fit = @($remaining | Where-Object { $_.Length -le $need } | Sort-Object Length -Descending | Select-Object -First 1)
        if ($fit.Count -eq 0) { $fit = @($remaining | Sort-Object Length | Select-Object -First 1) }
        $chosen = $fit[0]
        [void]$selected.Add($chosen)
        [void]$remaining.Remove($chosen)
        $selectedBytes += [long]$chosen.Length
    }
    if ($selectedBytes -lt $TargetBytes) {
        throw "可迁移容器不足：还需要 $(Format-Bytes ($TargetBytes - $selectedBytes))。"
    }
    return @($selected)
}

if ($HeadlessInventory) {
    Get-PackageInventory | ConvertTo-Json -Depth 6
    exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

$colorBackground = [Drawing.Color]::FromArgb(244, 247, 249)
$colorSurface = [Drawing.Color]::White
$colorPrimary = [Drawing.Color]::FromArgb(34, 110, 124)
$colorPrimaryDark = [Drawing.Color]::FromArgb(22, 68, 78)
$colorText = [Drawing.Color]::FromArgb(31, 45, 51)
$colorMuted = [Drawing.Color]::FromArgb(101, 116, 123)
$colorBorder = [Drawing.Color]::FromArgb(218, 226, 230)
$colorSuccess = [Drawing.Color]::FromArgb(28, 128, 92)
$colorWarning = [Drawing.Color]::FromArgb(181, 118, 28)
$colorDanger = [Drawing.Color]::FromArgb(178, 56, 69)
$fontNormal = New-Object Drawing.Font('Microsoft YaHei UI', 9)
$fontSmall = New-Object Drawing.Font('Microsoft YaHei UI', 8)
$fontTitle = New-Object Drawing.Font('Microsoft YaHei UI', 18, [Drawing.FontStyle]::Bold)
$fontSubtitle = New-Object Drawing.Font('Microsoft YaHei UI', 9)
$fontSection = New-Object Drawing.Font('Microsoft YaHei UI', 10, [Drawing.FontStyle]::Bold)

$form = New-Object Windows.Forms.Form
$form.Text = "$script:AppTitle $script:AppVersion"
$form.Size = New-Object Drawing.Size(1240, 820)
$form.MinimumSize = New-Object Drawing.Size(1060, 700)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $colorBackground
$form.Font = $fontNormal
$form.AutoScaleMode = [Windows.Forms.AutoScaleMode]::Dpi

$header = New-Object Windows.Forms.Panel
$header.Dock = 'Top'
$header.Height = 88
$header.BackColor = $colorPrimaryDark
$form.Controls.Add($header)

$titleLabel = New-Object Windows.Forms.Label
$titleLabel.Text = $script:AppTitle
$titleLabel.ForeColor = [Drawing.Color]::White
$titleLabel.Font = $fontTitle
$titleLabel.AutoSize = $true
$titleLabel.Location = New-Object Drawing.Point(24, 15)
$header.Controls.Add($titleLabel)

$subtitleLabel = New-Object Windows.Forms.Label
$subtitleLabel.Text = '逻辑包只用于标记腾挪批次；共享容器可迁移、校验，也可一键释放扩展盘'
$subtitleLabel.ForeColor = [Drawing.Color]::FromArgb(199, 220, 224)
$subtitleLabel.Font = $fontSubtitle
$subtitleLabel.AutoSize = $true
$subtitleLabel.Location = New-Object Drawing.Point(26, 53)
$header.Controls.Add($subtitleLabel)

$adminBadge = New-Object Windows.Forms.Label
$adminBadge.Text = if (-not [string]::IsNullOrWhiteSpace($script:RenderPreviewPath)) { '界面预览' } elseif (Test-IsAdministrator) { '管理员模式' } else { '只读模式' }
$adminBadge.ForeColor = [Drawing.Color]::White
$adminBadge.BackColor = if (-not [string]::IsNullOrWhiteSpace($script:RenderPreviewPath)) { $colorPrimary } elseif (Test-IsAdministrator) { $colorSuccess } else { $colorWarning }
$adminBadge.TextAlign = 'MiddleCenter'
$adminBadge.Size = New-Object Drawing.Size(92, 28)
$adminBadge.Anchor = 'Top,Right'
$adminBadge.Location = New-Object Drawing.Point(($form.ClientSize.Width - 120), 28)
$header.Controls.Add($adminBadge)

$configPanel = New-Object Windows.Forms.Panel
$configPanel.Dock = 'Top'
$configPanel.Height = 118
$configPanel.Padding = New-Object Windows.Forms.Padding(20, 12, 20, 10)
$configPanel.BackColor = $colorSurface
$form.Controls.Add($configPanel)
$configPanel.BringToFront()

$gameLabel = New-Object Windows.Forms.Label
$gameLabel.Text = '游戏根目录'
$gameLabel.AutoSize = $true
$gameLabel.ForeColor = $colorMuted
$gameLabel.Location = New-Object Drawing.Point(22, 17)
$configPanel.Controls.Add($gameLabel)

$gameText = New-Object Windows.Forms.TextBox
$gameText.Text = $script:GameRoot
$gameText.Location = New-Object Drawing.Point(112, 13)
$gameText.Size = New-Object Drawing.Size(820, 25)
$gameText.Anchor = 'Top,Left,Right'
$configPanel.Controls.Add($gameText)

$gameBrowseButton = New-Object Windows.Forms.Button
$gameBrowseButton.Text = '选择…'
$gameBrowseButton.Size = New-Object Drawing.Size(76, 28)
$gameBrowseButton.Anchor = 'Top,Right'
$gameBrowseButton.Location = New-Object Drawing.Point(($form.ClientSize.Width - 186), 11)
$configPanel.Controls.Add($gameBrowseButton)

$refreshButton = New-Object Windows.Forms.Button
$refreshButton.Text = '刷新状态'
$refreshButton.Size = New-Object Drawing.Size(88, 28)
$refreshButton.Anchor = 'Top,Right'
$refreshButton.Location = New-Object Drawing.Point(($form.ClientSize.Width - 102), 11)
$refreshButton.BackColor = $colorPrimary
$refreshButton.ForeColor = [Drawing.Color]::White
$refreshButton.FlatStyle = 'Flat'
$refreshButton.FlatAppearance.BorderSize = 0
$configPanel.Controls.Add($refreshButton)

$storeLabel = New-Object Windows.Forms.Label
$storeLabel.Text = '扩展存储根目录'
$storeLabel.AutoSize = $true
$storeLabel.ForeColor = $colorMuted
$storeLabel.Location = New-Object Drawing.Point(22, 53)
$configPanel.Controls.Add($storeLabel)

$storeText = New-Object Windows.Forms.TextBox
$storeText.Text = $script:StoreRoot
$storeText.ReadOnly = $true
$storeText.Location = New-Object Drawing.Point(112, 49)
$storeText.Size = New-Object Drawing.Size(820, 25)
$storeText.Anchor = 'Top,Left,Right'
$configPanel.Controls.Add($storeText)

$storeBrowseButton = New-Object Windows.Forms.Button
$storeBrowseButton.Text = '选择或切换位置…'
$storeBrowseButton.Size = New-Object Drawing.Size(164, 28)
$storeBrowseButton.Anchor = 'Top,Right'
$storeBrowseButton.Location = New-Object Drawing.Point(($form.ClientSize.Width - 186), 47)
$configPanel.Controls.Add($storeBrowseButton)

$spaceLabel = New-Object Windows.Forms.Label
$spaceLabel.Text = '正在读取磁盘空间…'
$spaceLabel.AutoSize = $true
$spaceLabel.ForeColor = $colorMuted
$spaceLabel.Location = New-Object Drawing.Point(22, 88)
$configPanel.Controls.Add($spaceLabel)

$auditButton = New-Object Windows.Forms.Button
$auditButton.Text = '映射环境检查'
$auditButton.Size = New-Object Drawing.Size(132, 28)
$auditButton.Anchor = 'Top,Right'
$auditButton.Location = New-Object Drawing.Point(($form.ClientSize.Width - 154), 82)
$auditButton.Visible = $false
$configPanel.Controls.Add($auditButton)

$acceptUpdatesButton = New-Object Windows.Forms.Button
$acceptUpdatesButton.Text = '接受官方更新'
$acceptUpdatesButton.Size = New-Object Drawing.Size(132, 28)
$acceptUpdatesButton.Anchor = 'Top,Right'
$acceptUpdatesButton.Location = New-Object Drawing.Point(($form.ClientSize.Width - 296), 82)
$acceptUpdatesButton.Visible = $false
$configPanel.Controls.Add($acceptUpdatesButton)

$reconcileButton = New-Object Windows.Forms.Button
$reconcileButton.Text = '修复映射状态'
$reconcileButton.Size = New-Object Drawing.Size(132, 28)
$reconcileButton.Anchor = 'Top,Right'
$reconcileButton.Location = New-Object Drawing.Point(($form.ClientSize.Width - 438), 82)
$reconcileButton.Visible = $false
$configPanel.Controls.Add($reconcileButton)

$toolsMenu = New-Object Windows.Forms.ContextMenuStrip
$verifyMenuItem = $toolsMenu.Items.Add('完整校验选中映射')
$auditMenuItem = $toolsMenu.Items.Add('检查全部映射环境')
[void]$toolsMenu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$acceptUpdatesMenuItem = $toolsMenu.Items.Add('接受选中包的官方更新')
$reconcileMenuItem = $toolsMenu.Items.Add('修复选中批次的断链或重复副本')
$restoreMenuItem = $toolsMenu.Items.Add('释放选中批次的扩展盘占用')

$toolsButton = New-Object Windows.Forms.Button
$toolsButton.Text = '工具与恢复 ▾'
$toolsButton.Size = New-Object Drawing.Size(132, 28)
$toolsButton.Anchor = 'Top,Right'
$toolsButton.Location = New-Object Drawing.Point(($form.ClientSize.Width - 154), 82)
$configPanel.Controls.Add($toolsButton)

$warningPanel = New-Object Windows.Forms.Panel
$warningPanel.Dock = 'Top'
$warningPanel.Height = 45
$warningPanel.BackColor = [Drawing.Color]::FromArgb(255, 246, 225)
$form.Controls.Add($warningPanel)
$warningPanel.BringToFront()

$warningLabel = New-Object Windows.Forms.Label
$warningLabel.Text = '重要：左侧包名只是“当时为谁腾空间”的批次标签；右侧 Patch*.mpk 是混装共享容器，不能按包名整文件删除。'
$warningLabel.ForeColor = [Drawing.Color]::FromArgb(126, 82, 18)
$warningLabel.AutoSize = $true
$warningLabel.Location = New-Object Drawing.Point(24, 14)
$warningPanel.Controls.Add($warningLabel)

$footer = New-Object Windows.Forms.Panel
$footer.Dock = 'Bottom'
$footer.Height = 82
$footer.Padding = New-Object Windows.Forms.Padding(20, 12, 20, 12)
$footer.BackColor = $colorSurface
$form.Controls.Add($footer)

$previewButton = New-Object Windows.Forms.Button
$previewButton.Text = '预览映射'
$previewButton.Size = New-Object Drawing.Size(108, 40)
$previewButton.Location = New-Object Drawing.Point(20, 18)
$previewButton.Visible = $false
$footer.Controls.Add($previewButton)

$migrateButton = New-Object Windows.Forms.Button
$migrateButton.Text = '一键迁移并校验'
$migrateButton.Size = New-Object Drawing.Size(180, 40)
$migrateButton.Location = New-Object Drawing.Point(20, 18)
$migrateButton.BackColor = $colorPrimary
$migrateButton.ForeColor = [Drawing.Color]::White
$migrateButton.FlatStyle = 'Flat'
$migrateButton.FlatAppearance.BorderSize = 0
$footer.Controls.Add($migrateButton)

$verifyButton = New-Object Windows.Forms.Button
$verifyButton.Text = '校验选中包'
$verifyButton.Size = New-Object Drawing.Size(122, 40)
$verifyButton.Location = New-Object Drawing.Point(304, 18)
$verifyButton.Visible = $false
$footer.Controls.Add($verifyButton)

$restoreButton = New-Object Windows.Forms.Button
$restoreButton.Text = '释放扩展盘'
$restoreButton.Size = New-Object Drawing.Size(122, 40)
$restoreButton.Location = New-Object Drawing.Point(436, 18)
$restoreButton.Visible = $false
$restoreButton.ForeColor = $colorDanger
$footer.Controls.Add($restoreButton)

$launcherButton = New-Object Windows.Forms.Button
$launcherButton.Text = '打开官方启动器'
$launcherButton.Size = New-Object Drawing.Size(145, 40)
$launcherButton.Location = New-Object Drawing.Point(212, 18)
$footer.Controls.Add($launcherButton)

$cancelButton = New-Object Windows.Forms.Button
$cancelButton.Text = '停止当前操作'
$cancelButton.Size = New-Object Drawing.Size(122, 40)
$cancelButton.Location = New-Object Drawing.Point(369, 18)
$cancelButton.ForeColor = $colorDanger
$cancelButton.Enabled = $false
$cancelButton.Visible = $false
$footer.Controls.Add($cancelButton)

$progressBar = New-Object Windows.Forms.ProgressBar
$progressBar.Style = 'Blocks'
$progressBar.Size = New-Object Drawing.Size(210, 10)
$progressBar.Anchor = 'Bottom,Right'
$progressBar.Location = New-Object Drawing.Point(($form.ClientSize.Width - 232), 23)
$footer.Controls.Add($progressBar)

$statusLabel = New-Object Windows.Forms.Label
$statusLabel.Text = '就绪'
$statusLabel.ForeColor = $colorMuted
$statusLabel.TextAlign = 'MiddleRight'
$statusLabel.Size = New-Object Drawing.Size(300, 24)
$statusLabel.Anchor = 'Bottom,Right'
$statusLabel.Location = New-Object Drawing.Point(($form.ClientSize.Width - 322), 40)
$footer.Controls.Add($statusLabel)

$contentSplit = New-Object Windows.Forms.SplitContainer
$contentSplit.Dock = 'Fill'
$contentSplit.Orientation = 'Vertical'
$contentSplit.SplitterWidth = 4
$contentSplit.SplitterDistance = 50
$contentSplit.BackColor = $colorBorder
$contentSplit.Panel1.BackColor = $colorSurface
$contentSplit.Panel2.BackColor = $colorSurface
$contentSplit.Panel1.Padding = New-Object Windows.Forms.Padding(16, 14, 8, 12)
$contentSplit.Panel2.Padding = New-Object Windows.Forms.Padding(8, 14, 16, 12)
$form.Controls.Add($contentSplit)
$contentSplit.BringToFront()

$packageHeader = New-Object Windows.Forms.Label
$packageHeader.Text = '官方逻辑包'
$packageHeader.Font = $fontSection
$packageHeader.ForeColor = $colorText
$packageHeader.Dock = 'Top'
$packageHeader.Height = 28
$contentSplit.Panel1.Controls.Add($packageHeader)

$packageGrid = New-Object Windows.Forms.DataGridView
$packageGrid.Dock = 'Fill'
$packageGrid.BackgroundColor = $colorSurface
$packageGrid.BorderStyle = 'None'
$packageGrid.AllowUserToAddRows = $false
$packageGrid.AllowUserToDeleteRows = $false
$packageGrid.AllowUserToResizeRows = $false
$packageGrid.ReadOnly = $true
$packageGrid.MultiSelect = $false
$packageGrid.SelectionMode = 'FullRowSelect'
$packageGrid.RowHeadersVisible = $false
$packageGrid.AutoSizeRowsMode = 'None'
$packageGrid.RowTemplate.Height = 30
$packageGrid.EnableHeadersVisualStyles = $false
$packageGrid.ColumnHeadersDefaultCellStyle.BackColor = [Drawing.Color]::FromArgb(235, 241, 243)
$packageGrid.ColumnHeadersDefaultCellStyle.ForeColor = $colorText
$packageGrid.ColumnHeadersDefaultCellStyle.Font = $fontSection
$packageGrid.DefaultCellStyle.SelectionBackColor = [Drawing.Color]::FromArgb(214, 235, 238)
$packageGrid.DefaultCellStyle.SelectionForeColor = $colorText
$packageGrid.GridColor = $colorBorder
[void]$packageGrid.Columns.Add('PackageName', '包体')
[void]$packageGrid.Columns.Add('Size', '官方大小')
[void]$packageGrid.Columns.Add('State', '状态')
[void]$packageGrid.Columns.Add('Mapping', '腾挪批次')
$storageActionColumn = New-Object Windows.Forms.DataGridViewButtonColumn
$storageActionColumn.Name = 'StorageAction'
$storageActionColumn.HeaderText = '操作'
$storageActionColumn.UseColumnTextForButtonValue = $false
$storageActionColumn.FlatStyle = 'Standard'
[void]$packageGrid.Columns.Add($storageActionColumn)
$packageGrid.Columns['PackageName'].Width = 76
$packageGrid.Columns['Size'].Width = 82
$packageGrid.Columns['State'].Width = 118
$packageGrid.Columns['Mapping'].AutoSizeMode = 'Fill'
$packageGrid.Columns['StorageAction'].Width = 76
$contentSplit.Panel1.Controls.Add($packageGrid)
$packageGrid.BringToFront()

$rightSplit = New-Object Windows.Forms.SplitContainer
$rightSplit.Dock = 'Fill'
$rightSplit.Orientation = 'Horizontal'
$rightSplit.SplitterDistance = 315
$rightSplit.BackColor = $colorBorder
$rightSplit.Panel1.BackColor = $colorSurface
$rightSplit.Panel2.BackColor = $colorSurface
$contentSplit.Panel2.Controls.Add($rightSplit)

$mappingHeader = New-Object Windows.Forms.Label
$mappingHeader.Text = '共享容器腾挪明细'
$mappingHeader.Font = $fontSection
$mappingHeader.ForeColor = $colorText
$mappingHeader.Dock = 'Top'
$mappingHeader.Height = 28
$rightSplit.Panel1.Controls.Add($mappingHeader)

$mappingGrid = New-Object Windows.Forms.DataGridView
$mappingGrid.Dock = 'Fill'
$mappingGrid.BackgroundColor = $colorSurface
$mappingGrid.BorderStyle = 'None'
$mappingGrid.AllowUserToAddRows = $false
$mappingGrid.AllowUserToDeleteRows = $false
$mappingGrid.AllowUserToResizeRows = $false
$mappingGrid.ReadOnly = $true
$mappingGrid.MultiSelect = $false
$mappingGrid.SelectionMode = 'FullRowSelect'
$mappingGrid.RowHeadersVisible = $false
$mappingGrid.RowTemplate.Height = 27
$mappingGrid.EnableHeadersVisualStyles = $false
$mappingGrid.ColumnHeadersDefaultCellStyle.BackColor = [Drawing.Color]::FromArgb(235, 241, 243)
$mappingGrid.ColumnHeadersDefaultCellStyle.ForeColor = $colorText
$mappingGrid.ColumnHeadersDefaultCellStyle.Font = $fontSection
$mappingGrid.GridColor = $colorBorder
[void]$mappingGrid.Columns.Add('State', '类型')
[void]$mappingGrid.Columns.Add('File', '容器')
[void]$mappingGrid.Columns.Add('Size', '大小')
[void]$mappingGrid.Columns.Add('Source', '原路径')
[void]$mappingGrid.Columns.Add('Target', '目标路径')
$mappingGrid.Columns['State'].Width = 68
$mappingGrid.Columns['File'].Width = 105
$mappingGrid.Columns['Size'].Width = 82
$mappingGrid.Columns['Source'].AutoSizeMode = 'Fill'
$mappingGrid.Columns['Target'].AutoSizeMode = 'Fill'
$rightSplit.Panel1.Controls.Add($mappingGrid)
$mappingGrid.BringToFront()

$logHeader = New-Object Windows.Forms.Label
$logHeader.Text = '操作日志'
$logHeader.Font = $fontSection
$logHeader.ForeColor = $colorText
$logHeader.Dock = 'Top'
$logHeader.Height = 28
$rightSplit.Panel2.Controls.Add($logHeader)

$logText = New-Object Windows.Forms.RichTextBox
$logText.Dock = 'Fill'
$logText.ReadOnly = $true
$logText.BorderStyle = 'None'
$logText.BackColor = [Drawing.Color]::FromArgb(248, 250, 251)
$logText.ForeColor = $colorText
$logText.Font = New-Object Drawing.Font('Consolas', 9)
$rightSplit.Panel2.Controls.Add($logText)
$logText.BringToFront()

function Append-Log {
    param([string]$Text, $Color = $null)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    if ($null -eq $Color) { $Color = $colorText }
    $logText.SelectionStart = $logText.TextLength
    $logText.SelectionColor = $Color
    $logText.AppendText("[$([DateTime]::Now.ToString('HH:mm:ss'))] $Text`r`n")
    $logText.SelectionStart = $logText.TextLength
    $logText.ScrollToCaret()
}

function Set-UiBusy {
    param([bool]$Busy, [string]$Message = '')
    foreach ($control in @($previewButton, $migrateButton, $verifyButton, $restoreButton, $launcherButton, $refreshButton, $auditButton, $acceptUpdatesButton, $reconcileButton, $toolsButton, $gameBrowseButton, $storeBrowseButton, $packageGrid)) {
        $control.Enabled = -not $Busy
    }
    $cancelButton.Enabled = $Busy -and -not $script:CancelRequested
    $cancelButton.Visible = $Busy
    $progressBar.Style = if ($Busy) { 'Marquee' } else { 'Blocks' }
    $progressBar.MarqueeAnimationSpeed = if ($Busy) { 24 } else { 0 }
    if (-not [string]::IsNullOrWhiteSpace($Message)) { $statusLabel.Text = $Message }
}

function Request-BackendCancellation {
    if ($null -eq $script:BackendProcess -or $script:BackendProcess.HasExited) { return }
    if ($script:CancelRequested) { return }
    $script:CancelRequested = $true
    if (-not [string]::IsNullOrWhiteSpace($script:BackendCancelFile)) {
        $directory = Split-Path $script:BackendCancelFile -Parent
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $directory -Force)
        }
        [IO.File]::WriteAllText($script:BackendCancelFile, [DateTime]::UtcNow.ToString('o'))
    }
    $cancelButton.Enabled = $false
    $statusLabel.Text = "$($script:BackendStage)：正在安全停止…"
    Append-Log '已请求停止。哈希与复制会在下一个数据块停止，文件替换会在当前单文件事务完成后停止。' $colorWarning
}

function Update-ContentLayout {
    if ($contentSplit.ClientSize.Width -lt 950) { return }
    $panel1Minimum = 430
    $panel2Minimum = 500
    $desired = [int]($contentSplit.ClientSize.Width * 0.43)
    $maximum = $contentSplit.ClientSize.Width - $panel2Minimum - $contentSplit.SplitterWidth
    $contentSplit.Panel1MinSize = 25
    $contentSplit.Panel2MinSize = 25
    $contentSplit.SplitterDistance = [Math]::Min($maximum, [Math]::Max($panel1Minimum, $desired))
    $contentSplit.Panel1MinSize = $panel1Minimum
    $contentSplit.Panel2MinSize = $panel2Minimum
}

function Update-SpaceLabel {
    try {
        $gameDrive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot($script:GameRoot))
        $storeDrive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot($script:StoreRoot))
        $spaceLabel.Text = "源卷可用：$(Format-Bytes $gameDrive.AvailableFreeSpace)    扩展卷可用：$(Format-Bytes $storeDrive.AvailableFreeSpace)    文件系统：$($gameDrive.DriveFormat) → $($storeDrive.DriveFormat)"
    }
    catch {
        $spaceLabel.Text = "无法读取磁盘空间：$($_.Exception.Message)"
    }
}

function Populate-PackageGrid {
    $selectedKey = if ($null -ne $script:SelectedPackage) { $script:SelectedPackage.Key } else { '' }
    $packageGrid.Rows.Clear()
    $script:CurrentInventory = @(Get-PackageInventory)
    foreach ($package in $script:CurrentInventory) {
        $rowIndex = $packageGrid.Rows.Add($package.Name, $package.SizeText, $package.State, $package.MappingText, $package.StorageAction)
        $row = $packageGrid.Rows[$rowIndex]
        $row.Tag = $package
        $row.Cells['StorageAction'].ToolTipText = if ($package.MappedCount -gt 0) {
            '把这个腾挪批次的共享容器安全搬回游戏盘，并删除扩展盘副本'
        }
        else { '当前没有扩展盘映射' }
        if ($package.MappedCount -gt 0 -and $package.Installed) {
            $row.DefaultCellStyle.ForeColor = $colorSuccess
        }
        elseif ($package.MappedCount -gt 0 -and -not $package.Installed) {
            $row.DefaultCellStyle.ForeColor = $colorWarning
        }
        elseif ($package.State -eq '未下载') {
            $row.DefaultCellStyle.ForeColor = $colorMuted
        }
        elseif ($package.State -in @('下载中', '等待下载')) {
            $row.DefaultCellStyle.ForeColor = $colorWarning
        }
        if ($package.Key -eq $selectedKey) {
            $row.Selected = $true
            $packageGrid.CurrentCell = $row.Cells[0]
        }
    }
    if ($packageGrid.Rows.Count -gt 0 -and $packageGrid.SelectedRows.Count -eq 0) {
        $packageGrid.Rows[0].Selected = $true
        $packageGrid.CurrentCell = $packageGrid.Rows[0].Cells[0]
    }
}

function Get-DownloadSpacePlan {
    param([Parameter(Mandatory = $true)]$Package)
    $gameDrive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot($script:GameRoot))
    [long]$sourceFreeBytes = if (-not [string]::IsNullOrWhiteSpace($script:RenderPreviewPath) -and $RenderPreviewSourceFreeBytes -ge 0) {
        $RenderPreviewSourceFreeBytes
    }
    else {
        [long]$gameDrive.AvailableFreeSpace
    }
    [long]$requiredFreeBytes = [long]$Package.SizeBytes + [long]$script:DownloadSafetyReserveBytes
    [long]$moveBytes = [Math]::Max([long]0, ($requiredFreeBytes - $sourceFreeBytes))
    return [pscustomobject]@{
        SourceFreeBytes   = $sourceFreeBytes
        RequiredFreeBytes = $requiredFreeBytes
        MoveBytes         = $moveBytes
    }
}

function Show-MappingForPackage {
    param([Parameter(Mandatory = $true)]$Package)
    $script:SelectedPackage = $Package
    $mappingGrid.Rows.Clear()
    $paths = Get-StoragePaths
    $existing = @(Get-RoutedEntriesForLabel $Package.Key)
    [long]$existingBytes = 0
    foreach ($entry in $existing) {
        [long]$entryBytes = Get-EntryCurrentBytes $entry
        $existingBytes += $entryBytes
        [void]$mappingGrid.Rows.Add(
            '共享容器',
            [IO.Path]::GetFileName($entry.SourcePath),
            (Format-Bytes $entryBytes),
            $entry.SourcePath,
            $entry.TargetPath)
    }

    $downloadPlan = if ($Package.Installed) { $null } else { Get-DownloadSpacePlan $Package }
    [long]$requestedMoveBytes = if ($Package.Installed) {
        [Math]::Max([long]0, ([long]$Package.SizeBytes - $existingBytes))
    }
    else {
        [long]$downloadPlan.MoveBytes
    }
    [long]$plannedContainerBytes = 0
    if ($requestedMoveBytes -gt 0) {
        $planned = @(Select-PhysicalContainers $requestedMoveBytes)
        foreach ($file in $planned) {
            $plannedContainerBytes += [long]$file.Length
            [void]$mappingGrid.Rows.Add(
                '计划',
                $file.Name,
                (Format-Bytes ([long]$file.Length)),
                $file.FullName,
                (Join-Path $paths.PayloadPath $file.Name))
        }
    }
    elseif (-not $Package.Installed) {
        [void]$mappingGrid.Rows.Add(
            '无需腾出',
            '—',
            (Format-Bytes ([long]$downloadPlan.SourceFreeBytes)),
            '源卷已有足够可用空间',
            '直接交给官方启动器下载')
    }
    $Package | Add-Member -MemberType NoteProperty -Name RequestedMoveBytes -Value $requestedMoveBytes -Force
    $Package | Add-Member -MemberType NoteProperty -Name RouterMoveTargetBytes -Value ([long]($existingBytes + $requestedMoveBytes)) -Force
    $Package | Add-Member -MemberType NoteProperty -Name PlannedContainerBytes -Value $plannedContainerBytes -Force
    $Package | Add-Member -MemberType NoteProperty -Name DownloadSpacePlan -Value $downloadPlan -Force
    $mappedText = if ($existingBytes -gt 0) { "，腾挪批次 $(Format-Bytes $existingBytes)" } else { '' }
    $mappingHeader.Text = "共享容器腾挪 · $($Package.Name) $($Package.SizeText)$mappedText（标签不代表内容归属）"
    $migrateButton.Text = if ($Package.Installed) {
        '一键迁移并校验'
    }
    elseif ($requestedMoveBytes -gt 0) {
        '腾出缺口并下载'
    }
    else {
        '直接官方下载'
    }
    $migrateButton.Enabled = (($Package.Installed -and $requestedMoveBytes -gt 0) -or -not $Package.Installed) -and ($null -eq $script:BackendProcess)
    $verifyButton.Enabled = $existing.Count -gt 0 -and ($null -eq $script:BackendProcess)
    $restoreButton.Enabled = $existing.Count -gt 0 -and ($null -eq $script:BackendProcess)
    $acceptUpdatesButton.Enabled = $existing.Count -gt 0 -and ($null -eq $script:BackendProcess)
    $verifyMenuItem.Enabled = $existing.Count -gt 0 -and ($null -eq $script:BackendProcess)
    $restoreMenuItem.Enabled = $existing.Count -gt 0 -and ($null -eq $script:BackendProcess)
    $acceptUpdatesMenuItem.Enabled = $existing.Count -gt 0 -and ($null -eq $script:BackendProcess)
    $reconcileMenuItem.Enabled = $existing.Count -gt 0 -and ($null -eq $script:BackendProcess)
    $statusLabel.Text = if ($existing.Count -gt 0 -and -not $Package.Installed) {
        "$($Package.Name) 未安装；点【释放 E】可清空映射"
    }
    elseif ($Package.Installed -and $existing.Count -gt 0) {
        '逻辑包已安装；共享容器腾挪批次工作正常'
    }
    elseif ($Package.Installed) {
        '逻辑包已安装；当前没有扩展盘腾挪批次'
    }
    elseif ($requestedMoveBytes -gt 0) {
        "空间缺口 $(Format-Bytes $requestedMoveBytes)；仅迁移覆盖缺口的完整容器"
    }
    else {
        '源卷空间充足，无需腾出；可直接交给官方启动器'
    }
}

function Refresh-AllState {
    try {
        $script:GameRoot = [IO.Path]::GetFullPath($gameText.Text).TrimEnd('\')
        $script:StoreRoot = [IO.Path]::GetFullPath($storeText.Text).TrimEnd('\')
        Update-SpaceLabel
        Populate-PackageGrid
        if ($packageGrid.SelectedRows.Count -gt 0) {
            Show-MappingForPackage $packageGrid.SelectedRows[0].Tag
        }
        Append-Log '状态已刷新。' $colorMuted
    }
    catch {
        $statusLabel.Text = '读取失败'
        Append-Log $_.Exception.Message $colorDanger
        if (-not [string]::IsNullOrWhiteSpace($script:RenderPreviewPath)) { throw }
        [Windows.Forms.MessageBox]::Show($_.Exception.Message, $script:AppTitle, 'OK', 'Error') | Out-Null
    }
}

function Build-BackendArguments {
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [Parameter(Mandatory = $true)]$Package,
        [switch]$Execute,
        [switch]$AcceptUpdates,
        [long]$MoveBytes = 0,
        [string]$NewStoreRoot = '',
        [string]$CancelFile = ''
    )
    $arguments = @(
        '-NoLogo',
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        (Quote-ProcessArgument $script:RouterPath),
        '-Action',
        $Action,
        '-GameRoot',
        (Quote-ProcessArgument $script:GameRoot),
        '-StoreRoot',
        (Quote-ProcessArgument $script:StoreRoot)
    )
    if ($Action -notin @('Audit', 'RelocateStore')) {
        $arguments += @('-PlanLabel', (Quote-ProcessArgument $Package.Key))
    }
    if ($Action -eq 'Migrate') {
        $requestedBytes = if ($MoveBytes -gt 0) { $MoveBytes } else { [long]$Package.SizeBytes }
        $arguments += @('-MoveBytes', [string]$requestedBytes)
    }
    if ($Action -eq 'RelocateStore') {
        $arguments += @('-NewStoreRoot', (Quote-ProcessArgument $NewStoreRoot))
    }
    if (-not [string]::IsNullOrWhiteSpace($CancelFile)) { $arguments += @('-CancelFile', (Quote-ProcessArgument $CancelFile)) }
    if ($Execute) { $arguments += '-Execute' }
    if ($AcceptUpdates) { $arguments += '-AcceptOfficialUpdates' }
    if ($Action -eq 'Migrate' -and $Execute) { $arguments += '-AcceptCompatibilityRisk' }
    return ($arguments -join ' ')
}

function Start-BackendOperation {
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [Parameter(Mandatory = $true)]$Package,
        [switch]$Execute,
        [switch]$AcceptUpdates,
        [long]$MoveBytes = 0,
        [string]$NewStoreRoot = '',
        [string]$Stage = ''
    )
    if ($null -ne $script:BackendProcess) { throw '已有操作正在进行。' }
    $cancelDirectory = Join-Path $script:ProjectRoot '.local\cancel'
    if (-not (Test-Path -LiteralPath $cancelDirectory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $cancelDirectory -Force)
    }
    $script:BackendCancelFile = Join-Path $cancelDirectory (([guid]::NewGuid().ToString('N')) + '.signal')
    $script:CancelRequested = $false
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = Build-BackendArguments -Action $Action -Package $Package -Execute:$Execute -AcceptUpdates:$AcceptUpdates -MoveBytes $MoveBytes -NewStoreRoot $NewStoreRoot -CancelFile $script:BackendCancelFile
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = $script:ProjectRoot
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $psi
    if (-not $process.Start()) { throw '无法启动后台操作。' }
    $script:BackendOutputTask = $process.StandardOutput.ReadToEndAsync()
    $script:BackendErrorTask = $process.StandardError.ReadToEndAsync()
    $script:BackendProcess = $process
    $script:BackendStage = if ([string]::IsNullOrWhiteSpace($Stage)) { $Action } else { $Stage }
    $script:PendingPackage = $Package
    Set-UiBusy $true "$($Package.Name)：$($script:BackendStage) 进行中…"
    Append-Log "$($Package.Name)：启动 $($script:BackendStage)。" $colorPrimary
}

function Request-ReleasePackageMapping {
    param([Parameter(Mandatory = $true)]$Package)

    $entries = @(Get-RoutedEntriesForLabel $Package.Key)
    if ($entries.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('这个逻辑包标签下没有扩展盘映射。', '无需释放', 'OK', 'Information') | Out-Null
        return
    }
    [long]$releaseBytes = Get-EntryCurrentBytesSum -Entries $entries
    $gameDrive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot($script:GameRoot))
    [long]$requiredBytes = $releaseBytes + 256MB
    if ($gameDrive.AvailableFreeSpace -lt $requiredBytes) {
        $message = "D 盘当前可用 $(Format-Bytes ([long]$gameDrive.AvailableFreeSpace))，安全搬回需要至少 $(Format-Bytes $requiredBytes)。`r`n`r`n请先释放 D 盘空间，或继续保留当前映射。"
        [Windows.Forms.MessageBox]::Show($message, '游戏盘空间不足', 'OK', 'Error') | Out-Null
        return
    }

    $officialState = if ($Package.Installed) { '官方状态：已安装' } else { '官方状态：未安装' }
    $message = "将释放「$($Package.Name)」标签下的扩展盘占用：`r`n`r`n" +
        "• $($entries.Count) 个共享容器，当前实际大小 $(Format-Bytes $releaseBytes)`r`n" +
        "• 逐文件复制回 D 盘并执行双端 SHA-256 校验`r`n" +
        "• 把 D 盘符号链接替换为普通文件，再删除 E 盘副本`r`n`r`n" +
        "$officialState。这个标签只记录当时为谁腾空间；容器可能混有核心资源和其他逻辑包，所以工具会完整搬回，绝不会按【$($Package.Name)】名义直接删除共享容器内容。`r`n`r`n" +
        "完成后：E 盘约增加 $(Format-Bytes $releaseBytes)，D 盘约减少同等可用空间，总占用基本不变。`r`n`r`n请先完全退出游戏和官方启动器。继续吗？"
    if ([Windows.Forms.MessageBox]::Show($message, '确认释放扩展盘', 'YesNo', 'Warning') -ne 'Yes') { return }
    try {
        Start-BackendOperation -Action 'ReleaseMapping' -Package $Package -Execute -Stage '释放扩展盘'
    }
    catch {
        Append-Log $_.Exception.Message $colorDanger
    }
}

function Save-OfficialDownloadBaseline {
    param([Parameter(Mandatory = $true)]$Package)

    $probePath = Join-Path $script:ProjectRoot 'download-probe.ps1'
    if (-not (Test-Path -LiteralPath $probePath -PathType Leaf)) { throw "未找到下载探针：$probePath" }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = @(
        '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', (Quote-ProcessArgument $probePath),
        '-Action', 'Snapshot',
        '-GameRoot', (Quote-ProcessArgument $script:GameRoot),
        '-Package', $Package.Key
    ) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $psi
    if (-not $process.Start()) { throw '无法启动官方下载探针。' }
    $outputTask = $process.StandardOutput.ReadToEndAsync()
    $errorTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(15000)) {
        $process.Kill()
        throw '保存官方下载基线超时。'
    }
    $process.WaitForExit()
    $output = $outputTask.Result
    $errorOutput = $errorTask.Result
    $exitCode = $process.ExitCode
    $process.Dispose()
    if (-not [string]::IsNullOrWhiteSpace($output)) { Append-Log $output.Trim() $colorMuted }
    if ($exitCode -ne 0) { throw "保存官方下载基线失败：$errorOutput" }
}

function Open-OfficialLauncher {
    $launcherPath = Join-Path (Join-Path $script:GameRoot 'Win32\deploy') 'launcher.exe'
    if (-not (Test-Path -LiteralPath $launcherPath -PathType Leaf)) { throw "未找到官方启动器：$launcherPath" }
    Start-Process -FilePath $launcherPath | Out-Null
    Append-Log '已打开官方启动器。资源选择、下载与删除仍由官方完成。' $colorWarning
}

if (-not [string]::IsNullOrWhiteSpace($script:RenderPreviewPath)) {
    Append-Log "$script:AppTitle $script:AppVersion 视觉验收。"
    Refresh-AllState
    $form.Show()
    [Windows.Forms.Application]::DoEvents()
    if (-not [string]::IsNullOrWhiteSpace($RenderPreviewPackage)) {
        foreach ($row in $packageGrid.Rows) {
            if ($null -ne $row.Tag -and $row.Tag.Key -eq $RenderPreviewPackage) {
                $packageGrid.ClearSelection()
                $row.Selected = $true
                $packageGrid.CurrentCell = $row.Cells[0]
                Show-MappingForPackage $row.Tag
                break
            }
        }
    }
    if ($RenderPreviewBusy) {
        $script:BackendStage = '完整校验'
        Set-UiBusy $true '完整校验进行中；可以安全停止'
    }
    Update-ContentLayout
    [Windows.Forms.Application]::DoEvents()
    [Threading.Thread]::Sleep(400)
    [Windows.Forms.Application]::DoEvents()
    $previewPath = [IO.Path]::GetFullPath($script:RenderPreviewPath)
    $previewDirectory = Split-Path $previewPath -Parent
    if (-not (Test-Path -LiteralPath $previewDirectory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $previewDirectory -Force)
    }
    $bitmap = New-Object Drawing.Bitmap($form.Width, $form.Height)
    try {
        $bounds = New-Object Drawing.Rectangle(0, 0, $form.Width, $form.Height)
        $form.DrawToBitmap($bitmap, $bounds)
        $bitmap.Save($previewPath, [Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        $bitmap.Dispose()
        $form.Close()
        $form.Dispose()
    }
    exit 0
}

$backendTimer = New-Object Windows.Forms.Timer
$backendTimer.Interval = 400
$backendTimer.Add_Tick({
    if ($null -eq $script:BackendProcess) { return }
    if (-not $script:BackendProcess.HasExited) { return }

    $process = $script:BackendProcess
    $stage = $script:BackendStage
    $package = $script:PendingPackage
    $wasCancelRequested = $script:CancelRequested
    $process.WaitForExit()
    $output = if ($null -ne $script:BackendOutputTask) { $script:BackendOutputTask.Result } else { '' }
    $errorOutput = if ($null -ne $script:BackendErrorTask) { $script:BackendErrorTask.Result } else { '' }
    $exitCode = $process.ExitCode
    $process.Dispose()
    $script:BackendProcess = $null
    $script:BackendOutputTask = $null
    $script:BackendErrorTask = $null
    if (-not [string]::IsNullOrWhiteSpace($script:BackendCancelFile) -and
        (Test-Path -LiteralPath $script:BackendCancelFile -PathType Leaf)) {
        Remove-Item -LiteralPath $script:BackendCancelFile -Force
    }
    $script:BackendCancelFile = $null
    $script:CancelRequested = $false

    if (-not [string]::IsNullOrWhiteSpace($output)) { Append-Log $output.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($errorOutput)) { Append-Log $errorOutput.Trim() $colorDanger }

    if ($exitCode -eq 2) {
        $script:PendingOfficialDownload = $null
        $script:PendingStoreRoot = $null
        Set-UiBusy $false "$($package.Name)：$stage 已停止"
        Append-Log "$($package.Name)：$stage 已在安全检查点停止。" $colorWarning
        Refresh-AllState
        return
    }

    if ($exitCode -ne 0) {
        $script:PendingOfficialDownload = $null
        $script:PendingStoreRoot = $null
        Set-UiBusy $false "$($package.Name)：$stage 失败"
        Append-Log "$($package.Name)：$stage 失败，退出码 $exitCode。" $colorDanger
        Refresh-AllState
        return
    }

    if ($stage -eq '迁移') {
        if ($wasCancelRequested) {
            $script:PendingOfficialDownload = $null
            Set-UiBusy $false "$($package.Name)：迁移已完成，后续校验已取消"
            Append-Log "$($package.Name)：迁移恰好在停止请求前完成；未自动启动后续校验，请稍后手动校验。" $colorWarning
            Refresh-AllState
            return
        }
        Append-Log "$($package.Name)：迁移完成，开始完整 SHA-256 校验。" $colorSuccess
        Start-BackendOperation -Action 'Verify' -Package $package -Stage '自动校验'
        return
    }

    if ($stage -eq '切换扩展存储目录' -and -not [string]::IsNullOrWhiteSpace($script:PendingStoreRoot)) {
        $script:StoreRoot = [IO.Path]::GetFullPath($script:PendingStoreRoot).TrimEnd('\')
        $storeText.Text = $script:StoreRoot
        $script:PendingStoreRoot = $null
        Append-Log "扩展存储目录已切换到：$script:StoreRoot" $colorSuccess
    }

    if ($stage -eq '自动校验' -and $null -ne $script:PendingOfficialDownload) {
        try {
            Save-OfficialDownloadBaseline $script:PendingOfficialDownload
            Open-OfficialLauncher
            Append-Log "$($script:PendingOfficialDownload.Name)：空间准备与基线保存完成，请在官方启动器中确认下载。" $colorSuccess
        }
        catch {
            Append-Log $_.Exception.Message $colorDanger
        }
        finally {
            $script:PendingOfficialDownload = $null
        }
    }

    Set-UiBusy $false "$($package.Name)：$stage 完成"
    Append-Log "$($package.Name)：$stage 完成。" $colorSuccess
    Refresh-AllState
})
$backendTimer.Start()

$packageGrid.Add_SelectionChanged({
    if ($packageGrid.SelectedRows.Count -gt 0) {
        $package = $packageGrid.SelectedRows[0].Tag
        if ($null -ne $package) {
            try { Show-MappingForPackage $package } catch { Append-Log $_.Exception.Message $colorDanger }
        }
    }
})

$packageGrid.Add_CellContentClick({
    if ($_.RowIndex -lt 0 -or $_.ColumnIndex -lt 0) { return }
    if ($packageGrid.Columns[$_.ColumnIndex].Name -ne 'StorageAction') { return }
    $package = $packageGrid.Rows[$_.RowIndex].Tag
    if ($null -eq $package -or [int]$package.MappedCount -le 0) { return }
    $script:SelectedPackage = $package
    Request-ReleasePackageMapping $package
})

$refreshButton.Add_Click({ Refresh-AllState })
$toolsButton.Add_Click({ $toolsMenu.Show($toolsButton, (New-Object Drawing.Point(0, $toolsButton.Height))) })
$verifyMenuItem.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    try { Start-BackendOperation -Action 'Verify' -Package $script:SelectedPackage -Stage '完整校验' } catch { Append-Log $_.Exception.Message $colorDanger }
})
$auditMenuItem.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    try { Start-BackendOperation -Action 'Audit' -Package $script:SelectedPackage -Stage '映射环境检查' } catch { Append-Log $_.Exception.Message $colorDanger }
})
$acceptUpdatesMenuItem.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    $package = $script:SelectedPackage
    $message = "仅在官方启动器已关闭，并且刚刚完成官方资源下载、更新或修复时使用。`r`n`r`n工具会先对「$($package.Name)」的源路径与扩展盘目标执行完整 SHA-256 一致性校验；通过后才把当前文件哈希记为新的可信基线，旧基线仍保留在历史记录中。继续吗？"
    if ([Windows.Forms.MessageBox]::Show($message, '确认接受官方更新', 'YesNo', 'Warning') -ne 'Yes') { return }
    try { Start-BackendOperation -Action 'Verify' -Package $package -Execute -AcceptUpdates -Stage '接受官方更新' } catch { Append-Log $_.Exception.Message $colorDanger }
})
$reconcileMenuItem.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    $package = $script:SelectedPackage
    $message = "这是映射故障修复工具，不会清理状态正常的扩展盘占用。`r`n`r`n它只修正断链、过期清单状态，以及经完整 SHA-256 证明与 D 盘文件相同的重复副本。若只是想把健康映射从 E 盘清空，请取消并在左侧逻辑包行点击【释放 E】。`r`n`r`n请先完全退出游戏和官方启动器。继续检查并修复吗？"
    if ([Windows.Forms.MessageBox]::Show($message, '确认修复映射状态', 'YesNo', 'Information') -ne 'Yes') { return }
    try { Start-BackendOperation -Action 'Reconcile' -Package $package -Execute -Stage '修复映射状态' } catch { Append-Log $_.Exception.Message $colorDanger }
})
$restoreMenuItem.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    Request-ReleasePackageMapping $script:SelectedPackage
})
$auditButton.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    try { Start-BackendOperation -Action 'Audit' -Package $script:SelectedPackage -Stage '映射环境检查' } catch { Append-Log $_.Exception.Message $colorDanger }
})
$reconcileButton.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    $package = $script:SelectedPackage
    $message = "这是映射故障修复工具，不会清理状态正常的扩展盘占用。它只修正断链、过期清单状态和经 SHA-256 证明相同的重复副本。继续吗？"
    if ([Windows.Forms.MessageBox]::Show($message, '确认修复映射状态', 'YesNo', 'Information') -ne 'Yes') { return }
    try {
        Start-BackendOperation -Action 'Reconcile' -Package $package -Execute -Stage '修复映射状态'
    }
    catch {
        Append-Log $_.Exception.Message $colorDanger
    }
})
$acceptUpdatesButton.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    $package = $script:SelectedPackage
    $message = "仅在官方启动器已关闭，并且刚刚完成官方资源下载、更新或修复时使用。`r`n`r`n工具会先对「$($package.Name)」的源路径与扩展盘目标执行完整 SHA-256 一致性校验；通过后才把当前文件哈希记为新的可信基线，旧基线仍保留在历史记录中。继续吗？"
    if ([Windows.Forms.MessageBox]::Show($message, '确认接受官方更新', 'YesNo', 'Warning') -ne 'Yes') { return }
    try {
        Start-BackendOperation -Action 'Verify' -Package $package -Execute -AcceptUpdates -Stage '接受官方更新'
    }
    catch {
        Append-Log $_.Exception.Message $colorDanger
    }
})
$previewButton.Add_Click({
    if ($null -ne $script:SelectedPackage) {
        try { Show-MappingForPackage $script:SelectedPackage; Append-Log "$($script:SelectedPackage.Name)：映射预览已更新。" } catch { Append-Log $_.Exception.Message $colorDanger }
    }
})

$gameBrowseButton.Add_Click({
    $dialog = New-Object Windows.Forms.FolderBrowserDialog
    $dialog.Description = '选择《燕云十六声》游戏根目录'
    $dialog.SelectedPath = $gameText.Text
    if ($dialog.ShowDialog() -eq 'OK') { $gameText.Text = $dialog.SelectedPath; Refresh-AllState }
    $dialog.Dispose()
})

$storeBrowseButton.Add_Click({
    $dialog = New-Object Windows.Forms.FolderBrowserDialog
    $dialog.Description = '选择新的扩展存储根目录；已有映射时将安全切换全部目标'
    $dialog.SelectedPath = $storeText.Text
    if ($dialog.ShowDialog() -eq 'OK') {
        $newRoot = [IO.Path]::GetFullPath($dialog.SelectedPath).TrimEnd('\')
        if (-not $newRoot.Equals($script:StoreRoot, [StringComparison]::OrdinalIgnoreCase)) {
            $routedEntries = @(Get-AllRoutedEntries)
            if ($routedEntries.Count -eq 0) {
                $storeText.Text = $newRoot
                Refresh-AllState
            }
            else {
                [long]$routedBytes = 0
                foreach ($entry in $routedEntries) { $routedBytes += (Get-EntryCurrentBytes $entry) }
                $message = "当前有 $($routedEntries.Count) 个映射容器，共 $(Format-Bytes $routedBytes)。`r`n`r`n工具将逐文件复制到新目录、校验 SHA-256、切换源链接，再删除旧实体；停止请求只会在安全事务边界生效。`r`n`r`n旧目录：$script:StoreRoot`r`n新目录：$newRoot`r`n`r`n继续吗？"
                if ([Windows.Forms.MessageBox]::Show($message, '确认切换扩展存储目录', 'YesNo', 'Warning') -eq 'Yes') {
                    $package = if ($null -ne $script:SelectedPackage) { $script:SelectedPackage } else { $script:CurrentInventory[0] }
                    $script:PendingStoreRoot = $newRoot
                    try {
                        Start-BackendOperation -Action 'RelocateStore' -Package $package -Execute -NewStoreRoot $newRoot -Stage '切换扩展存储目录'
                    }
                    catch {
                        $script:PendingStoreRoot = $null
                        Append-Log $_.Exception.Message $colorDanger
                    }
                }
            }
        }
    }
    $dialog.Dispose()
})

$migrateButton.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    $package = $script:SelectedPackage
    $isDownloadPreparation = -not $package.Installed
    [long]$requiredMoveBytes = [long]$package.RequestedMoveBytes
    if ($isDownloadPreparation -and $requiredMoveBytes -eq 0) {
        $plan = $package.DownloadSpacePlan
        $message = "D 盘当前可用 $(Format-Bytes ([long]$plan.SourceFreeBytes))，已经覆盖「$($package.Name)」包体 $(Format-Bytes ([long]$package.SizeBytes)) 和 2 GiB 安全缓冲。`r`n`r`n无需迁移任何现有资源。工具只保存下载基线并打开官方启动器，仍由你在官方界面确认下载。继续吗？"
        if ([Windows.Forms.MessageBox]::Show($message, '确认直接官方下载', 'YesNo', 'Information') -ne 'Yes') { return }
        try {
            Save-OfficialDownloadBaseline $package
            Open-OfficialLauncher
            Append-Log "$($package.Name)：源卷空间充足，未迁移文件，已打开官方启动器。" $colorSuccess
        }
        catch {
            Append-Log $_.Exception.Message $colorDanger
        }
        return
    }
    $message = if ($isDownloadPreparation) {
        $plan = $package.DownloadSpacePlan
        "D 盘当前可用 $(Format-Bytes ([long]$plan.SourceFreeBytes))，按包体加 2 GiB 缓冲计算仍差 $(Format-Bytes $requiredMoveBytes)。`r`n`r`n工具只迁出覆盖缺口所需的完整共享容器，当前预览约 $(Format-Bytes ([long]$package.PlannedContainerBytes))，不会迁移整个包体，也不会删除逻辑资源。迁移、校验后保存基线并打开官方启动器。继续吗？"
    }
    else {
        "将为「$($package.Name)」迁移等量完整官方容器到：`r`n$script:StoreRoot`r`n`r`n逻辑资源混存在容器中，这不是提取或改写单个包。继续吗？"
    }
    $caption = if ($isDownloadPreparation) { '确认腾出空间并准备下载' } else { '确认一键迁移' }
    if ([Windows.Forms.MessageBox]::Show($message, $caption, 'YesNo', 'Warning') -ne 'Yes') { return }
    $script:PendingOfficialDownload = if ($isDownloadPreparation) { $package } else { $null }
    try { Start-BackendOperation -Action 'Migrate' -Package $package -Execute -MoveBytes ([long]$package.RouterMoveTargetBytes) -Stage '迁移' } catch { $script:PendingOfficialDownload = $null; Append-Log $_.Exception.Message $colorDanger }
})

$verifyButton.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    try { Start-BackendOperation -Action 'Verify' -Package $script:SelectedPackage -Stage '完整校验' } catch { Append-Log $_.Exception.Message $colorDanger }
})

$restoreButton.Add_Click({
    if ($null -eq $script:SelectedPackage) { return }
    Request-ReleasePackageMapping $script:SelectedPackage
})

$launcherButton.Add_Click({
    try { Open-OfficialLauncher } catch { [Windows.Forms.MessageBox]::Show($_.Exception.Message, $script:AppTitle, 'OK', 'Error') | Out-Null }
})

$cancelButton.Add_Click({ Request-BackendCancellation })

$form.Add_FormClosing({
    if ($null -ne $script:BackendProcess -and -not $script:BackendProcess.HasExited) {
        $_.Cancel = $true
        $answer = [Windows.Forms.MessageBox]::Show('后台操作仍在进行。要请求安全停止吗？窗口会在操作到达安全检查点后恢复可关闭状态。', $script:AppTitle, 'YesNo', 'Warning')
        if ($answer -eq 'Yes') { Request-BackendCancellation }
    }
})

$form.Add_Shown({
    Append-Log "$script:AppTitle $script:AppVersion 已启动。"
    Refresh-AllState
    Update-ContentLayout
})

$form.Add_Resize({ Update-ContentLayout })

[void][Windows.Forms.Application]::Run($form)
