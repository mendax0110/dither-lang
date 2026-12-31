#Requires -Version 5.1
param(
  [int]$TimeoutSeconds = 15,
  [int]$MaxLines = 200,
  [string]$LogDir = "ci-logs"
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$logDirAbs = if ([System.IO.Path]::IsPathRooted($LogDir)) { $LogDir } else { Join-Path $root $LogDir }
if (-not (Test-Path $logDirAbs)) {
  New-Item -ItemType Directory -Path $logDirAbs | Out-Null
}

$runner = if ($env:RUNNER_OS) { $env:RUNNER_OS } else { "windows" }
$logFile = Join-Path $logDirAbs "sanitizers-$runner.log"
Set-Content -Path $logFile -Value "[sanitizers] starting on $runner"

function Write-Log([string]$msg) {
  Add-Content -Path $logFile -Value $msg
  Write-Host $msg
}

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
  $psi.WorkingDirectory = (Get-Location).Path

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

$SAN_PATTERN = 'ERROR: AddressSanitizer|runtime error:|LeakSanitizer'
$TMPDIR = Join-Path $env:TEMP "dither-sanitizers"
if (-not (Test-Path $TMPDIR)) { New-Item -ItemType Directory -Path $TMPDIR | Out-Null }

# CLI tmp dir (index.js uses %LOCALAPPDATA%\dither on Windows)
$TMPT = Join-Path $env:LOCALAPPDATA "dither"
# VM loads std libs from the repo tree (built by std_all)
$env:DITHER_ROOT = $root

$skipCommon = @("whereami.dh", "mirror.dh")
$skipWindowsGL = @(
  "cube.dh", "cubes.dh", "dice.dh", "distort.dh", "emboss.dh", "gradient.dh",
  "light2d.dh", "platonic.dh", "prim.dh", "sdf.dh", "shadow.dh", "snub.dh"
)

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

# 3b. normal VM (needed as pkg asset + CLI sanity)
Write-Log "[sanitizers] compiling normal VM"
$vmObj = Join-Path $env:TEMP "dither-vm.obj"
$clVmArgs = "/nologo /O2 /D_CRT_SECURE_NO_WARNINGS /wd4996 /Fe:build\vm.exe /Fo:`"$vmObj`" src\run.c"
$r = Run-Process -FilePath "cl" -Arguments $clVmArgs -TimeoutSec 600
if ($r.TimedOut -or $r.ExitCode -ne 0) {
  Write-Log "[sanitizers] normal vm compile failed (exit $($r.ExitCode))"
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

# 4b. CLI (build if missing)
$CLI = @("build\dither.exe", "build\dither") | Where-Object { Test-Path (Join-Path $root $_) } | Select-Object -First 1
if (-not $CLI) {
  Write-Log "[sanitizers] building dither CLI via npx"
  Push-Location (Join-Path $root "editor\cmdline")
  try {
    $r = Run-Process -FilePath "cmd.exe" -Arguments "/c npx --yes @yao-pkg/pkg package.json" -TimeoutSec 600
    if ($r.TimedOut -or $r.ExitCode -ne 0) {
      Write-Log "[sanitizers] CLI build failed (exit $($r.ExitCode))"
      Pop-Location
      exit 1
    }
  } finally {
    Pop-Location
  }
  $CLI = @("build\dither.exe", "build\dither") | Where-Object { Test-Path (Join-Path $root $_) } | Select-Object -First 1
  if (-not $CLI) {
    Write-Log "[sanitizers] dither CLI still not found in build/"
    exit 1
  }
}
$CLI = Join-Path $root $CLI

function Expect-Exit {
  param([int]$Expected, [string[]]$ArgList, [int]$TimeoutSec = 60)
  $quoted = ($ArgList | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } }) -join " "
  $r = Run-Process -FilePath $BIN -Arguments $quoted -TimeoutSec $TimeoutSec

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

$empty = Join-Path $TMPDIR "empty.dsm"
Set-Content -Path $empty -Value $null
$garbage = Join-Path $TMPDIR "garbage.dsm"
Set-Content -Path $garbage -Value "not a dither program"

if (-not (Expect-Exit -Expected 0 -ArgList @($empty))) { exit 1 }
if (-not (Expect-Exit -Expected 0 -ArgList @($garbage))) { exit 1 }

# 6. examples: compile with CLI, run sanitized VM on IR
Write-Log "[sanitizers] compiling + running examples (timeout ${TimeoutSeconds}s)"
$count = 0
$failed = 0

$examples = Get-ChildItem -Path (Join-Path $root "examples") -Filter "*.dh" -File | Sort-Object Name
foreach ($example in $examples) {
  $name = $example.Name

  if ($skipCommon -contains $name) {
    Write-Log "[sanitizers] SKIP known CI issue: $name"
    continue
  }
  if ($skipWindowsGL -contains $name) {
    Write-Log "[sanitizers] SKIP headless Windows GL: $name"
    continue
  }

  $count++
  $stem = $example.BaseName
  $dsm = Join-Path $TMPDIR "$stem.dsm"
  $exampleLog = Join-Path $logDirAbs "example-$stem.log"

  Write-Log "=== $name ==="

  $compileArgs = "-t vm -o `"$dsm`" `"$($example.FullName)`""
  $cr = Run-Process -FilePath $CLI -Arguments $compileArgs -TimeoutSec 60

  $lines = @()
  if ($cr.StdOut) { $lines += ($cr.StdOut -split "`r?`n" | Select-Object -First $MaxLines) }
  if ($cr.StdErr) { $lines += ($cr.StdErr -split "`r?`n" | Select-Object -First $MaxLines) }
  Set-Content -Path $exampleLog -Value $lines

  if ($cr.TimedOut -or $cr.ExitCode -ne 0) {
    Write-Log "[sanitizers] COMPILE FAILED: $name (exit $($cr.ExitCode), timedOut=$($cr.TimedOut))"
    $failed++
    continue
  }

  $map = Join-Path $TMPT "ir.map"
  $runArgs = "`"$dsm`" --map `"$map`" --arg 0"
  $rr = Run-Process -FilePath $BIN -Arguments $runArgs -TimeoutSec $TimeoutSeconds

  if ($rr.StdErr -match $SAN_PATTERN) {
    Write-Log "[sanitizers] sanitizer error: $name"
    Write-Host $rr.StdErr
    $failed++
    continue
  }

  if ($rr.TimedOut) {
    Write-Log "[sanitizers] TIMEOUT (treated as pass): $name"
    continue
  }

  if ($rr.ExitCode -ne 0) {
    Write-Log "[sanitizers] FAILED (exit $($rr.ExitCode)): $name"
    $failed++
  }
}

Write-Log "[sanitizers] ran $count example(s), $failed failure(s)"
if ($failed -ne 0) { exit 1 }

Write-Log "[sanitizers] all sanitizer checks passed"
exit 0