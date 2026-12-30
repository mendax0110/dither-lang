@echo off
setlocal EnableExtensions EnableDelayedExpansion

for %%I in ("%~dp0..") do set "ROOT=%%~fI"
cd /d "%ROOT%"

if not exist "ci-logs" mkdir "ci-logs"
if not defined RUNNER_OS set "RUNNER_OS=windows"
set "LOG=ci-logs\sanitizers-%RUNNER_OS%.log"
set "TMPDIR=%TEMP%\dither-sanitizers"
if not exist "%TMPDIR%" mkdir "%TMPDIR%"
set "ERR=%TMPDIR%\stderr.log"
> "%LOG%" echo [sanitizers] starting on %RUNNER_OS%

call :log "building Windows platform std"
cd std\win\platform
nmake wgl winuser >>"%LOG%" 2>&1
if errorlevel 1 exit /b 1
cd ..\..\..

call :log "pulling third_party headers"
cd third_party
if not exist pull.bat (
  type nul > pull.bat
  for /f "usebackq delims=" %%L in ("pull.sh") do (
    set "line=%%L"
    if "!line:~0,4!"=="curl" set "line=!line: > = -o !"
    echo !line!>>pull.bat
  )
)
call pull.bat >>"%LOG%" 2>&1
if errorlevel 1 exit /b 1
cd ..

call :log "building std libraries"
nmake /f msvc.mak build\config.h std_all >>"%LOG%" 2>&1
if errorlevel 1 exit /b 1

call :log "compiling sanitized VM"
cl /nologo /O1 /Zi /MDd /D_CRT_SECURE_NO_WARNINGS /wd4996 /fsanitize=address /Fe:build\vm_asan.exe src\run.c >>"%LOG%" 2>&1
if errorlevel 1 exit /b 1

call :log "checking error paths"

build\vm_asan.exe >nul 2>"%ERR%"
set "RC=%ERRORLEVEL%"
call :check %RC% 1
if errorlevel 1 exit /b 1

build\vm_asan.exe does-not-exist.dh >nul 2>"%ERR%"
set "RC=%ERRORLEVEL%"
call :check %RC% 1
if errorlevel 1 exit /b 1

type nul > "%TMPDIR%\empty.dh"
echo not a dither program> "%TMPDIR%\garbage.dh"

build\vm_asan.exe "%TMPDIR%\empty.dh" >nul 2>"%ERR%"
set "RC=%ERRORLEVEL%"
call :check %RC% 0
if errorlevel 1 exit /b 1

build\vm_asan.exe "%TMPDIR%\garbage.dh" >nul 2>"%ERR%"
set "RC=%ERRORLEVEL%"
call :check %RC% 0
if errorlevel 1 exit /b 1

call :log "running examples\*.dh"
for %%F in (examples\*.dh) do (
  build\vm_asan.exe "%%F" >nul 2>"%ERR%"
  set "RC=!ERRORLEVEL!"
  call :check !RC! 0
  if errorlevel 1 exit /b 1
)

call :log "all sanitizer checks passed"
exit /b 0

:check
set "ACTUAL=%~1"
set "EXPECTED=%~2"
type "%ERR%" >>"%LOG%"
findstr /I /C:"ERROR: AddressSanitizer" /C:"runtime error:" /C:"LeakSanitizer" "%ERR%" >nul
if not errorlevel 1 (
  echo [sanitizers] sanitizer error while running: %*>>"%LOG%"
  type "%ERR%"
  exit /b 1
)
if not "%ACTUAL%"=="%EXPECTED%" (
  echo [sanitizers] expected exit %EXPECTED%, got %ACTUAL%>>"%LOG%"
  type "%ERR%"
  exit /b 1
)
exit /b 0

:log
echo [sanitizers] %*>>"%LOG%"
exit /b 0