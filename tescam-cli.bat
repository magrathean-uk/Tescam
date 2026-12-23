@echo off
setlocal
set SCRIPT_DIR=%~dp0
if not exist "%SystemRoot%\py.exe" goto use_python
"%SystemRoot%\py.exe" -3 "%SCRIPT_DIR%tescam.py" %*
exit /b %ERRORLEVEL%

:use_python
set NoDefaultCurrentDirectoryInExePath=1
python "%SCRIPT_DIR%tescam.py" %*
exit /b %ERRORLEVEL%
