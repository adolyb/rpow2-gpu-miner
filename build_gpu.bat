@echo off
REM Build CUDA SHA256 solver for rpow2.
REM RTX 4060 = compute capability 8.9 -> sm_89.

setlocal EnableDelayedExpansion

set "CUDA_BIN=C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v12.6\bin"
set "NVCC=%CUDA_BIN%\nvcc.exe"
set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"

where cl >nul 2>nul
if errorlevel 1 (
    if not exist "%VSWHERE%" (
        echo [build_gpu] ERROR: vswhere.exe not found.
        exit /b 1
    )
    for /f "usebackq tokens=*" %%i in (`"%VSWHERE%" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do (
        set "VS_INSTALL=%%i"
    )
    if not defined VS_INSTALL (
        echo [build_gpu] ERROR: Visual Studio with VC tools not found.
        exit /b 1
    )
    echo [build_gpu] Using VS at !VS_INSTALL!
    call "!VS_INSTALL!\VC\Auxiliary\Build\vcvars64.bat" >nul
    if errorlevel 1 (
        echo [build_gpu] vcvars64.bat failed.
        exit /b 1
    )
)

pushd "%~dp0"
"%NVCC%" -O3 -arch=sm_89 --use_fast_math -o gpu_solver.exe gpu_solver.cu
set NVCC_EXIT=%ERRORLEVEL%
popd

if not "%NVCC_EXIT%"=="0" (
    echo [build_gpu] nvcc failed with exit code %NVCC_EXIT%.
    exit /b %NVCC_EXIT%
)

echo [build_gpu] built gpu_solver.exe
endlocal
