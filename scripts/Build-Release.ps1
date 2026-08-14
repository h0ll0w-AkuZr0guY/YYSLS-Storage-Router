[CmdletBinding()]
param(
    [string]$Version = '0.5.0',
    [string]$OutputDirectory = ''
)

$ErrorActionPreference = 'Stop'
$projectRoot = [IO.Path]::GetFullPath((Split-Path $PSScriptRoot -Parent)).TrimEnd('\')
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path $projectRoot '.local\release'
}
$outputRoot = [IO.Path]::GetFullPath($OutputDirectory).TrimEnd('\')
$packageName = "YYSLS-Storage-Router-v$Version"
$stageRoot = Join-Path $outputRoot $packageName
$zipPath = Join-Path $outputRoot "$packageName.zip"
$checksumPath = Join-Path $outputRoot 'SHA256SUMS.txt'

if (-not $stageRoot.StartsWith($outputRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Unsafe staging path.'
}
if (-not (Test-Path -LiteralPath $outputRoot -PathType Container)) {
    New-Item -ItemType Directory -Path $outputRoot -Force | Out-Null
}
if (Test-Path -LiteralPath $stageRoot) { Remove-Item -LiteralPath $stageRoot -Recurse -Force }
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
if (Test-Path -LiteralPath $checksumPath) { Remove-Item -LiteralPath $checksumPath -Force }
New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null

$rootFiles = @(
    'Start-GUI.cmd',
    'Start.cmd',
    'Start-Admin.cmd',
    'gui.ps1',
    'router.ps1',
    'download-probe.ps1',
    'README.md',
    'CHANGELOG.md',
    'LICENSE',
    'CONTRIBUTING.md',
    'SECURITY.md'
)
foreach ($relativePath in $rootFiles) {
    $sourcePath = Join-Path $projectRoot $relativePath
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) { throw "Missing release file: $relativePath" }
    Copy-Item -LiteralPath $sourcePath -Destination (Join-Path $stageRoot $relativePath)
}
Copy-Item -LiteralPath (Join-Path $projectRoot 'docs') -Destination (Join-Path $stageRoot 'docs') -Recurse

$forbidden = @(Get-ChildItem -LiteralPath $stageRoot -File -Recurse -Force | Where-Object {
    $_.Extension -in @('.mpk', '.mpkdb') -or
    $_.Name -in @('manifest.json', 'patch_conf.json')
})
if ($forbidden.Count -gt 0) {
    throw "Forbidden payload detected: $($forbidden[0].FullName)"
}

Compress-Archive -LiteralPath $stageRoot -DestinationPath $zipPath -CompressionLevel Optimal
$hash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText($checksumPath, "$hash  $([IO.Path]::GetFileName($zipPath))`r`n", (New-Object Text.UTF8Encoding($false)))

Write-Host "Package: $zipPath"
Write-Host "SHA256:  $hash"
Write-Host "Checksums: $checksumPath"
