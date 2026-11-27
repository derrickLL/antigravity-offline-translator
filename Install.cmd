@echo off
setlocal
set "PSModulePath="
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\Install.ps1" %*
set "EXIT_CODE=%ERRORLEVEL%"
if "%~1"=="" (
    if %EXIT_CODE% NEQ 0 (
        echo.
        echo [错误] 安装过程中出现错误 ^(退出码: %EXIT_CODE%^)，请查看上方提示。
    )
    echo.
    pause
)
exit /b %EXIT_CODE%
