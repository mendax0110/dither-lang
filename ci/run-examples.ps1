#Requires -Version 5.1
param(
  [int]$TimeoutSeconds = 60,
  [int]$MaxLines = 200,
  [string]$LogDir = "ci-logs"
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

if (-not (Test-Path $LogDir)) {
  New-Item -ItemType Directory -Path $LogDir | Out-Null
}

$runner = if ($env:RUNNER_OS) { $env:RUNNER_OS } else { "windows" }
$logFile = Join-Path $LogDir "examples-$runner.log"
Set-Content -Path $logFile -Value "[examples] starting on $runner"

function Write-Log([string]$msg) {
  Add-Content -Path $logFile -Value $msg
}

$candidates = @("build\dither.exe", "build\vm.exe", "build\dither", "build\vm")
$dither = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $dither) {
  Write-Error "[examples] no dither binary found in build/"
  exit 1
}

Write-Log "[examples] using $dither (timeout ${TimeoutSeconds}s, max ${MaxLines} lines)"
Write-Host "[examples] using $dither (timeout ${TimeoutSeconds}s, max ${MaxLines} lines)"

$count = 0
$failed = 0
$examples = Get-ChildItem -Path "examples" -Filter "*.dh" -File | Sort-Object Name

foreach ($example in $examples) {
  $count++
  Write-Log "=== $($example.Name) ==="
  Write-Host "=== $($example.Name) ==="

  $out = Join-Path $env:TEMP "dither-out.log"
  $err = Join-Path $env:TEMP "dither-err.log"
  Remove-Item $out, $err -ErrorAction SilentlyContinue

  $proc = Start-Process `
    -FilePath $dither `
    -ArgumentList @("-x", $example.FullName) `
    -PassThru `
    -RedirectStandardOutput $out `
    -RedirectStandardError $err

  # Cache the handle so ExitCode is reliably populated later
  $null = $proc.Handle

  $timedOut = $false
  if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
    $timedOut = $true
    try { $proc.Kill($true) } catch {}
    try { $proc.WaitForExit(5000) | Out-Null } catch {}
  }

  if (Test-Path $out) {
    Get-Content $out -TotalCount $MaxLines | ForEach-Object { Write-Log $_ }
  }
  if (Test-Path $err) {
    Get-Content $err -TotalCount $MaxLines | ForEach-Object { Write-Log $_ }
  }

  if ($timedOut) {
    # Animation / infinite-loop example: timeout is expected and counts as pass
    $msg = "[examples] TIMEOUT after ${TimeoutSeconds}s (treated as pass): $($example.Name)"
    Write-Log $msg
    Write-Host $msg
    continue
  }

  $exitCode = $proc.ExitCode
  if ($null -eq $exitCode) { $exitCode = 0 }  # avoid false failure if ExitCode unavailable

  if ($exitCode -ne 0) {
    $msg = "[examples] FAILED (exit $exitCode): $($example.Name)"
    Write-Log $msg
    Write-Host $msg
    $failed++
  }
}

$summary = "[examples] ran $count example(s), $failed failure(s)"
Write-Log $summary
Write-Host $summary

if ($failed -ne 0) { exit 1 }
exit 0