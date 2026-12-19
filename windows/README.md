# JARVIS M5 for Windows

The Windows version of JARVIS M5: a local voice assistant in Brazilian Portuguese that lives in the system tray, wakes up on “Hey Jarvis” (or **Ctrl+Alt+J**), thinks with a local model through Ollama, acts on Windows, remembers what matters and answers out loud.

It is a Python port of the macOS app, with the same behavior: wake word + Silero end-of-turn detection, streaming speech, follow-up window, interruption, confirmations for risky actions, audit log and SQLite memory. See the mapping in [ARCHITECTURE.md](../ARCHITECTURE.md#windows-port).

> **Status:** the core (memory, routing, tools policy, model, wake word, voice turn loop) is tested on macOS, including end-to-end voice runs with injected audio. CI runs the unit tests and Windows-specific checks (Start-menu apps, opening/closing Notepad, SAPI speech) on a Windows runner and builds the `.exe`. It has **not yet been tried by a person on a Windows PC** with a real microphone.

## Requirements

- Windows 10 or 11 (64-bit), 16 GB RAM recommended
- [Ollama for Windows](https://ollama.com/download) with the models `qwen3.5:9b` and `qwen3.5:2b`
- A Portuguese voice (Settings › Time & language › Speech › Add voices › Português (Brasil)); otherwise the default voice is used
- Speech recognition runs locally with faster-whisper (`large-v3-turbo`, downloaded on first run, ~1.6 GB). On a PC without an NVIDIA GPU, `"whisper_model": "small"` in config.json is faster.

## Install (prebuilt)

1. Download `JARVIS-M5-windows.zip` from the [Releases](../../releases) page and extract it.
2. In that folder, run once in PowerShell:
   ```powershell
   powershell -ExecutionPolicy Bypass -File setup.ps1
   ```
   It checks Ollama, pulls the models and creates Start menu and Desktop shortcuts.
3. Open **JARVIS M5**. To keep it on the taskbar, right-click its taskbar icon › *Pin to taskbar* (Windows does not let apps pin themselves).

## Run from source

```powershell
cd windows
py -3.12 -m venv .venv
.\.venv\Scripts\pip install -r requirements.txt
.\.venv\Scripts\python -m jarvis_win
```
Other commands: `python -m jarvis_win doctor` (checks Ollama, models, mic, voice), `python -m jarvis_win ask "Abra a calculadora"`.

Build the `.exe` yourself: `powershell -ExecutionPolicy Bypass -File build.ps1` → `dist\JARVIS M5\JARVIS M5.exe`.

## Using it

| Action | How |
|---|---|
| Talk | Say “Hey Jarvis”, or press **Ctrl+Alt+J**, then speak and pause |
| Follow-up | After answering, it listens for 4 more seconds without the wake phrase |
| Interrupt | “Hey Jarvis” or Ctrl+Alt+J while it speaks |
| Mic on/off | Tray icon › *Escuta contínua*, or the 👂 button |
| Type | The panel's text field |
| Portuguese wake phrase | `"wake_phrase": "Ei Jarvis"` in config.json (uses Whisper spotting) |

Data, config, memory and the audit log live in `%APPDATA%\JarvisM5`.

## Tools

| Tool | Risk |
|---|---|
| open_app (Start-menu shortcuts + aliases like calculadora, bloco de notas), list_running_apps, system_status, set_volume, remember, recall, correct_memory | safe |
| quit_app (polite WM_CLOSE: the app can still ask to save; never force-kills), forget | asks for confirmation |

## Differences from macOS

- No hardware echo cancellation: while it speaks, an interruption needs a clear wake-word detection (score ≥ 0.85).
- Embeddings for memory search are optional (`"embed_model": "nomic-embed-text"` after `ollama pull nomic-embed-text`); otherwise keyword matching is used.
- Models are licensed as on macOS: openWakeWord pretrained models are CC BY-NC-SA 4.0 (personal use).
