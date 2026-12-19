# JARVIS M5

A local-first, JARVIS-style personal voice assistant that speaks Brazilian Portuguese. It wakes on “Hey Jarvis”, understands you with Whisper, thinks with local models through Ollama, acts on your computer, remembers what matters in SQLite, and answers out loud while it is still thinking. No cloud and no API keys are needed.

*Assistente de voz pessoal, local e em português do Brasil, para Mac e Windows.*

| | macOS | Windows |
|---|---|---|
| Code | [`macos/`](macos) (Swift, SwiftUI/AppKit) | [`windows/`](windows) (Python port) |
| Lives in | menu bar + floating panel | system tray + floating panel |
| Shortcut | ⌥⌘J | Ctrl+Alt+J |
| Speech recognition | whisper.cpp (Metal) | faster-whisper (CUDA or CPU) |
| Voice | neural Kokoro voice via MLX (pt-BR + English), system voice as fallback | SAPI voices (Maria / Daniel) |
| Look | glass panel with live orb, aurora and particles; minimizes to an island at the top of the screen | animated orb; island at the top of the screen (acrylic blur with `pywinstyles`) |
| Wake word + VAD | openWakeWord + Silero (sidecar) | openWakeWord + Silero (in process) |
| Install | [macos/README.md](macos/README.md) | [windows/README.md](windows/README.md) |
| Tested by | real use on an M5 MacBook (voice via injected audio) | unit/integration tests on macOS + Windows CI; not yet used on a real Windows PC |

## What it can do today

- “Hey Jarvis, abra a calculadora” → opens the app and confirms out loud
- Streaming answers: the first sentence is spoken while the rest is still being generated
- Follow-up questions without repeating the wake word; interrupt it by saying “Hey Jarvis”
- Long-term memory: “Lembre que eu prefiro respostas curtas”, “Como eu prefiro as respostas?”
- System status, volume, list/close apps (closing and forgetting always ask first; everything is audited)
- Routing: short commands go to `qwen3.5:2b`, everything else to `qwen3.5:9b`
- Real actions: open websites (“abra o YouTube”), searches in the browser (Google, YouTube, Maps), browser tabs (list, new, switch, close in Safari/Chrome/Brave/Edge/Arc), folders and files, Shortcuts, and terminal commands (each command is confirmed)
- Never claims an action it did not do: replies to action requests are checked before they are spoken; a “done” without a tool that ran is sent back to the model, and if it still has no tool it says it cannot
- Daily briefing the first time you use it each day (launch, Mac wake or opening the panel): weather, stocks you follow (up/down only, never advice), today's calendar and reminders, unread e-mail summary and news
- Calendar and Reminders (EventKit: iCloud, Google, Exchange calendars already on the Mac): read, create events (confirmed) and reminders; spoken heads-up 10 minutes before each event
- Research: web search and page reading; news/social feeds (RSS: news sites, YouTube, Bluesky, Mastodon); read-only Gmail over IMAP with an app password in the Keychain
- MCP client: connect tools from other projects through `mcp.json` (same format as Claude Desktop); MCP actions ask first unless listed in `autoApprove`

Windows has websites, searches, weather, stocks, the briefing (weather + stocks) and the action check; calendar, reminders, Gmail, feeds, MCP and browser tabs are Mac-only for now.

## Documentation

- [ARCHITECTURE.md](ARCHITECTURE.md): components, data flow, Mac ↔ Windows module map
- [SECURITY.md](SECURITY.md): approvals, audit log, local-only services
- [ROADMAP.md](ROADMAP.md): phases 1–10
- [docs/VOICE_ENGINE.md](docs/VOICE_ENGINE.md), [docs/MEMORY_ENGINE.md](docs/MEMORY_ENGINE.md), [docs/MODEL_CONFIGURATION.md](docs/MODEL_CONFIGURATION.md), [docs/MACOS_INTEGRATION.md](docs/MACOS_INTEGRATION.md)
- [docs/PROJECT_STATUS.md](docs/PROJECT_STATUS.md): what is verified, measurements, known issues
- [docs/RESEARCH.md](docs/RESEARCH.md): study of open-source JARVIS projects

## Third-party models

openWakeWord's pretrained models (including `hey_jarvis`) are CC BY-NC-SA 4.0: fine for personal use, not for commercial distribution. Whisper weights and whisper.cpp are MIT, Silero VAD is MIT. Models are downloaded by the setup scripts; none are stored in this repository.
