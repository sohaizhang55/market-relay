@echo off
:: =============================================================================
::  First-time data initialization: migrate, menus, admin users, base market data
::
::  Windows / local development counterpart of scripts\linux\init.sh.
::  Uses the "php" on PATH (no PHP_BIN here: Windows is only for local development).
::  Every "php think" runs inside root\ -- seeds use relative SQL paths.
:: =============================================================================
chcp 65001 > nul
setlocal

cd /d "%~dp0..\..\root" || (echo [Error] root directory not found & pause & exit /b 1)

:: Local config\*.php must exist and be complete (copied from config\*.sample.php).
:: app\lib\ConfigGuard prints what is missing and exits 1.
php think list >nul || (echo [Error] Local config\*.php is incomplete, see above. Copy / fill them from config\*.sample.php first. & pause & exit /b 1)

php think migrate:run || (echo [Error] migrate:run failed, aborted. & pause & exit /b 1)
php think seed:run -s InitMasterMenu
php think seed:run -s AddAdminUser

:: InitMarketData must run before InitExchangePair: pair source_key points to market_data rows
php think seed:run -s InitCoinCategory
php think seed:run -s InitMarketData
php think seed:run -s InitExchangePair

:: Holiday calendar (idempotent; update.bat re-runs it every time)
php think market:import_calendar

pause
