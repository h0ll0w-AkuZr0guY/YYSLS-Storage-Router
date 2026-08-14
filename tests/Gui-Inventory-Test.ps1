[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$GameRoot,
    [Parameter(Mandatory = $true)][string]$StoreRoot
)

$ErrorActionPreference = 'Stop'
$gui = Join-Path (Split-Path $PSScriptRoot -Parent) 'gui.ps1'
$json = & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $gui `
    -HeadlessInventory -GameRoot $GameRoot -StoreRoot $StoreRoot | Out-String
if ($LASTEXITCODE -ne 0) { throw 'GUI 清单读取进程失败。' }

$parsedInventory = $json | ConvertFrom-Json
$inventory = @()
foreach ($item in $parsedInventory) { $inventory += $item }
if ($inventory.Count -lt 1) { throw 'GUI 没有识别出任何官方逻辑包。' }

$keys = @($inventory | ForEach-Object { [string]$_.Key })
if (($keys | Select-Object -Unique).Count -ne $keys.Count) {
    throw 'GUI 清单包含重复的逻辑包标识。'
}
foreach ($package in $inventory) {
    if ([string]::IsNullOrWhiteSpace([string]$package.Name)) { throw "包 $($package.Key) 缺少显示名称。" }
    if ([long]($package.SizeBytes) -lt 0) { throw "包 $($package.Key) 的大小无效。" }
    if ([long]($package.MappedBytes) -lt 0) { throw "包 $($package.Key) 的映射大小无效。" }
    if ([long]($package.MappedBytes) -gt 0) {
        if ([string]$package.StorageAction -ne '释放 E') { throw "包 $($package.Key) 缺少直接释放扩展盘入口。" }
        if ([string]$package.MappingText -notmatch '共享容器') { throw "包 $($package.Key) 没有明确共享容器语义。" }
    }
}

$installedCount = @($inventory | Where-Object Installed).Count
$mappedCount = @($inventory | Where-Object { [long]($_.MappedBytes) -gt 0 }).Count
Write-Host "GUI 清单测试通过：$($inventory.Count) 个逻辑包，$installedCount 个已下载，$mappedCount 个已有映射。" -ForegroundColor Green
