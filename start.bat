@echo off
setlocal enabledelayedexpansion

where wsl.exe >nul 2>nul
if errorlevel 1 (
  echo [ERROR] wsl.exe not found. Install WSL2 with Ubuntu 24.04 and CUDA for WSL first.
  exit /b 1
)

set "WIN_DIR=%~dp0"
if "%WIN_DIR:~-1%"=="\" set "WIN_DIR=%WIN_DIR:~0,-1%"

for /f "usebackq delims=" %%i in (`wsl.exe -u root -- wslpath -a "%WIN_DIR%"`) do set "WSL_DIR=%%i"
if not defined WSL_DIR (
  echo [ERROR] Could not resolve WSL path for "%WIN_DIR%".
  exit /b 1
)

echo Launching GLM-5.3-Flash in WSL2 (%WSL_DIR%)...
wsl.exe -u root -- bash -lc "cd '%WSL_DIR%' && ./start.sh %*"
exit /b %ERRORLEVEL%
