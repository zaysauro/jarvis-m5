#!/bin/zsh
# Installs JARVIS's local voice components into ~/.jarvis-m5 (nothing global):
#   - Python venv with openWakeWord + ONNX Runtime (wake word, Silero VAD)
#   - ONNX models: melspectrogram, embedding, silero_vad, hey_jarvis
#   - Whisper large-v3-turbo q5_0 model for speech recognition
# Safe to re-run: existing files are kept.
set -euo pipefail
J=~/.jarvis-m5
mkdir -p $J/models/oww $J/sidecar
command -v uv >/dev/null || { echo "Install uv first: https://docs.astral.sh/uv/"; exit 1; }
[ -x $J/venv/bin/python ] || uv venv -q --python 3.12 $J/venv
VIRTUAL_ENV=$J/venv uv pip install -q openwakeword onnxruntime numpy

B=https://github.com/dscripka/openWakeWord/releases/download/v0.5.1
for f in melspectrogram.onnx embedding_model.onnx silero_vad.onnx hey_jarvis_v0.1.onnx; do
  [ -s $J/models/oww/$f ] || curl -fL --progress-bar -o $J/models/oww/$f $B/$f
done

W=$J/models/ggml-large-v3-turbo-q5_0.bin
[ -s $W ] || curl -fL --progress-bar -o $W https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin

cp "$(dirname "$0")/../Sidecar/jarvis_audio.py" $J/sidecar/jarvis_audio.py
echo "Voice components ready in $J"
