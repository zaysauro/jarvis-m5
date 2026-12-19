# Architecture

## Principles

1. **Native first.** Swift and macOS APIs wherever they do the job: AppKit/SwiftUI, AVFoundation, NSWorkspace, Carbon hotkeys, Keychain, NaturalLanguage, SQLite.
2. **Local by default.** No network call leaves the machine unless the user configures a cloud provider. Every local server binds to 127.0.0.1.
3. **No resident Python in the core path.** Python is reserved for later components with no good Swift equivalent (wake word, for example), run as a supervised sidecar.
4. **Code, not the model, decides what is allowed.** Tools carry a risk level; the registry asks the user; the model cannot approve itself.
5. **Idle means idle.** No polling and no animation while waiting. Measured: 0.0% CPU, about 23 MB.

## Layout

```
macos/Package.swift
macos/Sources/
  JarvisCore/            testable library, no UI
    Config.swift         config.json + data paths
    LLM.swift            providers (Ollama, OpenAI-compatible) + ModelRouter
    Assistant.swift      reasoning loop: context → model → tools → answer
    Tools.swift          Tool protocol, ToolRegistry (policy + audit), macOS and memory tools
    MemoryStore.swift    SQLite long-term memory + conversation log + semantic search
    Transcriber.swift    whisper.cpp (server kept warm, CLI fallback)
    Audio.swift          microphone capture + VAD, WAV writer, Speaker (TTS)
    LiveAudio.swift      always-on audio engine, streaming speech
    AudioSidecar.swift   supervises the Python wake-word/VAD sidecar
    SpeechText.swift     sentence chunker, wake-phrase matching
    AuditLog.swift       append-only JSON-lines audit
    Keychain.swift       API keys for optional cloud providers
  JarvisM5/              menu bar app
    main.swift           AppDelegate, NSStatusItem, floating NSPanel, local triggers, state.json
    Controller.swift     state machine for the voice pipeline
    Views.swift          orb, panel, history
    HotKey.swift         global ⌥⌘J (Carbon)
  jarvisctl/             CLI for each subsystem
macos/Tests/JarvisCoreTests/   unit tests (Swift Testing)
macos/Resources/         Info.plist, entitlements, AppIcon.icns
macos/Sidecar/           jarvis_audio.py (openWakeWord + Silero VAD)
macos/scripts/            build-app.sh (bundle + signature), install-mac.sh (Applications + Dock), setup-voice.sh
windows/                 Windows port in Python (see windows/README.md)
```

## Request flow

```
⌥⌘J ──► UtteranceRecorder ──► 16 kHz WAV ──► Transcriber (whisper-server, 127.0.0.1:18178)
         (AVAudioEngine,                          │
          adaptive energy VAD,                    ▼
          level → orb)                    text (pt-BR) ── filter empty / phantom phrases
                                                  │
                                                  ▼
                                          Assistant.handle
                         ┌────────────────────────┴───────────────────────┐
                         │ system prompt = personality + date              │
                         │   + pinned memories (preferences, profile)      │
                         │   + semantically related memories               │
                         │ + short-term history (last 12 turns, in RAM)    │
                         └────────────────────────┬───────────────────────┘
                                                  ▼
                       ModelRouter: direct command → qwen3.5:2b, otherwise qwen3.5:9b
                                                  ▼
                                 LLMProvider (Ollama /api/chat, tools)
                                                  │ tool_calls?
                                    ┌─────────────┴─────────────┐
                                    ▼                           ▼
                         ToolRegistry.execute              text answer
                         (unknown → refuse,                     │
                          confirm → NSAlert,                    ▼
                          audit every call)              Speaker (AVSpeechSynthesizer,
                                    │                     interruptible)
                                    └──► result → model (up to 5 rounds)
```

## Voice pipeline (Phase 3)

See [docs/VOICE_ENGINE.md](docs/VOICE_ENGINE.md): one `AVAudioEngine` (`LiveAudio`) serves the mic and JARVIS's own voice. 80 ms chunks go to the sidecar (VAD + wake word). Streamed model text is split into sentences and spoken while generation continues.

## State machine (Controller)

`starting → idle → listening → transcribing → thinking(model) ⇄ tool(name) → speaking → listening(follow-up) → idle`, plus `error(message)`, which the next hotkey press clears. The menu bar icon, panel label, orb color and `state.json` all follow this state.

Hotkey behavior by state: idle/error → listen; listening → stop recording now; speaking → interrupt and listen; busy → ignore.

## Processes and memory budget (24 GB)

| Process | Resident | Notes |
|---|---|---|
| JarvisM5 | ~23 MB idle, ~135 MB peak | Swift app |
| whisper-server | 46–650 MB (model mmapped / resident after use) | started by the app under a watchdog |
| Python audio sidecar | ~142 MB, ~1.2% CPU | openWakeWord + Silero VAD; only with always-on listening |
| Ollama qwen3.5:2b | ~3.2 GB | fast path |
| Ollama qwen3.5:9b | ~7.6 GB | main reasoning |

Both models fit together (about 11 GB), so routing does not force reloads. Ollama's own scheduler evicts them when another client loads a large model. See the known issues in [docs/PROJECT_STATUS.md](docs/PROJECT_STATUS.md).

## Extension points

- **New tool:** implement `Tool` (spec, risk, run) and register it in `Assistant.makeDefault`.
- **New provider:** implement `LLMProvider`. `OpenAICompatibleProvider` already covers LM Studio, `mlx_lm.server`, OpenAI, and Gemini's OpenAI-compatible endpoint.
- **External control:** distributed notifications `com.jarvism5.talk`, `com.jarvism5.ask` (userInfo `text`) and `com.jarvism5.snapshot`. These are local to this user session and can be used from Shortcuts or scripts.

## Windows port

`windows/jarvis_win` is a Python port of the same design, module for module:

| macOS (Swift) | Windows (Python) |
|---|---|
| Config.swift | config.py (`%APPDATA%\JarvisM5`) |
| MemoryStore.swift (NLEmbedding) | memory.py (optional Ollama embeddings, else lexical) |
| LLM.swift, ModelRouter | llm.py |
| Assistant.swift | assistant.py |
| Tools.swift, AuditLog.swift | tools.py, system.py (Start-menu search, WM_CLOSE, pycaw, psutil) |
| LiveAudio.swift + sidecar | audio.py (sounddevice, openWakeWord + Silero in process) |
| Transcriber.swift (whisper.cpp) | audio.Transcriber (faster-whisper, or a whisper.cpp server) |
| Speaker / StreamingSpeaker | audio.Speaker (SAPI voices) |
| Controller.swift | controller.py |
| main.swift, Views.swift, HotKey.swift | app.py (tkinter panel, pystray tray icon, pynput hotkey Ctrl+Alt+J) |
