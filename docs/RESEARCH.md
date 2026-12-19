# Reference Repository Research

Research date: 2026-12-18. Method: `gh api` for metadata and shallow `git clone --depth 1`
(blob-filtered for the two large repos) into a scratch directory. Code was read only; no
dependency was installed and no code from these repos was executed.

Target project: JARVIS M5, a local-first voice assistant as a native SwiftUI menu bar app on
Apple Silicon M5 / 24 GB. Swift core, Python only where justified, Ollama + MLX local LLMs,
SQLite memory, Brazilian Portuguese (pt-BR) by default, MIT license.

All five repositories exist and are public.

| Repo | Primary language | License (SPDX) | Stars | Last push | Tracked files | Tests |
|---|---|---|---|---|---|---|
| tbckdev/PersonalJarvis | Python + TS/React | Apache-2.0 (MIT up to v1.6.0) | 25 | 2026-10-10 (v3.1.1) | ~11,200 | ~2,565 test files |
| bertrandmbanwi/Jarvis | Python + Next.js | MIT | 49 | 2026-10-03 | 253 | 40 test files, CI |
| wassgha/opendex | TypeScript (Electron) | MIT | 83 | 2026-09-18 (v1.1.14) | ~150 (src) | none (smoke scripts only) |
| BatmanOnTop/jarvis | Python + Swift | MIT | 3 | 2026-09-16 (single initial commit) | 55 | none (`brain/verify.sh` load check) |
| open-jarvis/OpenJarvis | Python + Rust + TS (Tauri) | Apache-2.0 | 22,652 | 2026-12-18 | ~2,240 | ~681 test files |

---

## 1. BatmanOnTop/jarvis (MIT) — closest architectural match

**Stack.** Native Swift menu bar app (`app/Sources/*.swift`, ~1,480 lines, AppKit `NSStatusItem`
plus a `WKWebView` dropdown panel) supervising a Python "brain" child process (`brain/jarvis/`,
~8,900 lines). The brain exposes an aiohttp HTTP+WebSocket API bound to `127.0.0.1:8765`.

**Pipeline (audio → STT → LLM → tools → TTS).**
- `audio.py`: `sounddevice` 16 kHz, 80 ms frames.
- `listener.py`: dedicated thread; openWakeWord "hey jarvis" + Silero VAD (ONNX, single
  thread). During TTS only the wake word runs (no AEC), which gives barge-in by wake word.
  Settle delay after speaking, then a follow-up window without the wake word.
- `stt.py`: Parakeet TDT 0.6B v3 via `parakeet-mlx` (optional `mlx_whisper` fallback). All
  MLX work pinned to one single-worker executor (MLX streams are thread-bound). Junk-transcript
  filter (`JUNK` set).
- `core.py` (1,430 lines): normalises the command, then a **regex fast path** that skips the LLM
  for volume/media/open/quit/battery/lock/dark mode etc. (<0.5 s), else the LLM tool loop.
- `llm.py`: Ollama `/api/chat` streaming with tool calls, `qwen3:4b-instruct` default. Keeps the
  system prompt and tool schemas byte-identical across turns so Ollama's prefix KV cache is
  reused; preloads the model on wake word; recovers `<tool_call>` JSON narrated as text.
- `tts.py`: Kokoro 82M via `kokoro-onnx`, sentence queue worker so speech starts before the
  reply finishes; generation counter to discard stale audio on interrupt.

**macOS control.** `sysutil.osascript()` (AppleScript via `/usr/bin/osascript`) for apps,
volume, dark mode, Finder Trash, Reminders/Calendar/Notes/Messages, Chrome (JS via Apple
Events). `tools/input.py` uses PyObjC Quartz `CGEventCreateKeyboardEvent` /
`CGEventKeyboardSetUnicodeString` and checks `AXIsProcessTrusted()`. `tools/screen.py` uses
`screencapture` and Apple Vision (PyObjC) for OCR. Coordinates-based clicking is gated by a
confirm. Permissions are attributed to the Swift app because the brain is its child process
(`app/Sources/Permissions.swift`, `BrainSupervisor.swift`).

