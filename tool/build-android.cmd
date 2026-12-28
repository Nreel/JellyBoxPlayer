@echo off
setlocal
pushd "%~dp0.." || exit /b 1
if not defined FLUTTER_ROOT if exist "%USERPROFILE%\flutter\bin\flutter.bat" set "PATH=%PATH%;%USERPROFILE%\flutter\bin"
call flutter build apk --release --dart-define=JELLYBOX_SIDELOAD=true %* || goto fail
if not exist dist\android mkdir dist\android
copy /Y build\app\outputs\flutter-apk\app-release.apk dist\android\JellyBox.apk >nul || goto fail
echo Built dist\android\JellyBox.apk
popd
exit /b 0
:fail
popd
exit /b 1
