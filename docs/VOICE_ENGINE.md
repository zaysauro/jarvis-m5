# Voice engine

## Pipeline (Phase 3)

```
Microphone ──► LiveAudio (one AVAudioEngine)
                 │  16 kHz mono, 80 ms chunks; 10 s history buffer
                 ├──► Audio sidecar (Python, stdin/stdout, no network)
                 │       Silero VAD on every chunk ──► speech probability
                 │       openWakeWord "hey jarvis", only while VAD hears speech
                 │       ──► wake event (score)
                 └──► utterance recorder (with 0.4 s pre-roll)

wake / ⌥⌘J ──► listening ──► Silero says the turn ended (0.8–1.1 s of quiet)
          ──► whisper-server (Whisper large-v3-turbo, Metal, 127.0.0.1)
          ──► strip "Hey Jarvis" ──► model (streamed)
          ──► SentenceChunker ──► StreamingSpeaker (AVSpeechSynthesizer → buffers
              → player node on the same engine) ──► follow-up window (4 s) ──► idle
```

### Components

| Part | File | Notes |
|---|---|---|
| Continuous audio | `LiveAudio.swift` | Mic tap, resampling to 16 kHz, 1280-sample chunks, history buffer, recording, playback node; restarts after audio device changes |
| Sidecar supervisor | `AudioSidecar.swift` | Starts `macos/Sidecar/jarvis_audio.py` with the venv Python; restarts it with backoff (up to 5 times); events as JSON lines |
| Sidecar | `macos/Sidecar/jarvis_audio.py` | Silero VAD + openWakeWord ONNX; single-threaded ONNX Runtime; the wake model runs only around speech, replaying the last 1.6 s of audio when speech starts |
| Streaming speech | `LiveAudio.swift` (`StreamingSpeaker`) | Synthesizes the next sentence while the previous one plays; `stop()` is immediate |
| Text helpers | `SpeechText.swift` | `SentenceChunker` (streamed text → sentences, markdown removed), `WakePhrase` (fuzzy match, strips the wake phrase) |
| Turn logic | `macos/Sources/JarvisM5/Controller.swift` | States, wake, barge-in, follow-up, phrase spotting |

### Wake modes

| `wakeEngine` / phrase | How it works | Cost |
|---|---|---|
| `auto` + "Hey Jarvis" (default) | openWakeWord pretrained `hey_jarvis_v0.1` (threshold 0.5) | ~1.2% CPU, 142 MB |
| `auto` + any other phrase, or `whisper` | Silero finds short speech segments (≤ 8 s); each is transcribed by Whisper and fuzzy-matched against the phrase. "Ei Jarvis, abra as notas" in one breath runs the command directly. | Same idle cost, plus one Whisper pass (~0.8 s of GPU) per segment of speech in the room |

The pretrained model is trained on English speech. In tests it caught "Hey Jarvis" from English voices (0.97, 0.78) and from two of three Brazilian voices (0.81, 0.85), but **not "Ei Jarvis"**. For a Portuguese phrase, set `"wakePhrase": "Ei Jarvis"`.

### Turn management

- **End of turn:** the speech probability starts the turn at ≥ 0.5; ≥ 0.3 keeps it going; `silenceSeconds` of quiet ends it. Without the sidecar, an energy detector takes over.
- **Follow-up:** after answering, JARVIS listens for `followUpSeconds` (4 s) without the wake phrase, then returns to idle.
- **Barge-in:** "Hey Jarvis" or ⌥⌘J while it speaks stops the speech at once and listens. Streaming stops too: the turn's task is cancelled.
- **Earcon:** a soft "Tink" when it starts listening (`earcon`).

### Echo handling

`echoCancellation: true` turns on Apple voice processing for the microphone. JARVIS's voice is played through the same engine, so it can be subtracted from the mic.

**On this Mac it is not available:** with the default output on the SAMSUNG display over HDMI, voice processing fails to initialize the output (error −10875). A minimal stand-alone test confirmed this: input-only works, and any output fails. The app then falls back to a **software guard**:
- While speaking, a wake needs a score ≥ 0.85.
- The follow-up window opens 0.35 s after speech ends, with no pre-roll.

Output through the MacBook speakers or headphones will probably allow hardware cancellation. This is untested because changing the output device is your call.

## Measurements (M5, 24 GB; Low Power Mode on, GPU shared with another local model)

| Measurement | Result |
|---|---|
| Wake detection, synthesized "Hey Jarvis" | 0.97 / 0.78 (English voices), 0.81 / 0.85 (pt-BR voices Eddy, Reed); Luciana: not detected |
| False wakes | none on a pt-BR sentence, 3 s of silence, 12 s of pt-BR speech in the app |
| Silero VAD | silence ≤ 0.06, speech 1.00 |
| Sidecar CPU | 7–8% before gating → 1.2–2.0% with VAD gating (silent room) |
| Idle, always-on | app 0.5% / 33 MB, sidecar 1.2% / 142 MB, whisper-server 0.2% |
| Wake → listening | ~0.1–0.2 s after the phrase ends |
| Transcription, warm | 0.75–0.84 s per utterance (3.2 s on the first call after start-up) |
| Streaming speech | first sentence spoken ~3 s before the 9b model finished generating |
| End of speech → first audio, command (2b) | 4.5–6.4 s under contention; the model was 2.0–2.9 s of it |
| Barge-in | speech stopped and listening ~1.4 s after "Hey Jarvis" began (≈0.2 s after it ended) |

## Testing without a microphone

Launch with `open --env JARVIS_DEBUG_INJECT=1 "build/JARVIS M5.app"` and post the local notification `com.jarvism5.inject` with userInfo `text` = path to a 16 kHz mono WAV file. The file goes through exactly the mic's path at real-time speed, with the real mic muted meanwhile. This hook is not registered in normal launches.

## Setup

```bash
./macos/scripts/setup-voice.sh
```
It creates `~/.jarvis-m5/venv` (openWakeWord, ONNX Runtime, NumPy), downloads the four ONNX models (~5.5 MB) from openWakeWord's GitHub release v0.5.1 and the Whisper model, and copies the sidecar script. Nothing is installed globally.

## Licenses

openWakeWord code is Apache-2.0; its **pretrained models (including hey_jarvis) are CC BY-NC-SA 4.0**: fine for personal use, not for commercial distribution. Silero VAD is MIT. whisper.cpp is MIT; Whisper weights are MIT.

## Still open

| Item | Plan |
|---|---|
| Hardware echo cancellation on HDMI output | Try `AVAudioEngine` with an explicit aggregate device, or play TTS through the built-in speakers when JARVIS talks |
| Custom-trained "Ei Jarvis" openWakeWord model | Train with openWakeWord's synthetic-data pipeline (Piper pt-BR voices); would replace Whisper spotting |
| Kokoro (MLX Audio) voices | Optional natural pt-BR voice in the sidecar; measure latency against AVSpeechSynthesizer |
| STT alternatives | Benchmark Parakeet-MLX and Apple SpeechAnalyzer against Whisper turbo on pt-BR |
| Speaker verification | Only react to the owner's voice |
