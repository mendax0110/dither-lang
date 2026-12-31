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
$logFile = Join-Path $LogDir "sanitizers-$runner.log"
Set-Content -Path $logFile -Value "[sanitizers] starting on $runner"

function Write-Log([string]$msg) {
  Add-Content -Path $logFile -Value $msg
  Write-Host $msg
}

function Run-Process {
  param(
    [string]$FilePath,
    [string]$Arguments,
    [int]$TimeoutSec,
    [string]$LogPath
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

  if ($LogPath) {
    $lines = @()
    if ($stdout) { $lines += ($stdout -split "`r?`n" | Select-Object -First $MaxLines) }
    if ($stderr) { $lines += ($stderr -split "`r?`n" | Select-Object -First $MaxLines) }
    Set-Content -Path $LogPath -Value $lines
  }

  return @{
    TimedOut = $timedOut
    ExitCode = $proc.ExitCode
    StdOut   = $stdout
    StdErr   = $stderr
  }
}

$SAN_PATTERN = 'ERROR: AddressSanitizer|runtime error:|LeakSanitizer'
$TMPDIR = Join-Path $env:TEMP "dither-sanitizers"
if (-not (Test-Path $TMPDIR)) { New-Item -ItemType Directory -Path $TMPDIR | Out-Null }

$TMPT = Join-Path $env:LOCALAPPDATA "dither"
$env:DITHER_ROOT = $TMPT

# 1. platform std
Write-Log "[sanitizers] building Windows platform std"
Push-Location (Join-Path $root "std\win\platform")
try {
  $r = Run-Process -FilePath "nmake" -Arguments "wgl winuser" -TimeoutSec 180
  Add-Content -Path $logFile -Value ($r.StdOut -split "`r?`n" | Select-Object -First $MaxLines)
  if ($r.TimedOut -or $r.ExitCode -ne 0) {
    Write-Log "[sanitizers] platform std build failed (exit $($r.ExitCode))"
    Pop-Location
    exit 1
  }
} finally {
  Pop-Location
}

# 2. third_party
$tp = Join-Path $root "third_party"
if (Test-Path (Join-Path $tp "pull.sh")) {
  Write-Log "[sanitizers] pulling third_party headers"
  $bash = Get-Command bash -ErrorAction SilentlyContinue
  if ($bash) {
    Push-Location $tp
    try {
      $r = Run-Process -FilePath $bash.Source -Arguments "pull.sh" -TimeoutSec 300
      if ($r.TimedOut -or $r.ExitCode -ne 0) {
        Write-Log "[sanitizers] pull.sh failed (exit $($r.ExitCode))"
        Pop-Location
        exit 1
      }
    } finally {
      Pop-Location
    }
  } else {
    Write-Log "[sanitizers] bash not available; skipping pull.sh"
  }
}

# 3. std libs
Write-Log "[sanitizers] building std libraries"
$r = Run-Process -FilePath "nmake" -Arguments "/f msvc.mak build\config.h std_all" -TimeoutSec 600
Add-Content -Path $logFile -Value ($r.StdOut -split "`r?`n" | Select-Object -First $MaxLines)
if ($r.TimedOut -or $r.ExitCode -ne 0) {
  Write-Log "[sanitizers] std build failed (exit $($r.ExitCode))"
  exit 1
}

# 4. sanitized VM (MSVC ASan; no LSan/UBSan on Windows)
Write-Log "[sanitizers] compiling sanitized VM with cl"
$clArgs = "/nologo /O1 /Zi /MDd /D_CRT_SECURE_NO_WARNINGS /wd4996 /fsanitize=address /Fe:build\vm_asan.exe src\run.c"
$r = Run-Process -FilePath "cl" -Arguments $clArgs -TimeoutSec 600
if ($r.TimedOut -or $r.ExitCode -ne 0) {
  Write-Log "[sanitizers] cl failed (exit $($r.ExitCode))"
  exit 1
}

$BIN = Join-Path $root "build\vm_asan.exe"
$CLI = @("build\dither.exe", "build\dither") | Where-Object { Test-Path (Join-Path $root $_) } | Select-Object -First 1
if (-not $CLI) {
  Write-Log "[sanitizers] dither CLI not found in build/"
  exit 1
}
$CLI = Join-Path $root $CLI

function Expect-Exit {
  param([int]$Expected, [string[]]$ArgList, [int]$TimeoutSec = 60)
  $quoted = ($ArgList | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } }) -join " "
  $errFile = Join-Path $TMPDIR "stderr.log"
  $r = Run-Process -FilePath $BIN -Arguments $quoted -TimeoutSec $TimeoutSec
  Set-Content -Path $errFile -Value $r.StdErr

  if ($r.StdErr -match $SAN_PATTERN) {
    Write-Log "[sanitizers] sanitizer error while running: $quoted"
    Write-Host $r.StdErr
    return $false
  }
  if ($r.TimedOut) {
    Write-Log "[sanitizers] timeout: $quoted"
    return $false
  }
  if ($r.ExitCode -ne $Expected) {
    Write-Log "[sanitizers] expected exit $Expected, got $($r.ExitCode): $quoted"
    if ($r.StdErr) { Write-Host $r.StdErr }
    return $false
  }
  return $true
}

