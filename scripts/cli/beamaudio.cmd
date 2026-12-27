@echo off
rem Windows launcher for the same beamaudio escript used on macOS.
rem Prefers the repository's pinned OTP (scripts\platforms\Windows\setup.py).
setlocal
set "ROOT=%~dp0..\.."
if exist "%ROOT%\builds\intermediates\Windows\otp\bin\escript.exe" set "PATH=%ROOT%\builds\intermediates\Windows\otp\bin;%PATH%"
if /i "%~1"=="report" goto report
escript "%ROOT%\Swarm_src\cli\beamaudio.escript" %*
exit /b %errorlevel%
:report
rem %* keeps the word report, which the program skips.
python "%ROOT%\scripts\session-report\report.py" %*
