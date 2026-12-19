# Model configuration

Configuration lives in `~/Library/Application Support/JarvisM5/config.json`. The app writes the defaults on first run and never overwrites an existing file. Missing keys fall back to defaults. Restart the app after editing.

## Defaults

```json
{
  "language": "pt-BR",
  "assistantName": "Jarvis",
  "wakePhrase": "Hey Jarvis",
  "ollamaURL": "http://127.0.0.1:11434",
  "mainModel": "qwen3.5:9b",
  "fastModel": "qwen3.5:2b",
  "keepAlive": "15m",
  "openAICompatibleURL": "",
  "openAICompatibleModel": "",
  "openAICompatibleKeychainItem": "",
  "whisperModelPath": "~/.jarvis-m5/models/ggml-large-v3-turbo-q5_0.bin",
  "whisperServerPort": 18178,
  "voiceIdentifier": "",
  "speechRate": 0.52,
  "silenceSeconds": 1.1,
  "maxRecordingSeconds": 20,
  "maxInitialSilenceSeconds": 6,
  "maxConversationTurns": 12,
  "wakeWordEnabled": true,
  "wakeEngine": "auto",
  "wakeThreshold": 0.5,
  "followUpSeconds": 4,
  "echoCancellation": true,
  "streamingSpeech": true,
  "earcon": true,
  "sidecarPython": "~/.jarvis-m5/venv/bin/python",
  "wakeModelsDirectory": "~/.jarvis-m5/models/oww"
}
```
(Paths are stored expanded. Voice keys are described in [VOICE_ENGINE.md](VOICE_ENGINE.md). `streamingSpeech` makes the model stream and JARVIS speak each sentence as it completes.)

## Routing

`ModelRouter.classify`: after dropping "Jarvis", "ei", "ok", "por favor", a request of at most 12 words that starts with a command verb (abra, feche, aumente, diminua, ajuste, coloque, liste, mostre, inicie, ...) is **simple** and goes to `fastModel`. Everything else goes to `mainModel`. If `fastModel` is empty or not installed, `mainModel` handles everything.

Why: in testing, `qwen3.5:2b` called tools correctly and quickly (≈1.4–1.8 s warm) but misread memory facts ("Qual é o meu apelido?" → spoke as if the nickname were its own). `qwen3.5:9b` answered correctly ("Seu apelido é Chefe.").

Check a phrase: `build/jarvisctl route "abra o Safari"`.

## Measured latency (warm, M5)

| Request | Model | LLM time | End to end (CLI) |
|---|---|---|---|
| "Abra as Notas." (tool + answer, 2 calls) | 2b | 1.69 s | 2.53 s |
| "Qual é o meu apelido?" (recall + answer) | 2b | 1.82 s | 1.98 s |
| "Abra o Safari." (raw API, single call) | 9b | 1.28 s | — |
| In-app "Jarvis, abra a calculadora." | 2b | — | ~3 s to start of speech |

Cold loads add 1.6 s (2b) and 4.1 s (9b) when memory is free. They added 25–83 s while another program was loading a 15.7 GB model through the same Ollama.

## Alternative providers

Setting `openAICompatibleURL` switches the whole assistant to that endpoint, with `openAICompatibleModel`:

| Backend | URL |
|---|---|
| MLX (`mlx_lm.server --model mlx-community/...`) | `http://127.0.0.1:8080/v1` |
| LM Studio | `http://127.0.0.1:1234/v1` |
| OpenAI | `https://api.openai.com/v1` |
| Google Gemini (OpenAI-compatible) | `https://generativelanguage.googleapis.com/v1beta/openai` |

For hosted APIs, store the key in the Keychain and put only the item name in the config:
```swift
Keychain.save(account: "openai", secret: "<key>")   // a CLI command for this is planned
```
No paid API is needed: the default setup is fully offline.

## Memory budget on 24 GB

2b (3.2 GB) + 9b (7.6 GB) + Whisper turbo (~0.6 GB) ≈ 11.5 GB, which leaves room for macOS and apps. Avoid larger main models (for example a 15 GB model) while JARVIS is running: Ollama would evict the voice models.
