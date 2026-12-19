# Security

## Model

JARVIS acts on the user's Mac, so the language model is treated as **untrusted**: it proposes actions, and Swift code decides whether they run.

## Controls in place

| Control | Where | What it does |
|---|---|---|
| Tool allowlist | `ToolRegistry.execute` | Only registered tools run. Unknown tool names are refused and logged. |
| Risk levels | `ToolRisk` (`safe`, `confirm`) | `confirm` tools always ask the user before running. |
| Native approval | `Controller.askApproval` (NSAlert) / CLI prompt | The user answers in a system dialog. The model's text cannot approve. A refusal goes back to the model as a failed result. |
| Audit log | `audit.jsonl` (mode 600) | Every approval request, decision and tool run, with arguments, result, duration and timestamp. |
| Local storage | `~/Library/Application Support/JarvisM5` (mode 700), `memory.sqlite` (mode 600) | Memory, history and audit stay on disk, readable only by the user. |
| Keychain | `Keychain.swift` | API keys for optional cloud providers live in the login Keychain (`WhenUnlockedThisDeviceOnly`). The config holds only the Keychain item name. Keys go in the HTTP header and never into prompts. |
| Loopback only | whisper-server `--host 127.0.0.1`, Ollama default | No service is exposed to the network. |
| No permission bypass | Hotkey via Carbon (needs no permission); mic via the standard TCC prompt | The app never edits TCC or security settings and never asks for more than it uses. |
| Graceful quit only | `QuitAppTool` uses `terminate()`, never force-quit | Apps can still prompt to save. |
| Temporary audio | `tmp/utterance.wav` and `tmp/spot.wav` deleted after transcription; the 10 s history buffer is RAM only | Voice recordings are not kept. |
| Always-on mic is visible and switchable | macOS shows the orange mic indicator; menu/panel toggle turns listening off (mic closed when idle) | You always know when it is listening. |
| Sidecar isolation | `python -I`, audio in on stdin, events out on stdout, no network, no file writes; exits when the app's pipe closes | The Python process can do nothing but classify audio. |
| No orphan servers | whisper-server runs under a shell watchdog that stops it if the app dies; SIGTERM quits the app cleanly | No local server outlives the app. |

### Current tools and risk

| Tool | Risk |
|---|---|
| open_app, list_running_apps, system_status, set_volume, remember, recall, correct_memory | safe |
| quit_app, forget | confirm |

## Policy for future tools (to implement with each phase)

These always need confirmation: deleting or moving files outside a sandbox folder, sending messages or email, purchases, publishing, changes to production systems, privileged commands (sudo, launchctl, system settings), running shell commands or AppleScript not on an allowlist, and anything touching credentials.

Planned additions:
- Per-tool "Allow once / always for this session / never" (pattern from opendex `permissions.ts`), with auto-deny after a timeout
- Hash-chained audit log (pattern from OpenJarvis `security/audit.py`)
- A permission center showing the status of Microphone, Accessibility, Automation and Screen Recording, with links to System Settings
- Prompt-injection hygiene for screen/web content: content read from screens, files or pages goes to the model marked as data and can never approve a `confirm` tool

## Local diagnostic triggers

`com.jarvism5.inject` (play a WAV file as if spoken) is registered only when the app is launched with `JARVIS_DEBUG_INJECT=1`.

`com.jarvism5.talk`, `com.jarvism5.ask` and `com.jarvism5.snapshot` are distributed notifications and can be posted by any process running as this user. `ask` runs the same path as typing in the panel, so `confirm` tools still need the dialog. Treat them as equivalent to the user typing. A later version will make them opt-in in Settings.

## Reporting

This is a personal project. Record issues in docs/PROJECT_STATUS.md.
