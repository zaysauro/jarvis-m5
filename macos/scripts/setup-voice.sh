#!/bin/zsh
# Installs JARVIS's local voice components into ~/.jarvis-m5 (nothing global):
#   - Python venv with openWakeWord + ONNX Runtime (wake word, Silero VAD)
#   - ONNX models: melspectrogram, embedding, silero_vad, hey_jarvis
#   - Whisper large-v3-turbo q5_0 model for speech recognition
#   - Kokoro-82M neural voice (MLX) with pt-BR and English phonemizers (~1 GB with the model)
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

# Neural voice (Kokoro via MLX). Versions pinned to the ones tested.
VIRTUAL_ENV=$J/venv uv pip install -q "mlx-audio==0.6.12" "misaki[en]==0.9.4" "phonemizer-fork==3.3.2" \
  "espeakng-loader==0.2.4" "soundfile>=0.12" \
  "en_core_web_sm @ https://github.com/explosion/spacy-models/releases/download/en_core_web_sm-3.8.0/en_core_web_sm-3.8.0-py3-none-any.whl"
# spacy-curated-transformers pulls torch.jit code that breaks misaki's import; it is not needed.
VIRTUAL_ENV=$J/venv uv pip uninstall -q spacy-curated-transformers curated-transformers curated-tokenizers 2>/dev/null || true
# Download the voice model once (Hugging Face cache).
$J/venv/bin/python -c "from mlx_audio.tts.utils import load_model; load_model('prince-canuma/Kokoro-82M')" >/dev/null

for f in jarvis_audio.py jarvis_tts.py jarvis_mail.py; do
  cp "$(dirname "$0")/../Sidecar/$f" $J/sidecar/$f
done
echo "Voice components ready in $J"
