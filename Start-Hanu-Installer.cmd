@echo off
setlocal EnableExtensions DisableDelayedExpansion
title HANU SOFTWARE INSTALLER

rem ====================================================================
rem  HANU SOFTWARE INSTALLER - CMD launcher
rem  - If HanuInstaller.ps1 and software-list.json sit next to this file,
rem    they are used directly (cloned repo / USB drive).
rem  - Otherwise both files are downloaded over HTTPS from the GitHub repo
rem    into %LOCALAPPDATA%\HanuInstaller\App and run from there.
rem  Nothing is piped into iex. The downloaded script is saved to disk first.
rem  Optional: paste the SHA-256 of your HanuInstaller.ps1 below to pin it.
rem ====================================================================

set "HANU_RAW=https://raw.githubusercontent.com/sagarcomputer1987-del/Hanu-CMD-Software-Installer/main/"
set "HANU_PS1_SHA256="
set "HANU_LAUNCHER=%~f0"

where powershell.exe >nul 2>&1
if errorlevel 1 (
    echo [ERROR] Windows PowerShell was not found on this computer.
    pause
    exit /b 1
)

if exist "%~dp0HanuInstaller.ps1" if exist "%~dp0software-list.json" (
    set "HANU_HOME=%~dp0"
    goto :run
)

set "HANU_HOME=%LOCALAPPDATA%\HanuInstaller\App\"
echo Preparing HANU SOFTWARE INSTALLER from GitHub ...

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12; $d=$env:HANU_HOME; New-Item -ItemType Directory -Force -Path $d | Out-Null; foreach($f in 'HanuInstaller.ps1','software-list.json'){ $t=Join-Path $d ($f+'.new'); Invoke-WebRequest -UseBasicParsing -Uri ($env:HANU_RAW+$f) -OutFile $t -TimeoutSec 60; if($f -eq 'HanuInstaller.ps1' -and $env:HANU_PS1_SHA256 -and ((Get-FileHash -LiteralPath $t -Algorithm SHA256).Hash -ne $env:HANU_PS1_SHA256)){ Remove-Item -LiteralPath $t -Force; throw 'SHA-256 mismatch for HanuInstaller.ps1' }; Move-Item -LiteralPath $t -Destination (Join-Path $d $f) -Force }"
if not errorlevel 1 goto :run

if exist "%HANU_HOME%HanuInstaller.ps1" if exist "%HANU_HOME%software-list.json" (
    echo [WARN] Could not update from GitHub. Using the previously downloaded copy.
    goto :run
)
echo [ERROR] Could not download the installer files from GitHub.
echo         Check your internet connection and that the repository is public.
pause
exit /b 1

:run
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%HANU_HOME%HanuInstaller.ps1" %*
set "HANU_RC=%ERRORLEVEL%"
if not "%HANU_RC%"=="0" (
    echo.
    echo HANU SOFTWARE INSTALLER ended with exit code %HANU_RC%.
    pause
)
exit /b %HANU_RC%
