@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"
echo === UniXNU-fuxi one-click flash (boot_b only, Android data untouched) ===
if not exist boot.img (
  echo [ERROR] boot.img not found next to this script.
  echo Download the package artifact, unzip it, and put boot.img beside this .bat
  pause & exit /b 1
)
where fastboot >nul 2>nul || (
  echo [ERROR] fastboot not found. Install Android platform-tools and add to PATH.
  pause & exit /b 1
)
echo Waiting for device in fastboot mode...
fastboot wait-for-device
for /f "tokens=2" %%p in ('fastboot getvar product 2^>^&1 ^| findstr /i "product:"') do set PRODUCT=%%p
echo Detected product: %PRODUCT%
if /i not "%PRODUCT%"=="fuxi" (
  echo [ERROR] This is not a Xiaomi 13 ^(fuxi^). Aborting.
  pause & exit /b 1
)
echo.
echo This will flash boot.img to boot_b ONLY and set slot b active.
echo boot_a ^(Android^) and userdata are NOT touched.
set /p CONFIRM=Type FLASH to continue:
if /i not "%CONFIRM%"=="FLASH" ( echo Aborted. & pause & exit /b 1 )
fastboot flash boot_b boot.img || ( echo [ERROR] flash failed & pause & exit /b 1 )
fastboot set_active b || ( echo [ERROR] set_active failed & pause & exit /b 1 )
echo Done. Rebooting into UniXNU...
fastboot reboot
echo If anything goes wrong: enter fastboot and run rollback-android.bat
pause