**Memory.** SQLite `~/.jarvis/jarvis.db` (`memory.py`): tables `facts`, `turns`, `schedule`,
`kv`. `learning.py`: `lessons`, `episodes`, `skills`, `tool_stats` — corrections ("that's
wrong") become one-line rules; repeated requests become instant shortcuts. No embeddings.

**Agents/tools.** Home-grown `@tool` decorator registry (`tools/__init__.py`) with `risk=`
callbacks for confirmation, `ack=` spoken acknowledgements, `SPEAKABLE_RESULT` set to skip the
second LLM round. ~30 tools. `tools/claudecode.py` hands long jobs to Claude Code CLI;
`tools/self_edit.py` + `scripts/self_edit_guard.sh` do git-checkpointed self-modification with
rollback.

**Hotkey.** `app/Sources/HotKey.swift`: Carbon `RegisterEventHotKey` (no Accessibility/TCC grant
needed), ⌘\ default.

**Quality/maturity.** Single commit, 3 stars, no unit tests. The code is compact, well
commented and opinionated about latency. English only (regexes and wake normalisation are
English).

**Worth borrowing (MIT, compatible).**
- `app/Sources/HotKey.swift` — Carbon hotkey without TCC.
- `app/Sources/BrainSupervisor.swift` — child-process supervision and restart (pattern for an
  optional Python sidecar).
- `app/Sources/Permissions.swift` — TCC status checks and deep links to System Settings.
- `brain/jarvis/llm.py` — Ollama prefix-cache discipline, warm-up on wake, `<tool_call>` recovery.
- `brain/jarvis/listener.py` — turn-taking state machine without AEC.
- `brain/jarvis/tools/__init__.py` — tool spec shape (`risk`, `ack`, flat params for small models).
- `brain/jarvis/core.py` fast-path concept (re-written for pt-BR).
- `brain/jarvis/learning.py` — correction → lesson table idea.

---

## 2. bertrandmbanwi/Jarvis (MIT)

**Stack.** Python FastAPI backend (`jarvis/core/server.py`, binds `127.0.0.1` by default),
Next.js + Three.js UI (`jarvis/ui/jarvis-ui`), a Swift desktop overlay
(`desktop-overlay/JarvisOverlay.swift`, a draggable transparent `WKWebView` window), Chrome
extension, iMessage/Telegram channels, MCP server and client.

**Pipeline.** `voice/listener.py`: PyAudio, openWakeWord (`hey_jarvis`, threshold 0.7), STT
auto-selects Moonshine ONNX → faster-whisper → openai-whisper. `voice/vad.py` uses
faster-whisper's Silero VAD. `core/local_router.py`: deterministic local routing for cheap
actions plus an STT-noise rejector (`is_probable_noise`). `core/llm.py`: three tiers
(`fast`/`brain`/`deep`) across cloud providers (default `LLM_PROVIDER=openai`, also Anthropic)
with Ollama as local fallback and a cost mode that downgrades tiers. `core/providers/apple_fm.py`
+ `native/apple_fm.swift`: a tiny Swift CLI around Apple's FoundationModels
(`SystemLanguageModel`), JSON over stdin/stdout, streaming deltas. `voice/speaker.py`: Kokoro
(`kokoro` PyTorch `KPipeline`) → Edge TTS (cloud) → macOS `say`.

**macOS control.** `tools/mac_control.py` via `osascript`; `tools/screen.py` via `screencapture`
+ Vision `VNRecognizeTextRequest` (PyObjC) with tesseract fallback; Playwright browser agent.

**Memory.** SQLite (`memory/sqlite_store.py`: memories/tasks/notes; `conversation_store.py`),
`facts.py`, `preferences.py`, plus ChromaDB vector store (`memory/store.py`).

**Agents.** Planner/executor/coordinator/QA agent (`jarvis/agent/`), a 2,550-line tool schema
file, `tools/coding_agent.py` that delegates to Codex or Claude Code CLI. Server-side confirmation
via `ContextVar` (`core/confirmation.py`) so the model cannot self-confirm high-risk tools.

**Quality/maturity.** 49 stars, CI workflow, ruff/mypy/bandit, 40 test files, evals
(`evals/golden_cases.yml`). Cloud-first by default; voice stack uses PyAudio + PyTorch.

**Worth borrowing (MIT).**
- `jarvis/native/apple_fm.swift` — minimal FoundationModels wrapper; in our Swift app this becomes
  an in-process `LLMProvider` instead of a CLI.
- `jarvis/core/confirmation.py` — "confirmation is granted by trusted code, never by a model flag".
- `jarvis/core/local_router.py` — `is_probable_noise` heuristics.
- `jarvis/tools/coding_agent.py` — CLI discovery for `codex` / `claude` binaries.
- `evals/golden_cases.yml` + `scripts/run_evals.py` — golden-case eval pattern for routing.

---

## 3. wassgha/opendex (MIT)

**Stack.** Electron 42 + React + Vercel AI SDK v6 + zod, TypeScript. Main process
(`src/main/`), renderer with themes (Jarvis HUD, Talking Dot, Typing Cursor), skills as
declarative tool bundles (`src/skills/*`). "Notch mode" compact bar, ⌥Space hotkey.

**Pipeline.** Runs in the renderer (`src/renderer/src/lib/dex/`): wake via Vosk (`vosk-browser`),
Web Speech or push-to-talk; STT via Whisper in `@huggingface/transformers` (WebGPU → WASM),
Vosk, or OpenAI; LLM via AI SDK (OpenAI, Anthropic, xAI, Vercel Gateway) or Apple Intelligence
(`@meridius-labs/apple-on-device-ai`); TTS via ElevenLabs or system voices
(`speechSynthesis`), FIFO sentence queue (`tts-player.ts`). Also realtime voice mode (OpenAI
Realtime / xAI) in `src/main/agent/realtime/`. No Ollama provider found.

**macOS control.** `src/skills/open/skill.ts` (`open` / `shell.openExternal`);
`src/skills/computer/skill.ts` uses nut.js (`@nut-tree-fork/nut-js`) for mouse/keyboard plus
screenshots (`screen-capture.ts`), mapping model image coordinates to screen coordinates,
frame-diff to tell the model "no visible change". Accessibility preflight via
`systemPreferences.isTrustedAccessibilityClient`.

**Memory.** None (no SQLite or memory module found); only config store.

**Permissions.** `src/main/agent/permissions.ts`: Allow once / Always / Deny / Never per skill,
"allow once" scoped to one command's tool loop, 120 s auto-deny timeout, always-on-top prompt
window. API keys encrypted with OS keychain (Electron `safeStorage`).

**Quality/maturity.** 83 stars, releases with auto-update, typed, but no tests. Electron is heavy
for a menu bar agent (idle memory and CPU).

**Worth borrowing (MIT).**
- `src/main/agent/permissions.ts` — the permission decision model and timeout.
- `src/skills/computer/skill.ts` + `screen-capture.ts` — coordinate mapping, stable-frame capture,
  frame-diff feedback for a vision-driven computer-use loop.
- Theme/state concept: UI reacts to mic level and agent state.

---

## 4. open-jarvis/OpenJarvis (Apache-2.0) — framework, not an assistant app

**Stack.** Stanford research framework: Python package `src/openjarvis` (agents, engine,
memory, tools, learning, evals, security, telemetry, channels, connectors, MCP, A2A), Rust
crates (`rust/crates/openjarvis-*`) via a Python bridge, Tauri desktop shell
(`frontend/src-tauri`), React frontend. CLI `jarvis`, presets (morning digest, deep research,
code assistant).

**Pipeline.** Primarily text/agent. Speech (`src/openjarvis/speech/`): STT faster-whisper,
OpenAI Whisper, Deepgram; TTS Kokoro, OpenAI, ElevenLabs, Cartesia. `voice_io.py` records until
RMS silence (no wake word, no neural VAD). Engines (`engine/`): `ollama`, `afm` (Apple
Foundation Models), `gemma_cpp`, `litellm`, `cloud`, `nim`, and OpenAI-compatible `vllm`,
`llamacpp`, `mlx` (`openai_compat_engines.py`, `mlx` → `http://localhost:8080/v1`).
`learning/routing/` has a heuristic + learned router between local and cloud models.

**macOS control.** Minimal: AppleScript in `connectors/apple_music.py` and
`channels/imessage_daemon.py`, `tools/apple_calendar.py`; browser via Playwright with AX tree
(`tools/browser_axtree.py`). No desktop Accessibility automation.

**Memory.** `memory/service.py` + `extractor.py` (LLM extracts durable facts in background) +
`store.py` (deduped, capped fact store); retrieval backends in `tools/storage/` (SQLite FTS5,
BM25, dense, FAISS, ColBERT, hybrid, knowledge graph).

**Agents.** `agents/native_react.py`, orchestrator, `loop_guard.py` (detects repeated tool
loops), `claude_code.py`, `opencode.py`, `openhands.py`, deep research, scheduler.
Security (`security/`): Merkle hash-chained SQLite audit log (`audit.py`), injection scanner,
SSRF guard, credential stripper, taint tracking, subprocess sandbox, capability policy.

**Quality/maturity.** By far the most mature: 22.6k stars, daily commits, ~681 test files,
paper and docs. Large, Python-heavy, oriented to research and evaluation (energy/latency cost
accounting) rather than low-latency voice.

**Worth borrowing (Apache-2.0: compatible with MIT if we keep the license/NOTICE text and mark
changes for any copied file; prefer re-implementing ideas).**
- `security/audit.py` — hash-chained audit log (re-implement in Swift with GRDB/SQLite).
- `agents/loop_guard.py` — loop detection heuristics.
- `memory/extractor.py` — background fact-extraction prompt and parsing/cleanup rules.
- `tools/storage/sqlite.py` — FTS5 availability check and schema.
- `engine/openai_compat_engines.py` — treating MLX (`mlx_lm.server`) as an OpenAI-compatible
  endpoint; same approach works from Swift.
- `learning/routing/complexity.py` — query-complexity heuristic for local-small vs local-large.

---

## 5. tbckdev/PersonalJarvis (Apache-2.0 since v2.0.0; MIT up to v1.6.0)

**Stack.** Very large "agent super-app" (~11k files): Python core (`jarvis/`), pywebview + React
frontend (`jarvis/ui/web`), tray, PySide6 sidecar, Agentic IDE running many coding CLIs in
terminal panes, agent "society", 3D "Jarvis Verse", marketplace, MCP servers vendored under
`mcps/`. Windows-first (many `.bat` scripts; engine measured on Windows x64), also macOS/Linux.
`TRADEMARK.md` and `NOTICE` present; bundles third-party code (hermes-agent MIT, T3 Code MIT,
Silero VAD).

**Pipeline.** Local voice engine in its own uv venv (`jarvis/voice_engine/`,
`requirements-engine.txt`): Silero VAD v6 ONNX without torch (`vad.py`) + Smart Turn endpoint
model; Parakeet TDT 0.6B v3 via `sherpa-onnx` with **speculative transcription at the first
pause** (`stt.py`, `engine.py`); clause chunker for streaming TTS (`chunker.py`, abbreviation
aware); TTS Kyutai Pocket TTS (CPU), Piper, Qwen3-TTS (CUDA; notes mlx-audio for Apple Silicon).
Wake: openWakeWord plus a custom-phrase rolling-Whisper wake detector
(`speech/rolling_whisper_wake.py`), wake verifier and normaliser. Echo guard, barge-in /
interrupt intent (`speech/echo_guard.py`, `interrupt_intent.py`). LLM: OpenAI, Anthropic,
Gemini, OpenRouter, Ollama, local servers (`jarvis/brain/`), with many gates (`cu_gate.py`,
`evidence_gate.py`, `local_action_gate.py`).

**macOS control.** `jarvis/platform/`: Accessibility geometry decoding via PyObjC
(`macos_ax.py`), CGEvent input (`self_input.py`), window capture, permissions service, screen
access; computer use with input isolation and an overlay.

**Memory.** SQLite WAL + FTS5 recall (`memory/schema.sql`, migrations), plus a Markdown wiki
memory (`memory/wiki/`), core memory, people, soul/persona, curator/consolidator.

**Agents/coding CLIs.** `jarvis/agentic_ide/` runs Claude Code, Codex, OpenCode, Kimi, Cursor CLI
etc. side by side in PTYs; missions in git worktrees with review.

**Quality/maturity.** Huge test suite and changelog (3,500 lines), but very fast-moving and very
broad; low stars (25). Too large to adopt; useful as a catalogue of solved edge cases.

**Worth borrowing (Apache-2.0 for current code; read for ideas, avoid copying, or copy from a
<=1.6.0 MIT tag only if verified).**
- `jarvis/voice_engine/engine.py` — speculative STT at first pause; one lock per model.
- `jarvis/voice_engine/chunker.py` — clause chunker (port with pt-BR abbreviations: "Sr.", "Sra.",
  "Dr.", "p. ex.", "etc.", ordinals "1º").
- `jarvis/voice_engine/vad.py` — correct Silero v6 framing (512 samples + 64 context, state (2,1,128)).
- `jarvis/memory/schema.sql` — WAL/FTS5 pragmas and message schema.
- `jarvis/speech/echo_guard.py`, `interrupt_intent.py` — barge-in heuristics.

---

## Integration matrix

| Capability | PersonalJarvis | bertrandmbanwi/Jarvis | opendex | BatmanOnTop/jarvis | OpenJarvis | Recommendation for JARVIS M5 |
|---|---|---|---|---|---|---|
| Wake word | openWakeWord + rolling-Whisper custom phrase + verifier | openWakeWord `hey_jarvis` | Vosk (browser), Web Speech, push-to-talk | openWakeWord `hey_jarvis` (+ Silero gating) | none | Phase 1: hotkey + push-to-talk. Phase 3: openWakeWord "hey jarvis" ONNX run from Swift via ONNX Runtime (or a tiny Python sidecar); verify the wake with on-device STT ("Jarvis" in transcript) to cut false positives. |
| VAD | Silero v6 ONNX + Smart Turn | Silero (via faster-whisper) | energy/frame capture | Silero ONNX (bundled with openWakeWord) | RMS threshold | Silero VAD v5/v6 ONNX in Swift (ONNX Runtime), 512-sample frames; fallback RMS endpointing; configurable end-silence (~550-700 ms). |
| STT | Parakeet TDT v3 (sherpa-onnx), speculative | Moonshine → faster-whisper → whisper | transformers.js Whisper, Vosk, OpenAI | Parakeet TDT v3 (parakeet-mlx), mlx-whisper fallback | faster-whisper, OpenAI, Deepgram | pt-BR first: Apple `SpeechAnalyzer`/`SFSpeechRecognizer` on-device (`pt-BR`, zero extra RAM, Swift-native) as default; WhisperKit / mlx-whisper large-v3-turbo as accuracy option; benchmark Parakeet v3 (multilingual, Portuguese included) against both on pt-BR samples. |
| TTS | Pocket TTS, Piper, Qwen3-TTS, ElevenLabs | Kokoro → Edge TTS → `say` | ElevenLabs, system voice | Kokoro-onnx, sentence streaming | Kokoro, OpenAI, ElevenLabs, Cartesia | `AVSpeechSynthesizer` with a pt-BR premium/enhanced voice as default (native, streaming by sentence); Kokoro (has pt-BR voices) or Piper pt_BR as optional higher-quality local voice. Clause chunker in Swift. |
| LLM routing | many cloud + Ollama, gates | fast/brain/deep tiers, cloud-first, Ollama fallback, Apple FM | AI SDK cloud + Apple FM | regex fast path → Ollama qwen3:4b | registry of engines (Ollama, AFM, MLX, vLLM...), learned router | Swift `LLMProvider` protocol: Ollama (`/api/chat`, tools, streaming) default; MLX via `mlx_lm.server` OpenAI-compatible endpoint; Apple FoundationModels optional. Deterministic pt-BR intent fast path before any LLM. Small model (Qwen3 4B class) for commands, larger (8-14B) for reasoning, one resident at a time. |
| Memory | SQLite WAL/FTS5 + Markdown wiki | SQLite + ChromaDB | none | SQLite facts/turns/kv + lessons/skills | fact extractor + FTS5/BM25/dense/hybrid | SQLite (GRDB or SQLite3 C API) in `~/Library/Application Support/JARVIS`: `preferences`, `facts`, `turns`, FTS5 index; explicit "lembre que..." writes first; background LLM fact extraction later; embeddings only in Phase 5+. |
| macOS control | PyObjC AX + CGEvent + window capture | osascript + Vision OCR + Playwright | nut.js mouse/keyboard + screenshots | osascript + Quartz CGEvent + Vision OCR | AppleScript connectors only | Swift-native: `NSWorkspace` to open apps (no permission needed), `NSAppleScript`/ScriptingBridge for app automation, `AXUIElement` for UI, `CGEvent` for input, all behind a risk-level + confirmation gate. Coordinates only as last resort. |
| Vision | screen/window capture, appshots | Vision OCR | screenshot + vision model computer-use | screencapture + Vision OCR | image tool | ScreenCaptureKit + Vision `VNRecognizeTextRequest` (pt-BR) locally; local VLM (e.g. Qwen2.5-VL via Ollama/MLX) on demand only. |
| Agents / coding CLIs | Agentic IDE, many CLIs in PTYs, worktrees | Codex/Claude Code delegation, planner/executor | none | Claude Code hand-off, self-edit with rollback | ReAct, orchestrator, loop guard, Claude Code/OpenCode/OpenHands | Phase 8: `Process`-based adapters for `claude`, `codex`, etc. with CLI discovery, working-dir allowlist, timeout, explicit confirmation; borrow loop-guard idea. |
| UI | pywebview/React, tray, pets, 3D | Next.js/Three.js web UI + Swift overlay | Electron themes, notch bar | Swift NSStatusItem + WKWebView panel | Tauri + React, CLI | SwiftUI `MenuBarExtra` (window style) with state indicator (idle/listening/thinking/speaking/error), Carbon global hotkey, settings window. No web stack needed. |

---

## What we adopt

1. **BatmanOnTop's overall shape** (menu bar app, local-only, Ollama tool calling, Kokoro/Parakeet
   class models, SQLite memory, 127.0.0.1-only API) — but with the core moved into Swift.
