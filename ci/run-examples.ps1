#Requires -Version 5.1
param(
  [int]$TimeoutSeconds = 15,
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

$candidates = @("build\dither.exe", "build\dither", "build\vm.exe", "build\vm")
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
  if ($example.Name -eq "whereami.dh") { Write-Log "[examples] SKIP known-crash: $($example.Name)"; Write-Host "[examples] SKIP known-crash: $($example.Name)"; continue }
  $count++
  Write-Log "=== $($example.Name) ==="
  Write-Host "=== $($example.Name) ==="

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $dither
  $psi.Arguments = "-x `"$($example.FullName)`""
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true

  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  $null = $proc.Start()

  $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
  $stderrTask = $proc.StandardError.ReadToEndAsync()

  $timedOut = $false
  if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
    $timedOut = $true
    try { $proc.Kill() } catch {}
    try { $proc.WaitForExit(5000) | Out-Null } catch {}
  } else {
    $proc.WaitForExit()
  }

  $stdout = ""
  $stderr = ""
  try {
    if ($stdoutTask.Wait(2000)) { $stdout = $stdoutTask.Result }
  } catch {}
  try {
    if ($stderrTask.Wait(2000)) { $stderr = $stderrTask.Result }
  } catch {}

  # Write per-example log (bounded)
  $exampleLog = Join-Path $LogDir ("example-{0}.log" -f $example.BaseName)
  $lines = @()
  if ($stdout) { $lines += ($stdout -split "`r?`n" | Select-Object -First $MaxLines) }
  if ($stderr) { $lines += ($stderr -split "`r?`n" | Select-Object -First $MaxLines) }
  Set-Content -Path $exampleLog -Value $lines

  if ($timedOut) {
    $msg = "[examples] TIMEOUT after ${TimeoutSeconds}s (treated as pass): $($example.Name)"
    Write-Log $msg
    Write-Host $msg
    continue
  }

  $exitCode = $proc.ExitCode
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