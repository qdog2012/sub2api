@echo off
setlocal

for %%I in ("%~dp0..\..") do set "PROJECT_ROOT=%%~fI"
set "FRONTEND_DIR=%PROJECT_ROOT%\frontend"
set "BACKEND_DIR=%PROJECT_ROOT%\backend"

if not exist "%FRONTEND_DIR%\node_modules\.bin\vue-tsc.cmd" (
  echo Frontend dependencies are missing. Run npm install in frontend first.
  exit /b 1
)

echo [1/4] Checking frontend locale keys...
pushd "%FRONTEND_DIR%" || exit /b 1
call npm run check:i18n
if errorlevel 1 goto :frontend_failed

echo [2/4] Checking frontend types...
call "%FRONTEND_DIR%\node_modules\.bin\vue-tsc.cmd" -b
if errorlevel 1 goto :frontend_failed

echo [3/4] Building frontend assets...
call "%FRONTEND_DIR%\node_modules\.bin\vite.cmd" build
if errorlevel 1 goto :frontend_failed
popd

echo [4/4] Building and starting the embedded backend...
pushd "%BACKEND_DIR%" || exit /b 1
go run -tags embed .\cmd\server\
set "EXIT_CODE=%ERRORLEVEL%"
popd
exit /b %EXIT_CODE%

:frontend_failed
set "EXIT_CODE=%ERRORLEVEL%"
popd
echo Frontend build failed with exit code %EXIT_CODE%.
exit /b %EXIT_CODE%
