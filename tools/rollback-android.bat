@echo off
chcp 65001 >nul
echo === Roll back to Android (slot a) ===
where fastboot >nul 2>nul || ( echo [ERROR] fastboot not found. & pause & exit /b 1 )
echo Waiting for device in fastboot mode...
fastboot wait-for-device
fastboot set_active a || ( echo [ERROR] set_active failed & pause & exit /b 1 )
echo Slot a active. Rebooting into Android...
fastboot reboot
pause
