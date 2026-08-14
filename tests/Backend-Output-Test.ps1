[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$GameRoot,
    [Parameter(Mandatory = $true)][string]$StoreRoot
)

$ErrorActionPreference = 'Stop'
$router = Join-Path (Split-Path $PSScriptRoot -Parent) 'router.ps1'
$quote = { param([string]$Value) '"' + $Value.Replace('"', '\"') + '"' }
$psi = New-Object Diagnostics.ProcessStartInfo
$psi.FileName = 'powershell.exe'
$psi.Arguments = @(
    '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass',
    '-File', (& $quote $router), '-Action', 'Audit',
    '-GameRoot', (& $quote $GameRoot), '-StoreRoot', (& $quote $StoreRoot)
) -join ' '
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true

$process = New-Object Diagnostics.Process
$process.StartInfo = $psi
if (-not $process.Start()) { throw 'Could not start backend output test.' }
$outputTask = $process.StandardOutput.ReadToEndAsync()
$errorTask = $process.StandardError.ReadToEndAsync()
if (-not $process.WaitForExit(30000)) {
    $process.Kill()
    throw 'Asynchronous output process did not exit within 30 seconds.'
}
$process.WaitForExit()
$output = $outputTask.Result
$errorOutput = $errorTask.Result
$exitCode = $process.ExitCode
$process.Dispose()
if ($exitCode -ne 0) { throw "Audit backend returned exit code $exitCode. Error: $errorOutput" }
$lineCount = @($output -split "`r?`n").Count
if ($lineCount -lt 30) { throw "Expected a multi-line audit stream; received only $lineCount lines." }
Write-Host "Asynchronous backend output test passed with $lineCount lines." -ForegroundColor Green
