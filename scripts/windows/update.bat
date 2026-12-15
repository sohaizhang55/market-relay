@echo off
:: =============================================================================
::  Code update: migrate, register periodic tasks, clear cache, import holiday calendar
::
::  Windows / local development counterpart of scripts\linux\update.sh.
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
php think xadmin:task

:: Clear rebuildable caches: permission nodes / system config / table schema (fields_cache) / template output.
:: Must run after migrate, otherwise models keep using the old table structure.
if exist runtime\cache rd /s /q runtime\cache
if exist runtime\temp  rd /s /q runtime\temp
mkdir runtime\cache runtime\temp 2>nul
echo [Success] runtime\cache and runtime\temp cleared

:: Holiday calendar import (idempotent). A non-zero exit means the import failed or the data is about to expire:
:: tradfi symbols would then trade through holidays. Warn only, do not abort.
php think market:import_calendar || echo [Warn] Holiday calendar import / check reported problems, see above.

:: Local config\*.php is a copy of the templates; changed template values do not reach it automatically.
echo [Info] Local config vs *.sample.php (review whether to follow the new template values):
php think market:config_check --diff

pause
