# JARVIS M5 for macOS

A local-first personal AI assistant for Apple Silicon Macs. It lives in the menu bar, listens for “Hey Jarvis” (or **⌥⌘J**), understands Brazilian Portuguese, thinks with a local model, acts on macOS, remembers what matters, and answers out loud.

Everything runs on the Mac: Whisper for speech recognition, Ollama for the language model, SQLite for memory, and the system voice for speech. No API key needed.

## Status

Phase 3 works (wake word, streaming speech). See [docs/PROJECT_STATUS.md](../docs/PROJECT_STATUS.md) for what is verified and how.

## Requirements

- Apple Silicon Mac, macOS 15 or later (built and tested on an M5 with 24 GB, macOS 27.2)
- Xcode 16 or later (Swift 6 toolchain)
- [Ollama](https://ollama.com) running locally, with the models:
  ```bash
  ollama pull qwen3.5:9b
  ```
  ```bash
  ollama pull qwen3.5:2b
  ```
- whisper.cpp:
  ```bash
  brew install whisper-cpp
  ```
- [uv](https://docs.astral.sh/uv/), then the local voice components (Whisper model, wake word, VAD; all inside `~/.jarvis-m5`):
  ```bash
  ./scripts/setup-voice.sh
  ```

## Build and run

Run these from this `macos` folder.


```bash
./scripts/build-app.sh
```
```bash
open "build/JARVIS M5.app"
```
Or build, install in /Applications and pin to the Dock in one step:
```bash
./scripts/install-mac.sh --dock
```

At launch, macOS asks for microphone access. Click **Allow**. The app is signed ad hoc by default, so macOS may ask again after a rebuild. To sign with your own development certificate instead (the permission then persists):
```bash
JARVIS_SIGN_IDENTITY="Apple Development: …" ./scripts/build-app.sh
```
You can also put the identity (name or SHA-1 from `security find-identity -v -p codesigning`) in a git-ignored `.signing-identity` file in this folder.

## Using it

| Action | How |
|---|---|
| Talk | Say **"Hey Jarvis"** (or press **⌥⌘J**), then speak and pause. The end of your turn is detected automatically. |
| One breath | "Hey Jarvis, abra o Safari" works; so does a pause after "Hey Jarvis". |
| Follow-up | After answering, JARVIS listens for 4 more seconds without the wake phrase. |
| Turn the mic off | Menu bar icon › *Escuta contínua*, or the ear button in the panel. ⌥⌘J still works. |
| Stop recording early | Press **⌥⌘J** again. |
| Interrupt the answer | Say "Hey Jarvis" or press **⌥⌘J** while it speaks: it stops talking and listens. |
| Portuguese wake phrase | Set `"wakePhrase": "Ei Jarvis"` in config.json (uses Whisper phrase spotting). |
| Type instead | Type in the panel's text field and press Return. |
| Hide the panel | **Esc**, or the menu bar icon › *Mostrar JARVIS*. |

Things to try (in Portuguese):
- "Abra a calculadora." / "Feche o Safari." (closing asks for confirmation)
- "Lembre que eu prefiro respostas curtas."
- "Como eu prefiro as respostas?"
- "Quanto está a bateria?" / "Ajuste o volume para 30."
- "Esqueça a memória sobre respostas curtas." (asks for confirmation)

The menu bar icon shows the current state: ready, listening, transcribing, thinking, running a tool, speaking, or error.

## Command-line tool

`build/jarvisctl` reaches each subsystem on its own. It is useful for testing and scripts.

```bash
build/jarvisctl ask "Abra as Notas"
```
```bash
build/jarvisctl transcribe audio.wav
```
```bash
build/jarvisctl memory list
```

Other commands: `listen`, `speak`, `voices`, `route`, `config`, `memory add|search|delete`. Set `JARVIS_HOME=/some/dir` to use a separate data folder, for example for tests.

## Data and configuration

Everything is kept in `~/Library/Application Support/JarvisM5/` (folder mode 700):

| File | Contents |
|---|---|
| `config.json` | Models, language, voice, recording timings ([docs/MODEL_CONFIGURATION.md](../docs/MODEL_CONFIGURATION.md)) |
| `memory.sqlite` | Long-term memory and conversation history |
| `audit.jsonl` | Every tool call, approval and result |
| `state.json` | Current state, for scripts and diagnostics |

## Documentation

- [ARCHITECTURE.md](../ARCHITECTURE.md): components and data flow
- [ROADMAP.md](../ROADMAP.md): phases 1–10
- [SECURITY.md](../SECURITY.md): permissions, approvals, audit
- [docs/VOICE_ENGINE.md](../docs/VOICE_ENGINE.md), [docs/MEMORY_ENGINE.md](../docs/MEMORY_ENGINE.md), [docs/MACOS_INTEGRATION.md](../docs/MACOS_INTEGRATION.md), [docs/MODEL_CONFIGURATION.md](../docs/MODEL_CONFIGURATION.md)
- [docs/RESEARCH.md](../docs/RESEARCH.md): study of five open-source JARVIS projects and the integration matrix
- [docs/PROJECT_STATUS.md](../docs/PROJECT_STATUS.md): verified features, measurements, known issues

## Tests

```bash
swift test
```
