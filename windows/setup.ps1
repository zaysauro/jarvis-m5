# Prepares this Windows PC for JARVIS M5 (run once, in a normal PowerShell window):
#   powershell -ExecutionPolicy Bypass -File setup.ps1
# - checks that Ollama is installed (asks you to install it if not; nothing is installed silently)
# - downloads the two local models
# - creates Start menu and Desktop shortcuts to the app
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

if (-not (Get-Command ollama -ErrorAction SilentlyContinue)) {
  Write-Host "Ollama não encontrado. Instale em https://ollama.com/download (ou: winget install Ollama.Ollama) e rode este script de novo." -ForegroundColor Yellow
  exit 1
}
ollama pull qwen3.5:9b
ollama pull qwen3.5:2b

$exe = Join-Path $PSScriptRoot "JARVIS M5.exe"
if (-not (Test-Path $exe)) { $exe = Join-Path $PSScriptRoot "dist\JARVIS M5\JARVIS M5.exe" }
if (Test-Path $exe) {
  $shell = New-Object -ComObject WScript.Shell
  foreach ($dir in @([Environment]::GetFolderPath("Programs"), [Environment]::GetFolderPath("Desktop"))) {
    $lnk = $shell.CreateShortcut((Join-Path $dir "JARVIS M5.lnk"))
    $lnk.TargetPath = $exe
    $lnk.WorkingDirectory = Split-Path $exe
    $lnk.Save()
  }
  Write-Host "Atalhos criados no menu Iniciar e na Área de Trabalho."
  Write-Host "Para fixar na barra de tarefas: abra o JARVIS M5, clique com o botão direito no ícone dele na barra e escolha 'Fixar na barra de tarefas'."
} else {
  Write-Host "App não encontrado; compile com build.ps1 ou baixe o .zip da página de Releases."
}