2. **Carbon `RegisterEventHotKey`** for the global shortcut (no Accessibility grant needed).
3. **Deterministic fast path before the LLM** (BatmanOnTop `core.py`, bertrand `local_router.py`),
   rewritten for pt-BR ("abre o Safari", "fecha o Spotify", "aumenta o volume").
4. **Ollama latency discipline**: stable system prompt + tool schema for prefix KV reuse, warm-up
   on wake/hotkey, `keep_alive`, recover narrated tool calls.
5. **Sentence/clause-streamed TTS** with a generation counter for instant interruption.
6. **Trusted-code confirmation** (bertrand `confirmation.py`) and **Allow once / Always / Never**
   per tool (opendex `permissions.ts`), plus a **hash-chained audit log** (OpenJarvis
   `security/audit.py`) — re-implemented in Swift.
7. **Speculative STT at first pause** and **Silero framing details** (PersonalJarvis
   `voice_engine`) when we add hands-free mode.
8. **Provider registry with OpenAI-compatible MLX endpoint** (OpenJarvis `engine/`).
9. **Correction → lesson memory** (BatmanOnTop `learning.py`) as a later Phase 5 feature.

## What we reject, and why

1. **Electron (opendex), pywebview/Tauri/Next.js UIs (PersonalJarvis, OpenJarvis, bertrand)** —
   heavy idle RAM/CPU; requirement is native SwiftUI.
