@echo off
setlocal EnableExtensions

set "ROOT=%~dp0"
if "%ROOT:~-1%"=="\" set "ROOT=%ROOT:~0,-1%"
set "SOURCE=%ROOT%\build\windows\x64\runner\Release"
set "DESTINATION=D:\Developer\Apps\Release"

echo ============================================================
echo  Conduit Windows Release Deployer
echo ============================================================
echo.

if not exist "%SOURCE%\conduit.exe" (
    echo [ERROR] Windows release executable was not found:
    echo         %SOURCE%\conduit.exe
    exit /b 1
)

tasklist /FI "IMAGENAME eq conduit.exe" /NH 2^>NUL | find /I "conduit.exe" ^>NUL
if %errorlevel% equ 0 (
    echo [ERROR] conduit.exe is running. Close the app before deploying.
    exit /b 1
)

if not exist "%DESTINATION%" mkdir "%DESTINATION%"
if not exist "%DESTINATION%" (
    echo [ERROR] Could not create destination:
    echo         %DESTINATION%
    exit /b 1
)

echo Source:      %SOURCE%
echo Destination: %DESTINATION%
echo User data:   preserved; no purge or delete operation is used.
echo.

robocopy "%SOURCE%" "%DESTINATION%" /E /COPY:DAT /DCOPY:DAT /R:1 /W:1 /XJ /NP
set "ROBOCOPY_EXIT=%errorlevel%"
if %ROBOCOPY_EXIT% GTR 7 (
    echo [ERROR] Release copy failed with robocopy exit code %ROBOCOPY_EXIT%.
    exit /b %ROBOCOPY_EXIT%
)

set "CONDUIT_SOURCE=%SOURCE%"
set "CONDUIT_DESTINATION=%DESTINATION%"
powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$source = [IO.Path]::GetFullPath($env:CONDUIT_SOURCE).TrimEnd('\'); $destination = [IO.Path]::GetFullPath($env:CONDUIT_DESTINATION).TrimEnd('\'); $files = Get-ChildItem -LiteralPath $source -File -Recurse -Force; $mismatches = foreach ($file in $files) { $relative = $file.FullName.Substring($source.Length).TrimStart([char]92); $target = Join-Path $destination $relative; if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { 'missing: ' + $relative; continue }; if ((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash) { 'hash mismatch: ' + $relative } }; if ($mismatches) { $mismatches; exit 1 }; Write-Host ('Deployment verified: ' + $files.Count + ' release files match by SHA-256.')"
if %errorlevel% neq 0 (
    echo [ERROR] Deployment verification failed.
    exit /b 1
)

echo.
echo [SUCCESS] Windows release deployed and verified.
exit /b 0
