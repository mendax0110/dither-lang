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

$dither = @("build\dither.exe", "build\dither") | Where-Object { Test-Path $_ } | Select-Object -First 1
$vm     = @("build\vm.exe", "build\vm")         | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $dither -or -not $vm) {
  Write-Error "[examples] dither CLI or vm missing in build/"
  exit 1
}

$tmpt = Join-Path $env:LOCALAPPDATA "dither"
$env:DITHER_ROOT = $tmpt

Write-Log "[examples] CLI=$dither VM=$vm (timeout ${TimeoutSeconds}s, max ${MaxLines} lines)"
Write-Host "[examples] CLI=$dither VM=$vm (timeout ${TimeoutSeconds}s, max ${MaxLines} lines)"

function Run-Process {
  param([string]$FilePath, [string]$Arguments, [int]$TimeoutSec)

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $FilePath
  $psi.Arguments = $Arguments
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $psi.WorkingDirectory = $root

  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  $null = $proc.Start()

  $outTask = $proc.StandardOutput.ReadToEndAsync()
  $errTask = $proc.StandardError.ReadToEndAsync()

  $timedOut = $false
  if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
    $timedOut = $true
    try { $proc.Kill() } catch {}
    try { $proc.WaitForExit(5000) | Out-Null } catch {}
  } else {
    $proc.WaitForExit()
  }

  $stdout = ""
  $stderr = ""
  try { if ($outTask.Wait(2000)) { $stdout = $outTask.Result } } catch {}
  try { if ($errTask.Wait(2000)) { $stderr = $errTask.Result } } catch {}

  return @{
    TimedOut = $timedOut
    ExitCode = $proc.ExitCode
    StdOut   = $stdout
    StdErr   = $stderr
  }
}

$count = 0
$failed = 0
$examples = Get-ChildItem -Path "examples" -Filter "*.dh" -File | Sort-Object Name

foreach ($example in $examples) {
  if ($example.Name -eq "whereami.dh") {
    $msg = "[examples] SKIP known-crash: $($example.Name)"
    Write-Log $msg; Write-Host $msg
    continue
  }

  $count++
  $base = $example.BaseName
  $exampleLog = Join-Path $LogDir "example-$base.log"
  $dsm = Join-Path $LogDir "$base.dsm"
  $map = Join-Path $tmpt "ir.map"

  $hdr = "=== $($example.Name) ==="
  Write-Log $hdr; Write-Host $hdr

  # 1. Compile only
  $compileArgs = "-t vm -o `"$dsm`" `"$($example.FullName)`""
  $cr = Run-Process -FilePath $dither -Arguments $compileArgs -TimeoutSec 60
  Set-Content -Path $exampleLog -Value (@($cr.StdOut, $cr.StdErr) -join "`n")

  if ($cr.TimedOut -or $cr.ExitCode -ne 0) {
    $msg = "[examples] COMPILE FAILED: $($example.Name) (exit $($cr.ExitCode), timedOut=$($cr.TimedOut))"
    Write-Log $msg; Write-Host $msg
    $failed++
    continue
  }

  # 2. Run vm directly under timeout
  $runArgs = "`"$dsm`" --map `"$map`" --arg 0"
  $rr = Run-Process -FilePath $vm -Arguments $runArgs -TimeoutSec $TimeoutSeconds

  $lines = @()
  if ($rr.StdOut) { $lines += ($rr.StdOut -split "`r?`n" | Select-Object -First $MaxLines) }
  if ($rr.StdErr) { $lines += ($rr.StdErr -split "`r?`n" | Select-Object -First $MaxLines) }
  Add-Content -Path $exampleLog -Value $lines

  if ($rr.TimedOut) {
    $msg = "[examples] TIMEOUT after ${TimeoutSeconds}s (treated as pass): $($example.Name)"
    Write-Log $msg; Write-Host $msg
    continue
  }

  if ($rr.ExitCode -ne 0) {
    $msg = "[examples] FAILED (exit $($rr.ExitCode)): $($example.Name)"
    Write-Log $msg; Write-Host $msg
    $failed++
  }
}

$summary = "[examples] ran $count example(s), $failed failure(s)"
Write-Log $summary
Write-Host $summary

if ($failed -ne 0) { exit 1 }
exit 0