2. **Cloud-first LLM defaults and cloud TTS/STT** (bertrand default `openai`, Edge TTS, ElevenLabs,
   OpenAI Realtime) — violates local-first; at most an explicit opt-in later.
3. **Python as the core runtime** (all five) — only justified for models without good Swift
   bindings (e.g. openWakeWord, Kokoro) as an optional supervised sidecar.
4. **ChromaDB / FAISS / ColBERT** for Phase 5 v1 — SQLite + FTS5 suffices for preferences and
   facts; add embeddings only when measured necessary.
5. **Adopting PersonalJarvis or OpenJarvis wholesale** — far too large, Python/Windows-oriented
   (PersonalJarvis) or research-oriented (OpenJarvis); we take patterns, not the codebase.
6. **Self-editing code (BatmanOnTop `self_edit.py`)** — out of scope and a security risk for M1.
7. **English-only regexes and wake normalisation** — must be re-authored for pt-BR.
8. **Rolling-Whisper always-on wake** (PersonalJarvis) — continuous GPU load conflicts with the
   low-idle-CPU requirement; use a small wake model and verify with STT afterwards.

## License notes for an MIT project

- **MIT repos (BatmanOnTop, bertrandmbanwi, opendex):** code may be copied; keep each original
  copyright + permission notice (e.g. in `THIRD_PARTY_NOTICES.md` and file headers).
- **Apache-2.0 repos (OpenJarvis, PersonalJarvis >= 2.0.0):** compatible to include in an MIT
  project, but copied files must keep the Apache license text, retain NOTICE attributions (both
  repos ship a `NOTICE`/attribution), and state changes; Apache adds a patent-termination clause.
  Simplest path: re-implement ideas rather than copy code. PersonalJarvis also has `TRADEMARK.md`;
  do not reuse its names or logos.
- **Model licenses are separate from code:** openWakeWord pretrained models are CC BY-NC-SA 4.0
  (non-commercial) per its upstream project; Kokoro weights are Apache-2.0; Parakeet v3 is
  CC-BY-4.0; Silero VAD is MIT; Piper voices vary per voice. Record each in
  `docs/MODEL_CONFIGURATION.md`. (These model-license points come from upstream projects, not from
  the five repos' code, and should be re-verified before distribution.)
- **"Jarvis"/Marvel naming:** several repos carry no-affiliation trademark notes; consider the same
  disclaimer.
