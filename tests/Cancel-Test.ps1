[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$GameRoot,
    [Parameter(Mandatory = $true)][string]$StoreRoot
)

$ErrorActionPreference = 'Stop'
$router = Join-Path (Split-Path $PSScriptRoot -Parent) 'router.ps1'
$signalDirectory = Join-Path (Split-Path $PSScriptRoot -Parent) '.local\cancel-tests'
if (-not (Test-Path -LiteralPath $signalDirectory -PathType Container)) {
    [void](New-Item -ItemType Directory -Path $signalDirectory -Force)
}
$signalPath = Join-Path $signalDirectory (([guid]::NewGuid().ToString('N')) + '.signal')

try {
    [IO.File]::WriteAllText($signalPath, 'cancel-before-start')
    $output = & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $router `
        -Action Verify -PlanLabel pvp -GameRoot $GameRoot -StoreRoot $StoreRoot `
        -CancelFile $signalPath 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 2) { throw "Cancellation should return exit code 2; actual: $exitCode. Output: $output" }
    Write-Host 'Cancellation signal test passed before resource reads.' -ForegroundColor Green

    Remove-Item -LiteralPath $signalPath -Force
    $quote = { param([string]$Value) '"' + $Value.Replace('"', '\"') + '"' }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = @(
        '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', (& $quote $router),
        '-Action', 'Verify', '-PlanLabel', 'pvp',
        '-GameRoot', (& $quote $GameRoot),
        '-StoreRoot', (& $quote $StoreRoot),
        '-CancelFile', (& $quote $signalPath)
    ) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $psi
    if (-not $process.Start()) { throw 'Could not start mid-operation cancellation test.' }
    Start-Sleep -Milliseconds 750
    [IO.File]::WriteAllText($signalPath, 'cancel-during-hash')
    if (-not $process.WaitForExit(30000)) {
        $process.Kill()
        throw 'Router did not stop within 30 seconds after a cancellation signal.'
    }
    if ($process.ExitCode -ne 2) { throw "Mid-operation cancellation should return exit code 2; actual: $($process.ExitCode)." }
    $process.Dispose()
    Write-Host 'Cancellation signal test passed during SHA-256 reads.' -ForegroundColor Green
}
finally {
    Remove-Item -LiteralPath $signalPath -Force -ErrorAction SilentlyContinue
}
