#!/usr/bin/env python3
"""JARVIS neural voice sidecar: Kokoro-82M on Apple Silicon (MLX), Portuguese and English.

Protocol (one JSON object per line):
  stdin : {"id": 7, "text": "Olá!", "lang": "pt"}     lang: "pt" or "en"
  stdout: {"t": "ready", "voices": {...}}               once, after the model is loaded and warmed up
          {"t": "audio", "id": 7, "path": "/…/7.wav", "ms": 412}
          {"t": "error", "id": 7, "error": "…"}
Audio files are 24 kHz mono float WAVs in --out (the app deletes them after playing). No network
access after the first model download. Exits when stdin closes.
"""
import argparse
import json
import os
import sys
import time
import warnings

warnings.filterwarnings("ignore")


OUT = sys.stdout
sys.stdout = sys.stderr  # libraries print progress; only protocol lines go to the real stdout


def emit(obj):
    OUT.write(json.dumps(obj, ensure_ascii=False) + "\n")
    OUT.flush()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--model", default="prince-canuma/Kokoro-82M")
    ap.add_argument("--voice-pt", default="pf_dora")
    ap.add_argument("--voice-en", default="af_heart")
    ap.add_argument("--speed", type=float, default=1.0)
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)

    import logging
    logging.disable(logging.WARNING)
    import numpy as np
    import soundfile as sf
    from mlx_audio.tts.utils import load_model

    model = load_model(args.model)
    voices = {"pt": (args.voice_pt, "p"), "en": (args.voice_en, "a")}

    def synth(text, lang):
        voice, code = voices.get(lang, voices["pt"])
        parts = [np.array(r.audio) for r in model.generate(text=text, voice=voice, lang_code=code, speed=args.speed)]
        return np.concatenate(parts) if parts else np.zeros(0, dtype=np.float32)

    # Warm up both pipelines so the first real sentence is fast.
    synth("Olá.", "pt")
    synth("Hello.", "en")
    emit({"t": "ready", "voices": {k: v[0] for k, v in voices.items()}})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except ValueError:
            continue
        rid = req.get("id")
        t0 = time.time()
        try:
            audio = synth(req.get("text", ""), req.get("lang", "pt"))
            path = os.path.join(args.out, f"tts-{rid}.wav")
            sf.write(path, audio.astype(np.float32), 24000, subtype="FLOAT")
            emit({"t": "audio", "id": rid, "path": path, "ms": int((time.time() - t0) * 1000)})
        except Exception as e:
            emit({"t": "error", "id": rid, "error": str(e)})


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
    except Exception as e:
        print(f"tts sidecar error: {e!r}", file=sys.stderr)
        sys.exit(1)
