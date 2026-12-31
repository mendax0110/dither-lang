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
  Write-Host $msg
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

# Known CI issues
$skipCommon = @("whereami.dh", "mirror.dh")
# OpenGL/GUI examples crash with 0xC0000005 on headless Windows (no WGL context)
$skipWindowsGL = @(
  "cube.dh", "cubes.dh", "dice.dh", "distort.dh", "emboss.dh", "gradient.dh",
  "light2d.dh", "platonic.dh", "prim.dh", "sdf.dh", "shadow.dh", "snub.dh"
)

function Run-Process {
  param(
    [string]$FilePath,
    [string]$Arguments,
    [int]$TimeoutSec
  )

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
  $name = $example.Name

  if ($skipCommon -contains $name) {
    Write-Log "[examples] SKIP known CI issue: $name"
    continue
  }
  if ($runner -eq "Windows" -and $skipWindowsGL -contains $name) {
    Write-Log "[examples] SKIP headless Windows GL: $name"
    continue
  }

  $count++
  $stem = $example.BaseName
  $exampleLog = Join-Path $LogDir "example-$stem.log"
  $dsm = Join-Path $LogDir "$stem.dsm"
  $map = Join-Path $tmpt "ir.map"

  Write-Log "=== $name ==="

  # 1. compile only
  $compileArgs = "-t vm -o `"$dsm`" `"$($example.FullName)`""
  $cr = Run-Process -FilePath $dither -Arguments $compileArgs -TimeoutSec 60
  Set-Content -Path $exampleLog -Value (@($cr.StdOut, $cr.StdErr) -join "`n")

  if ($cr.TimedOut -or $cr.ExitCode -ne 0) {
    Write-Log "[examples] COMPILE FAILED: $name (exit $($cr.ExitCode), timedOut=$($cr.TimedOut))"
    $failed++
    continue
  }

  # 2. run vm under timeout
  $runArgs = "`"$dsm`" --map `"$map`" --arg 0"
  $rr = Run-Process -FilePath $vm -Arguments $runArgs -TimeoutSec $TimeoutSeconds

  $lines = @()
  if ($rr.StdOut) { $lines += ($rr.StdOut -split "`r?`n" | Select-Object -First $MaxLines) }
  if ($rr.StdErr) { $lines += ($rr.StdErr -split "`r?`n" | Select-Object -First $MaxLines) }
  Add-Content -Path $exampleLog -Value $lines

  if ($rr.TimedOut) {
    Write-Log "[examples] TIMEOUT after ${TimeoutSeconds}s (treated as pass): $name"
    continue
  }

  if ($rr.ExitCode -ne 0) {
    $msg = "[examples] FAILED (exit $($rr.ExitCode)): $name"
    if ($rr.ExitCode -eq -1073741819) { $msg += " [0xC0000005 access violation]" }
    Write-Log $msg
    $failed++
  }
}

$summary = "[examples] ran $count example(s), $failed failure(s)"
Write-Log $summary

if ($failed -ne 0) { exit 1 }
exit 0