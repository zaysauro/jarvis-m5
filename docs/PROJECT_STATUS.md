# Project status

_Updated 2026-12-18. Version 0.2.0 (Phase 3: voice pipeline and wake word)._

## Phase 3: verification

Tested in the running app by feeding synthesized speech through the exact microphone path (debug injection, see docs/VOICE_ENGINE.md). Tests with a live voice into the physical mic are still to be done by you.

| Feature | Status | Evidence |
|---|---|---|
| Always-on listening | ✅ | Mic engine + sidecar running continuously; idle 0.5% (app) + 1.2% (sidecar) CPU |
| Wake word "Hey Jarvis" | ✅ (synthesized) | Detected in the app at 0.94–0.97; ~0.1–0.2 s after the phrase ends |
| No false wakes | ✅ (synthesized) | 12 s of pt-BR speech without the phrase: stayed idle |
| Silero VAD end of turn | ✅ | Recording ended on its own after each command; follow-up window closed after 4 s of silence |
| Wake → command → action | ✅ | "Hey Jarvis … Abra a calculadora." → open_app → Calculator running → spoken reply |
| Streaming speech | ✅ | 9b answer: first sentence spoken ~3 s before generation ended |
| Interrupt by wake word | ✅ | "Hey Jarvis" during an answer: speech stopped, listening ~0.2 s after the phrase |
| Interrupt by hotkey | 🟡 | Same code path as the wake-word interrupt; a physical key press is untested |
| Configurable wake phrase | ✅ | "Ei Jarvis, abra as notas." (one breath) → Notes opened; "Ei Jarvis." + pause + "Que horas são?" → answered |
| Echo cancellation | ❌ on this Mac's audio setup | Voice processing fails with HDMI output (−10875). The software guard is active instead (see VOICE_ENGINE.md). |
| Push-to-talk only mode | 🟡 | Menu/panel toggle; turns the mic off when idle; built but not run end to end |
| Kokoro TTS, STT benchmarks | ⬜ | Not started |

## Milestone 1: verification

Each item was checked on its own. "Verified" means observed on this Mac, not inferred.

| # | Requirement | Status | Evidence |
|---|---|---|---|
| 1 | Launches as a native macOS app | ✅ Verified | `open "build/JARVIS M5.app"` → process running; ad hoc signature valid (`codesign --verify`) |
| 2 | Appears in the menu bar | 🟡 Partly verified | `NSStatusItem` created with a state icon; app runs as `.accessory`/`LSUIElement`. The icon itself was not seen on screen (screen capture is not allowed for this session). |
| 3 | Responds to a keyboard shortcut | 🟡 Partly verified | `RegisterEventHotKey(⌥⌘J)` succeeded (`hotkeyRegistered: true` in state.json). The same action, triggered locally, starts listening. A **physical** ⌥⌘J press was not tested: macOS blocks scripts from sending keystrokes here. |
| 4 | Listens to the microphone | ✅ Verified | The app got mic access, recorded, and the VAD ended the turn on its own (history showed a recorded turn). Mic level measured with ffmpeg. |
| 5 | Recognizes spoken Portuguese | 🟡 Verified with recorded speech | Whisper turbo transcribed pt-BR speech exactly (synthesized sentence and TTS round trip). **Live human speech into the mic is still untested:** sound goes to a SAMSUNG display, so test audio barely reached the laptop mic (peak −34 to −38 dB). |
| 6 | Processes requests with a local model | ✅ Verified | Ollama `qwen3.5:2b` / `qwen3.5:9b`, tool calling, from both the CLI and the app |
| 7 | Speaks the response | ✅ Verified | AVSpeechSynthesizer pt-BR (Luciana) to a file, transcribed back exactly; in the app the state went Pensando → Falando → Pronto |
| 8 | Opens applications | ✅ Verified | "Jarvis, abra a calculadora." in the app → `open_app` → Calculator pid 55392 running; also Notas and Safari via CLI |
| 9 | Remembers a simple preference | ✅ Verified | Saved via `remember` to SQLite; recalled correctly in a **new process** (separate test data folder) |
| 10 | Shows its current state | ✅ Verified | Panel image: orb + "Pronto · ⌥⌘J para falar" + history; `state.json` passed through Pensando · qwen3.5:2b → Falando… → Pronto |

**Still to do by you (about 1 minute):** press ⌥⌘J and say "Jarvis, abra a calculadora" near the laptop. That one test covers items 2, 3 and 5 with a real key and a real voice.

## Measurements

| Metric | Value |
|---|---|
| App idle CPU / memory | 0.0% / ~23 MB (orb paused when idle; was 4–5% before) |
| whisper-server idle | ~0.3% CPU / ~46 MB |
| STT, 5 s pt-BR clip, warm | 0.82–0.85 s |
| LLM, direct command (2b, warm, tool + answer) | 1.4–1.8 s |
| In-app request → start of speech | ~3 s |
| Unit tests | 6 tests in 5 suites, all passing (`swift test`) |

## Known issues

0. **Microphone permission and ad hoc signing.** The app is signed ad hoc. One rebuild started with no microphone access (it worked again after the next launch). Signing with your Apple Development certificate would keep the permission stable. Set `JARVIS_SIGN_IDENTITY` (see README).
0. **Low Power Mode was on** and another local model server shared the GPU during testing. Model times varied from 2 s to 33 s for the same kind of request.

1. **Ollama contention.** While another program on this Mac was loading a 15.7 GB model, Ollama evicted JARVIS's models, and requests took 25–140 s instead of about 2 s. Once it finished, the models loaded in 1.6 s and 4.1 s. Avoid running large models in parallel. Phase 4 adds a visible "model loading" state and a timeout with a spoken notice.
2. **The 2b model** misreads memory facts, so routing sends only direct commands to it (see MODEL_CONFIGURATION.md).
3. **Voice quality:** only Luciana *compact* is installed. Install the Enhanced/Premium voice for a natural sound.
4. **Wake word in Portuguese:** the pretrained model only knows "Hey Jarvis"; "Ei Jarvis" uses Whisper spotting, which costs one Whisper pass per spoken segment in the room.
5. **No hardware echo cancellation** with HDMI audio output (see above).
6. **First Whisper start** after install takes 25–44 s (one-time Metal shader compile).

## Environment changes made

| Change | Where |
|---|---|
| Downloaded Whisper model (574 MB) | `~/.jarvis-m5/models/ggml-large-v3-turbo-q5_0.bin` |
| Pulled Ollama model `qwen3.5:2b` (3.1 GB) | Ollama model store |
| Python venv (openWakeWord 0.6.0, ONNX Runtime 1.32, NumPy, SciPy, scikit-learn; 216 MB) | `~/.jarvis-m5/venv` |
| openWakeWord ONNX models (5.5 MB) | `~/.jarvis-m5/models/oww` |
| Sidecar script copy | `~/.jarvis-m5/sidecar/jarvis_audio.py` |
| App data folder | `~/Library/Application Support/JarvisM5/` |

Nothing was removed. No existing model, configuration or project was modified. No global packages were installed. No service is exposed beyond 127.0.0.1.

## Git checkpoints

See `git log`.