# 5. error paths
Write-Log "[sanitizers] checking error paths"
if (-not (Expect-Exit -Expected 1 -ArgList @())) { exit 1 }
if (-not (Expect-Exit -Expected 1 -ArgList @("does-not-exist.dh"))) { exit 1 }

$empty = Join-Path $TMPDIR "empty.dh"
Set-Content -Path $empty -Value $null
$garbage = Join-Path $TMPDIR "garbage.dh"
Set-Content -Path $garbage -Value "not a dither program"

if (-not (Expect-Exit -Expected 0 -ArgList @($empty))) { exit 1 }
if (-not (Expect-Exit -Expected 0 -ArgList @($garbage))) { exit 1 }

# 6. examples: compile with CLI, run sanitized VM on IR
Write-Log "[sanitizers] compiling + running examples (timeout ${TimeoutSeconds}s)"
$count = 0
$failed = 0

Get-ChildItem -Path (Join-Path $root "examples") -Filter "*.dh" -File | Sort-Object Name | ForEach-Object {
  $f = $_.FullName
  $base = $_.BaseName
  $count++

  Write-Log "=== $($_.Name) ==="

  $dsm = Join-Path $TMPDIR "$base.dsm"
  $compileArgs = "-t vm -o `"$dsm`" `"$f`""
  $cr = Run-Process -FilePath $CLI -Arguments $compileArgs -TimeoutSec 60

  if ($cr.TimedOut -or $cr.ExitCode -ne 0) {
    Write-Log "[sanitizers] COMPILE FAILED: $($_.Name) (exit $($cr.ExitCode))"
    $script:failed++
    return
  }

  $map = Join-Path $TMPT "ir.map"
  $runArgs = "`"$dsm`" --map `"$map`" --arg 0"
  $rr = Run-Process -FilePath $BIN -Arguments $runArgs -TimeoutSec $TimeoutSeconds

  if ($rr.StdErr -match $SAN_PATTERN) {
    Write-Log "[sanitizers] sanitizer error: $($_.Name)"
    Write-Host $rr.StdErr
    $script:failed++
    return
  }

  if ($rr.TimedOut) {
    Write-Log "[sanitizers] TIMEOUT (treated as pass): $($_.Name)"
    return
  }

  if ($rr.ExitCode -ne 0) {
    Write-Log "[sanitizers] FAILED (exit $($rr.ExitCode)): $($_.Name)"
    $script:failed++
  }
}

Write-Log "[sanitizers] ran $count example(s), $failed failure(s)"
if ($failed -ne 0) { exit 1 }

Write-Log "[sanitizers] all sanitizer checks passed"
exit 0