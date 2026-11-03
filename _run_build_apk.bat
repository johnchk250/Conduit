@echo off
setlocal
set "GRADLE_USER_HOME=E:\Developer\Gradle"
set "PATH=E:\Developer\flutter\bin;E:\Developer\Android\SDK\platform-tools;C:\Windows\System32;C:\Windows"
set "ROOT=%~dp0"
if "%ROOT:~-1%"=="\" set "ROOT=%ROOT:~0,-1%"
cd /d "%ROOT%"
set "PUB_LOG=%TEMP%\conduit-pub-%RANDOM%.log"
call flutter pub get > "%PUB_LOG%" 2>&1
set "PUB_EXIT=%ERRORLEVEL%"
if not "%PUB_EXIT%"=="0" if exist "%PUB_LOG%" type "%PUB_LOG%"
if exist "%PUB_LOG%" del /q "%PUB_LOG%" >nul 2>&1
if not "%PUB_EXIT%"=="0" (
    echo BUILD_EXIT=%PUB_EXIT%
    exit /b %PUB_EXIT%
)
flutter build apk --profile --no-pub
echo BUILD_EXIT=%errorlevel%
