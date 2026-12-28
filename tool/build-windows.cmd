@echo off
setlocal
pushd "%~dp0.." || exit /b 1
if not defined FLUTTER_ROOT if exist "%USERPROFILE%\flutter\bin\flutter.bat" set "PATH=%PATH%;%USERPROFILE%\flutter\bin"
call flutter build windows --release --dart-define=JELLYBOX_SIDELOAD=true %* || goto fail
set "source=build\windows\x64\runner\Release"
if not exist "%source%\jellybox.exe" goto fail
set "portable=%CD%\dist\windows\portable"
set "installer=%CD%\dist\windows\installer"
robocopy "%source%" "%portable%" /E /XF *.lib *.exp /R:2 /W:1 /NJH /NJS /NFL /NDL
if errorlevel 8 goto fail
echo Built dist\windows\portable\jellybox.exe
if not exist "%installer%" mkdir "%installer%"
for /f "tokens=2 delims=+ " %%V in ('findstr /B "version:" pubspec.yaml') do set "version=%%V"
if not defined ISCC for %%I in ("%ProgramFiles%\Inno Setup 7\ISCC.exe" "%LOCALAPPDATA%\Programs\Inno Setup 7\ISCC.exe" "%ProgramFiles(x86)%\Inno Setup 7\ISCC.exe") do if exist "%%~I" set "ISCC=%%~I"
if not defined ISCC set "ISCC=ISCC.exe"
"%ISCC%" /Qp "/DMyAppVersion=%version%" "/DAppSourceDir=%CD%\%source%" "/DAppOutputDir=%installer%" windows\installer\jellybox.iss || goto fail
echo Built dist\windows\installer\windows-setup.exe
popd
exit /b 0
:fail
popd
exit /b 1
