@echo off
rem build.sh puts this before the real mix on Windows (cmd.exe runs mix.bat,
rem not the Unix shell script beside it). rebar_mix runs a plain `mix deps.get`
rem in each Elixir library, which also downloads the library's own test and
rem documentation tools. Fetch only what the library runs with, and drop the
rem quotes in the generated lock that new Elixir versions warn about.
setlocal
set "REAL_MIX=%~dp0..\..\builds\intermediates\tools\elixir\bin\mix.bat"
if /i "%~1"=="deps.get" if "%~2"=="" goto deps_get
call "%REAL_MIX%" %*
exit /b %ERRORLEVEL%

:deps_get
call "%REAL_MIX%" deps.get --only prod
if errorlevel 1 exit /b %ERRORLEVEL%
if not exist mix.lock exit /b 0
python -c "import pathlib,re; p=pathlib.Path('mix.lock'); p.write_text(re.sub(r'^( *)\x22([a-z][a-z0-9_]*)\x22:', r'\1\2:', p.read_text('utf-8'), flags=re.M), 'utf-8')"
exit /b %ERRORLEVEL%
