@echo off
setlocal
python -c "import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)" >nul 2>&1
if not errorlevel 1 goto :use_python
where py >nul 2>&1
if not errorlevel 1 goto :use_py
echo Error: Python 3.8+ was not found on PATH and the py launcher is unavailable.
set "InstallExitCode=1"
goto :done

:use_python
python "%~dp0install.py" %*
set "InstallExitCode=%ERRORLEVEL%"
goto :done

:use_py
py -3 "%~dp0install.py" %*
set "InstallExitCode=%ERRORLEVEL%"

:done
if "%~1"=="" (
    echo.
    pause
)
exit /b %InstallExitCode%
