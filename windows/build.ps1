# Builds "dist\JARVIS M5\JARVIS M5.exe" (folder build) with PyInstaller.
#   powershell -ExecutionPolicy Bypass -File build.ps1
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
if (-not (Test-Path .venv)) { py -3.12 -m venv .venv }
.\.venv\Scripts\python -m pip install -q --upgrade pip
.\.venv\Scripts\python -m pip install -q -r requirements.txt -r requirements-dev.txt
.\.venv\Scripts\python -m pytest -q tests
.\.venv\Scripts\pyinstaller --noconfirm --clean --windowed --name "JARVIS M5" --icon assets\jarvis.ico `
  --collect-all openwakeword --collect-all faster_whisper --collect-binaries onnxruntime --collect-binaries ctranslate2 `
  --hidden-import pystray._win32 --hidden-import pynput.keyboard._win32 --hidden-import pynput.mouse._win32 `
  run_jarvis.py
Write-Host "Built: dist\JARVIS M5\JARVIS M5.exe"
