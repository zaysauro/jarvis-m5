# Roadmap

Each phase must end with working, tested functionality. ✅ done · 🟡 partial · ⬜ not started

## Phase 1: Environment audit and architecture ✅
- Hardware/software audit (M5, 24 GB, macOS 27.2, Xcode 27.2, Swift 6.4, Ollama 0.40, whisper.cpp, pt-BR voices)
- Research of five reference repositories → [docs/RESEARCH.md](docs/RESEARCH.md)
- Architecture → [ARCHITECTURE.md](ARCHITECTURE.md)

## Phase 2: Native app and interface 🟡
- ✅ Menu bar app (no Dock icon), floating panel on all Spaces, global hotkey ⌥⌘J
- ✅ Orb with per-state colors, mic-level reaction, history, tool activity
- ⬜ Settings window (models, voice, hotkey, language)
- ⬜ Configurable hotkey; compact "orb only" mode; launch at login (SMAppService)

## Phase 3: Voice pipeline and wake word 🟡 (core done)
- ✅ Push-to-talk; Whisper large-v3-turbo kept warm; native pt-BR TTS
- ✅ Always-on listening with a supervised Python sidecar (openWakeWord "hey jarvis" + Silero VAD), VAD-gated (~1.2% CPU)
- ✅ Silero end-of-turn detection, follow-up window, barge-in by wake word or hotkey, earcon
- ✅ Streaming model output spoken sentence by sentence
- ✅ Configurable wake phrase (Whisper phrase spotting; one-breath commands)
- 🟡 Echo cancellation: implemented (voice processing on a shared engine) but unavailable with HDMI output; software guard instead
- ⬜ Custom "Ei Jarvis" openWakeWord model; speaker verification
- ⬜ Kokoro (MLX Audio) optional voice; benchmark Parakeet-MLX and Apple SpeechAnalyzer against Whisper on pt-BR

## Phase 4: Local intelligence engine 🟡
- ✅ Ollama provider with tool calling, OpenAI-compatible provider (LM Studio, mlx_lm.server, OpenAI, Gemini compat), Keychain for keys
- ✅ Router: direct commands → 2b, everything else → 9b
- ⬜ Streaming responses; Anthropic native provider; cloud escalation only when configured
- ⬜ Router v2: confidence-based escalation (2b fails or refuses → 9b)

## Phase 5: Persistent memory 🟡
- ✅ SQLite memory with categories, source attribution, correction, deletion (with confirmation), on-device semantic search (NLEmbedding)
- ✅ Separate short-term context (RAM, last 12 turns) from long-term memory; conversation log
- ⬜ Automatic memory extraction after each conversation; periodic summarization; memory browser UI

## Phase 6: macOS control 🟡
- ✅ Open/quit apps (pt-BR names), running apps, system status (time, battery, storage, RAM), volume
- ⬜ Accessibility (AXUIElement): read the focused window, press buttons by label, type into fields
- ⬜ Window switching, clipboard, screenshots (ScreenCaptureKit), display info
- ⬜ AppleScript and Shortcuts runner (allowlist + approval); approved terminal commands
- ⬜ Permission center UI for Accessibility, Automation, Microphone, Screen Recording

## Phase 7: Computer vision ⬜
- ScreenCaptureKit capture → Vision OCR + local VLM (qwen-VL class via Ollama/MLX) → describe screen, find controls, verify actions

## Phase 8: Autonomous agents and coding CLIs ⬜
- Task model with plan, checkpoints, progress, verification; persistent task queue
- Detect and drive Claude Code / Codex / OpenCode CLIs (none installed on this Mac yet) in their own worktrees; report verified results

## Phase 9: Productivity ⬜
- EventKit (Calendar, Reminders), Notes, file search (Spotlight), PDF (PDFKit), documents/spreadsheets, Playwright browser automation, web research, MCP client

## Phase 10: Performance and packaging 🟡
- ✅ Idle 0.0% CPU, ~23 MB (push-to-talk); always-on ≈1.9% CPU total; whisper warm ~0.8 s per utterance
- ✅ Child processes cleaned up on any exit (watchdog for whisper-server; sidecar exits on stdin close)
- ⬜ Developer ID signing, notarization, DMG; launch at login; crash reporting (local)
