[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$SourceVolumeRoot,
    [Parameter(Mandatory = $true)][string]$TargetVolumeRoot
)

$ErrorActionPreference = 'Stop'
$testId = [guid]::NewGuid().ToString('N')
$sourceRoot = Join-Path $SourceVolumeRoot "yysls-router-smoke-$testId"
$targetRoot = Join-Path $TargetVolumeRoot "yysls-router-smoke-$testId"
$gameRoot = Join-Path $sourceRoot 'game'
$patchRoot = Join-Path (Join-Path (Join-Path $gameRoot 'yysls_medium') 'LocalData') 'Patch'
$storeRoot = Join-Path $targetRoot 'store'
$router = Join-Path (Split-Path $PSScriptRoot -Parent) 'router.ps1'

try {
    New-Item -ItemType Directory -Path $patchRoot -Force | Out-Null
    New-Item -ItemType Directory -Path $storeRoot -Force | Out-Null

    $linkProbeTarget = Join-Path $patchRoot '.link-probe-target'
    $linkProbePath = Join-Path $patchRoot '.link-probe'
    [IO.File]::WriteAllText($linkProbeTarget, 'probe')
    try {
        New-Item -ItemType SymbolicLink -Path $linkProbePath -Target $linkProbeTarget -ErrorAction Stop | Out-Null
    }
    catch {
        Write-Warning '跳过迁移烟雾测试：当前进程没有创建文件符号链接的权限。请以管理员身份运行测试，或开启 Windows 开发者模式。'
        return
    }
    finally {
        if (Test-Path -LiteralPath $linkProbePath) { [IO.File]::Delete($linkProbePath) }
        Remove-Item -LiteralPath $linkProbeTarget -Force -ErrorAction SilentlyContinue
    }

    # Runtime fixtures deliberately exceed the candidate threshold.
    $fixture = Join-Path $patchRoot 'Patch1.mpk'
    $stream = [IO.File]::Open($fixture, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $stream.SetLength(65MB)
        $stream.Position = 0
        $bytes = [Text.Encoding]::UTF8.GetBytes('YYSLS-Storage-Router smoke test')
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
    }
    finally {
        $stream.Dispose()
    }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $router -Action Migrate -MoveBytes 1 -Execute -AcceptCompatibilityRisk -GameRoot $gameRoot -StoreRoot $storeRoot
    if ($LASTEXITCODE -ne 0) { throw '迁移烟雾测试失败。' }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $router -Action Verify -GameRoot $gameRoot -StoreRoot $storeRoot
    if ($LASTEXITCODE -ne 0) { throw '校验烟雾测试失败。' }

    $newStoreRoot = Join-Path $targetRoot 'store-new'
    New-Item -ItemType Directory -Path $newStoreRoot -Force | Out-Null
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $router -Action RelocateStore -Execute `
        -GameRoot $gameRoot -StoreRoot $storeRoot -NewStoreRoot $newStoreRoot
    if ($LASTEXITCODE -ne 0) { throw '扩展存储目录切换烟雾测试失败。' }
    $storeRoot = $newStoreRoot

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $router -Action Verify -GameRoot $gameRoot -StoreRoot $storeRoot
    if ($LASTEXITCODE -ne 0) { throw '切换扩展存储目录后的校验失败。' }

    # Simulate a legitimate official patcher append through the routed source path.
    $updateStream = [IO.File]::Open($fixture, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $updateBytes = [Text.Encoding]::UTF8.GetBytes('official update simulation')
        $updateStream.Write($updateBytes, 0, $updateBytes.Length)
        $updateStream.Flush()
    }
    finally {
        $updateStream.Dispose()
    }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $router -Action Verify -GameRoot $gameRoot -StoreRoot $storeRoot *> $null
    if ($LASTEXITCODE -eq 0) { throw '旧基线没有识别出模拟官方更新。' }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $router -Action Verify -Execute -AcceptOfficialUpdates -GameRoot $gameRoot -StoreRoot $storeRoot
    if ($LASTEXITCODE -ne 0) { throw '接受官方更新后的新基线失败。' }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $router -Action Verify -GameRoot $gameRoot -StoreRoot $storeRoot
    if ($LASTEXITCODE -ne 0) { throw '新基线的重复校验失败。' }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $router -Action ReleaseMapping -Execute -GameRoot $gameRoot -StoreRoot $storeRoot
    if ($LASTEXITCODE -ne 0) { throw '释放扩展盘烟雾测试失败。' }

    $attributes = [IO.File]::GetAttributes($fixture)
    if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw '释放扩展盘后测试文件仍是重解析点。'
    }
    Write-Host '跨卷迁移、目录切换、校验、释放扩展盘烟雾测试通过。' -ForegroundColor Green
}
finally {
    if (Test-Path -LiteralPath $sourceRoot) { Remove-Item -LiteralPath $sourceRoot -Recurse -Force }
    if (Test-Path -LiteralPath $targetRoot) { Remove-Item -LiteralPath $targetRoot -Recurse -Force }
}
