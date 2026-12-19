# macOS integration

## App shell

- `NSApplication` with `.accessory` activation policy and `LSUIElement`: menu bar only, no Dock icon.
- `NSStatusItem` whose SF Symbol icon and tooltip show the current state; menu: show panel, talk, stop speaking, open data folder, quit.
- `FloatingPanel` (`NSPanel`, `.nonactivatingPanel`, `.floating`, `canJoinAllSpaces`, `fullScreenAuxiliary`): appears over any app and Space without stealing focus. Esc hides it.
- Global hotkey ⌥⌘J via Carbon `RegisterEventHotKey`: no Accessibility or Input Monitoring permission needed.
- Bundle: `macos/scripts/build-app.sh` builds release, writes `Info.plist` (mic and Apple Events usage strings in Portuguese), and signs (ad hoc, or with your development certificate) with a stable identifier `com.jarvism5.app` so the mic grant persists across rebuilds.

## Tools available now

| Tool | API | Notes |
|---|---|---|
| `open_app` | `NSWorkspace.openApplication` | Name lookup: Portuguese aliases (calculadora → Calculator, notas → Notes, ajustes → System Settings, ...), localized display names, prefix and contains match across the standard app folders, then Spotlight (`mdfind`) |
| `quit_app` | `NSRunningApplication.terminate()` | Needs confirmation; never force-quits |
| `list_running_apps` | `NSWorkspace.runningApplications` | Regular apps only |
| `system_status` | `pmset -g batt`, volume resource values, `ProcessInfo` | Date/time (pt-BR), battery, free storage, RAM |
| `set_volume` | `osascript set volume output volume` | 0–100 |

## Permissions

| Permission | Needed for | Status |
|---|---|---|
| Microphone | voice input | Asked on first listen (standard prompt); granted on this Mac |
| Accessibility | reading UI, pressing buttons, typing (phase 6) | not requested yet |
| Automation (Apple Events) | AppleScript control of specific apps (phase 6) | usage string present; not used yet |
| Screen Recording | screen understanding (phase 7) | not requested yet |

The app never changes these settings itself. A permission center (phase 6) will show their status and open the right System Settings pane.

## Local automation hooks

Other processes running as this user can post distributed notifications:

| Name | userInfo | Effect |
|---|---|---|
| `com.jarvism5.talk` | — | Same as the hotkey |
| `com.jarvism5.ask` | `text` | Same as typing a request in the panel |
| `com.jarvism5.snapshot` | — | Writes `panel.png` (the panel rendered by itself; no Screen Recording needed) |

The app also writes `state.json` on every state change: state, panel visibility, hotkey registration, last 12 history lines.

## Phase 6 plan

AXUIElement tools (focused app/window, element tree by role/label, press, set value), window switching, clipboard (with confirmation to read), ScreenCaptureKit screenshots, AppleScript/Shortcuts runner with an allowlist, approved terminal commands, display info.
