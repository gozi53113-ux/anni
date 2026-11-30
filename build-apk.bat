@echo off
setlocal
cd /d "%~dp0"

rem Build NeKo VPN APK tren Windows.
rem Goi: build-apk.bat [tuy chon]
rem Vi du:
rem   build-apk.bat
rem   build-apk.bat -Abi arm64-v8a
rem   build-apk.bat -Variant debug -SkipNative
rem   build-apk.bat -Clean -RebuildNative -Install

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\build-windows.ps1" %*
set "EXITCODE=%ERRORLEVEL%"

if not "%EXITCODE%"=="0" (
    echo.
    echo Build that bai [exit %EXITCODE%].
)

if "%~1"=="" pause
exit /b %EXITCODE%
