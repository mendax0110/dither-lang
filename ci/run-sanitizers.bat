@echo off
setlocal EnableExtensions EnableDelayedExpansion

for %%I in ("%~dp0..") do set "ROOT=%%~fI"
pushd "%ROOT%"

if not exist "ci-logs" mkdir "ci-logs"
if not defined RUNNER_OS set "RUNNER_OS=windows"
set "LOG=ci-logs\sanitizers-%RUNNER_OS%.log"
set "TMPDIR=%TEMP%\dither-sanitizers"
if not exist "%TMPDIR%" mkdir "%TMPDIR%"
set "ERR=%TMPDIR%\stderr.log"
> "%LOG%" echo [sanitizers] starting on %RUNNER_OS%

call :log "building Windows platform std"
pushd std\win\platform
call nmake wgl winuser >>"%LOG%" 2>&1
if errorlevel 1 goto :fail
popd

call :log "pulling third_party headers"
pushd third_party
if exist pull.sh (
  where bash >nul 2>&1
  if errorlevel 1 (
    call :log "bash not available, skipping pull.sh"
  ) else (
    call bash pull.sh >>"%LOG%" 2>&1
    if errorlevel 1 goto :fail
  )
)
popd

call :log "building std libraries"
call nmake /f msvc.mak build\config.h std_all >>"%LOG%" 2>&1
if errorlevel 1 goto :fail

call :log "compiling sanitized VM"
call cl /nologo /O1 /Zi /MDd /D_CRT_SECURE_NO_WARNINGS /wd4996 /fsanitize=address /Fe:build\vm_asan.exe src\run.c >>"%LOG%" 2>&1
if errorlevel 1 goto :fail

call :log "checking error paths"

build\vm_asan.exe >nul 2>"%ERR%"
set "RC=%ERRORLEVEL%"
call :check %RC% 1
if errorlevel 1 goto :fail

build\vm_asan.exe does-not-exist.dh >nul 2>"%ERR%"
set "RC=%ERRORLEVEL%"
call :check %RC% 1
if errorlevel 1 goto :fail

type nul > "%TMPDIR%\empty.dh"
echo not a dither program> "%TMPDIR%\garbage.dh"

build\vm_asan.exe "%TMPDIR%\empty.dh" >nul 2>"%ERR%"
set "RC=%ERRORLEVEL%"
call :check %RC% 0
if errorlevel 1 goto :fail

build\vm_asan.exe "%TMPDIR%\garbage.dh" >nul 2>"%ERR%"
set "RC=%ERRORLEVEL%"
call :check %RC% 0
if errorlevel 1 goto :fail

call :log "running examples\*.dh"
for %%F in (examples\*.dh) do (
  build\vm_asan.exe "%%F" >nul 2>"%ERR%"
  set "RC=!ERRORLEVEL!"
  call :check !RC! 0
  if errorlevel 1 goto :fail
)

call :log "all sanitizer checks passed"
popd
exit /b 0

:fail
call :log "FAILED"
popd
exit /b 1

:check
set "ACTUAL=%~1"
set "EXPECTED=%~2"
if exist "%ERR%" type "%ERR%" >>"%LOG%"
if exist "%ERR%" (
  findstr /I /C:"ERROR: AddressSanitizer" /C:"runtime error:" /C:"LeakSanitizer" "%ERR%" >nul
  if not errorlevel 1 (
    echo [sanitizers] sanitizer error while running>>"%LOG%"
    type "%ERR%"
    exit /b 1
  )
)
if not "%ACTUAL%"=="%EXPECTED%" (
  echo [sanitizers] expected exit %EXPECTED%, got %ACTUAL%>>"%LOG%"
  if exist "%ERR%" type "%ERR%"
  exit /b 1
)
exit /b 0

:log
echo [sanitizers] %*>>"%LOG%"
exit /b 0