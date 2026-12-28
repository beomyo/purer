@echo off
REM Build the Windows release bundle of Purer.
REM
REM Run this on the Windows machine (not in WSL): the Android APK is built in WSL
REM with ./build_release.sh, the Windows exe here -- the two need different
REM toolchains.
REM
REM Requirements (installed on the Windows machine):
REM   * Flutter 3.47.6 (Windows desktop support enabled)
REM   * Visual Studio 2022 with the "Desktop development with C++" workload
REM     (MSVC + a Windows 10/11 SDK; `cl.exe` on PATH through the VS environment)
REM   * 7-Zip (`7z.exe`): the media_kit Windows libs CMake step downloads libmpv
REM     and ANGLE as .7z archives and needs 7z to extract them.
REM
REM Flutter and 7-Zip are looked up on PATH first; if they are not there, the
REM common install locations below (the ones on this machine) are tried so the
REM script also works from a plain terminal.
REM
REM The result is build\windows\x64\runner\Release\ (purer.exe + DLLs + data\).
setlocal enabledelayedexpansion
cd /d "%~dp0"

REM --- locate flutter.bat -------------------------------------------------
set "FLUTTER="
for /f "delims=" %%i in ('where flutter 2^>nul') do if not defined FLUTTER set "FLUTTER=%%i"
if not defined FLUTTER if exist "D:\Program Files\Environment\flutter\bin\flutter.bat" set "FLUTTER=D:\Program Files\Environment\flutter\bin\flutter.bat"
if not defined FLUTTER if exist "%LOCALAPPDATA%\flutter\bin\flutter.bat" set "FLUTTER=%LOCALAPPDATA%\flutter\bin\flutter.bat"
if not defined FLUTTER if exist "C:\src\flutter\bin\flutter.bat" set "FLUTTER=C:\src\flutter\bin\flutter.bat"
if not defined FLUTTER goto :no_flutter

REM --- locate 7z.exe (needed by the media_kit Windows CMake) --------------
set "SEVENZIP="
for /f "delims=" %%i in ('where 7z 2^>nul') do if not defined SEVENZIP set "SEVENZIP=%%i"
if not defined SEVENZIP if exist "D:\Program Files\Tools_A\7zip\7z.exe" set "SEVENZIP=D:\Program Files\Tools_A\7zip\7z.exe"
if not defined SEVENZIP if exist "C:\Program Files\7-Zip\7z.exe" set "SEVENZIP=C:\Program Files\7-Zip\7z.exe"
if not defined SEVENZIP if exist "%ProgramFiles%\7-Zip\7z.exe" set "SEVENZIP=%ProgramFiles%\7-Zip\7z.exe"
if defined SEVENZIP set "PATH=%SEVENZIP%\..;%PATH%"
if not defined SEVENZIP echo WARNING: 7z.exe not found; the media_kit Windows build needs it to extract libmpv/ANGLE.

echo Flutter: %FLUTTER%
if defined SEVENZIP echo 7-Zip:   %SEVENZIP%

REM flutter.bat is a batch file: without CALL, cmd transfers control to it and
REM never returns, so the build below would silently never run.
call "%FLUTTER%" pub get || goto :error
call "%FLUTTER%" build windows --release -t lib/main_cloud.dart || goto :error

echo.
echo Bundle: build\windows\x64\runner\Release
exit /b 0

:no_flutter
echo Flutter not found on PATH or in the common install locations.
echo Install Flutter 3.47.6 for Windows or add its bin directory to PATH.
exit /b 1

:error
echo Build failed.
exit /b 1
