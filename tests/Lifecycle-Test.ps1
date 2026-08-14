[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$SourceVolumeRoot,
    [Parameter(Mandatory = $true)][string]$TargetVolumeRoot
)

$ErrorActionPreference = 'Stop'
$testId = [guid]::NewGuid().ToString('N')
$sourceRoot = Join-Path $SourceVolumeRoot "yysls-router-lifecycle-$testId"
$targetRoot = Join-Path $TargetVolumeRoot "yysls-router-lifecycle-$testId"
$gameRoot = Join-Path $sourceRoot 'game'
$patchRoot = Join-Path $gameRoot 'yysls_medium\LocalData\Patch'
$storeRoot = Join-Path $targetRoot 'store'
$router = Join-Path (Split-Path $PSScriptRoot -Parent) 'router.ps1'

function Get-TestInstallationId {
    param([string]$RootPath)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(([IO.Path]::GetFullPath($RootPath).TrimEnd('\')).ToLowerInvariant())
        $hash = $sha.ComputeHash($bytes)
        return (-join ($hash | ForEach-Object { $_.ToString('x2') })).Substring(0, 12)
    }
    finally { $sha.Dispose() }
}

try {
    New-Item -ItemType Directory -Path $patchRoot -Force | Out-Null
    New-Item -ItemType Directory -Path $storeRoot -Force | Out-Null
    $installId = Get-TestInstallationId $gameRoot
    $installStore = Join-Path $storeRoot "install-$installId"
    $payloadRoot = Join-Path $installStore 'Patch'
    $metadataRoot = Join-Path $installStore '.yysls-router'
    New-Item -ItemType Directory -Path $payloadRoot -Force | Out-Null
    New-Item -ItemType Directory -Path $metadataRoot -Force | Out-Null

    $source1 = Join-Path $patchRoot 'Patch1.mpk'
    $target1 = Join-Path $payloadRoot 'Patch1.mpk'
    $source2 = Join-Path $patchRoot 'Patch2.mpk'
    $target2 = Join-Path $payloadRoot 'Patch2.mpk'
    $source3 = Join-Path $patchRoot 'Patch3.mpk'
    $target3 = Join-Path $payloadRoot 'Patch3.mpk'
    [IO.File]::WriteAllText($source2, 'official source only')
    [IO.File]::WriteAllText($source3, 'byte-identical official source')
    Copy-Item -LiteralPath $source3 -Destination $target3

    $manifest = [pscustomobject][ordered]@{
        SchemaVersion  = 1
        ToolVersion    = 'test'
        InstallationId = $installId
        GameRoot       = [IO.Path]::GetFullPath($gameRoot).TrimEnd('\')
        StoreRoot      = [IO.Path]::GetFullPath($storeRoot).TrimEnd('\')
        CreatedUtc     = [DateTime]::UtcNow.ToString('o')
        UpdatedUtc     = [DateTime]::UtcNow.ToString('o')
        Entries        = @(
            [pscustomobject]@{ SourcePath=$source1; TargetPath=$target1; Bytes=1; Sha256='0'; Status='Routed'; PlanLabel='test'; UpdatedUtc=[DateTime]::UtcNow.ToString('o') },
            [pscustomobject]@{ SourcePath=$source2; TargetPath=$target2; Bytes=(Get-Item $source2).Length; Sha256='0'; Status='Routed'; PlanLabel='test'; UpdatedUtc=[DateTime]::UtcNow.ToString('o') },
            [pscustomobject]@{ SourcePath=$source3; TargetPath=$target3; Bytes=(Get-Item $source3).Length; Sha256='0'; Status='Routed'; PlanLabel='test'; UpdatedUtc=[DateTime]::UtcNow.ToString('o') }
        )
    }
    $manifestPath = Join-Path $metadataRoot 'manifest.json'
    $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $router -Action Audit -PlanLabel test -GameRoot $gameRoot -StoreRoot $storeRoot
    if ($LASTEXITCODE -ne 0) { throw '生命周期检查失败。' }

    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $router -Action Reconcile -PlanLabel test -GameRoot $gameRoot -StoreRoot $storeRoot
    if ($LASTEXITCODE -ne 0) { throw '生命周期协调预演失败。' }
    if (-not (Test-Path -LiteralPath $target3 -PathType Leaf)) { throw '预演意外删除了 E 盘副本。' }

    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $router -Action Reconcile -PlanLabel test -Execute -GameRoot $gameRoot -StoreRoot $storeRoot
    if ($LASTEXITCODE -ne 0) { throw '生命周期协调执行失败。' }
    if (Test-Path -LiteralPath $target3) { throw '内容完全相同的 E 盘重复副本没有被清理。' }
    if (-not (Test-Path -LiteralPath $source3 -PathType Leaf)) { throw 'D 盘官方文件被错误删除。' }

    $result = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $states = @{}
    foreach ($entry in $result.Entries) { $states[[IO.Path]::GetFileName($entry.SourcePath)] = [string]$entry.Status }
    if ($states['Patch1.mpk'] -ne 'Removed') { throw '两端缺失条目未标记为 Removed。' }
    if ($states['Patch2.mpk'] -ne 'Restored') { throw 'D 盘普通文件条目未标记为 Restored。' }
    if ($states['Patch3.mpk'] -ne 'Restored') { throw '重复副本条目未标记为 Restored。' }
    Write-Host '映射环境检查与保守协调测试通过。' -ForegroundColor Green
}
finally {
    if (Test-Path -LiteralPath $sourceRoot) { Remove-Item -LiteralPath $sourceRoot -Recurse -Force }
    if (Test-Path -LiteralPath $targetRoot) { Remove-Item -LiteralPath $targetRoot -Recurse -Force }
}
