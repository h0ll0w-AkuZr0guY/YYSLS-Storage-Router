[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$SourceVolumeRoot,
    [Parameter(Mandatory = $true)][string]$TargetVolumeRoot
)

$ErrorActionPreference = 'Stop'
$testId = [guid]::NewGuid().ToString('N')
$gameRoot = Join-Path $SourceVolumeRoot "yysls-router-current-size-$testId"
$patchRoot = Join-Path $gameRoot 'yysls_medium\LocalData\Patch'
$storeRoot = Join-Path $TargetVolumeRoot "yysls-router-current-size-$testId"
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
    $installId = Get-TestInstallationId $gameRoot
    $installStore = Join-Path $storeRoot "install-$installId"
    $payloadRoot = Join-Path $installStore 'Patch'
    $metadataRoot = Join-Path $installStore '.yysls-router'
    New-Item -ItemType Directory -Path $payloadRoot -Force | Out-Null
    New-Item -ItemType Directory -Path $metadataRoot -Force | Out-Null

    $sourcePath = Join-Path $patchRoot 'Patch1.mpk'
    $targetPath = Join-Path $payloadRoot 'Patch1.mpk'
    $payload = New-Object byte[] 8192
    [IO.File]::WriteAllBytes($targetPath, $payload)
    $manifest = [pscustomobject][ordered]@{
        SchemaVersion = 1
        ToolVersion = 'test'
        InstallationId = $installId
        GameRoot = [IO.Path]::GetFullPath($gameRoot).TrimEnd('\')
        StoreRoot = [IO.Path]::GetFullPath($storeRoot).TrimEnd('\')
        CreatedUtc = [DateTime]::UtcNow.ToString('o')
        UpdatedUtc = [DateTime]::UtcNow.ToString('o')
        Entries = @([pscustomobject]@{
            SourcePath = $sourcePath
            TargetPath = $targetPath
            Bytes = 1
            Sha256 = 'stale-baseline'
            Status = 'Routed'
            PlanLabel = 'test'
            UpdatedUtc = [DateTime]::UtcNow.ToString('o')
        })
    }
    $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $metadataRoot 'manifest.json') -Encoding UTF8

    $output = & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $router `
        -Action ReleaseMapping -PlanLabel test -GameRoot $gameRoot -StoreRoot $storeRoot | Out-String
    if ($LASTEXITCODE -ne 0) { throw 'ReleaseMapping dry run failed.' }
    if ($output -notmatch '8.00 KiB') { throw "Release plan used stale manifest bytes: $output" }
    if (-not (Test-Path -LiteralPath $targetPath -PathType Leaf)) { throw 'Release dry run unexpectedly removed the target file.' }
    Write-Host 'Current target size and ReleaseMapping dry-run test passed.' -ForegroundColor Green
}
finally {
    if (Test-Path -LiteralPath $gameRoot) { Remove-Item -LiteralPath $gameRoot -Recurse -Force }
    if (Test-Path -LiteralPath $storeRoot) { Remove-Item -LiteralPath $storeRoot -Recurse -Force }
}
