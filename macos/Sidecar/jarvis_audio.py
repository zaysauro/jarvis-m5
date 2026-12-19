#!/usr/bin/env python3
"""JARVIS audio sidecar: wake word (openWakeWord) + voice activity (Silero VAD).

The Swift app owns the microphone. It writes raw 16 kHz mono int16 little-endian PCM
to this process's stdin in chunks of 1280 samples (80 ms). For every chunk this process
writes one JSON line to stdout:

    {"t":"vad","p":0.91}                         speech probability for the chunk
    {"t":"wake","name":"hey_jarvis","score":0.87} wake word detected (then a cooldown)

Startup ends with {"t":"ready", ...}. Errors go to stderr. No network access, no files
written. Exits when stdin closes.
"""
import argparse
import json
import os
import sys
import time

import numpy as np

CHUNK = 1280  # samples, 80 ms at 16 kHz


def emit(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--models", required=True, help="folder with melspectrogram/embedding/silero/wake ONNX files")
    ap.add_argument("--wake", default="hey_jarvis_v0.1.onnx", help="wake model file name ('' disables wake)")
    ap.add_argument("--threshold", type=float, default=0.5)
    ap.add_argument("--gate", type=float, default=0.3, help="VAD probability that wakes the wake-word model")
    ap.add_argument("--cooldown", type=float, default=2.0, help="seconds to ignore after a detection")
    args = ap.parse_args()

    import onnxruntime as ort
    ort.set_default_logger_severity(3)

    # Low idle cost: one thread per model and no busy-wait spinning between calls.
    _Session = ort.InferenceSession

    def _quiet_session(path, sess_options=None, **kw):
        so = sess_options or ort.SessionOptions()
        so.intra_op_num_threads = 1
        so.inter_op_num_threads = 1
        so.add_session_config_entry("session.intra_op.allow_spinning", "0")
        so.add_session_config_entry("session.inter_op.allow_spinning", "0")
        kw.setdefault("providers", ["CPUExecutionProvider"])
        return _Session(path, sess_options=so, **kw)

    ort.InferenceSession = _quiet_session
    from openwakeword.model import Model
    from openwakeword.vad import VAD

    m = args.models
    vad = VAD(model_path=os.path.join(m, "silero_vad.onnx"))
    oww = None
    if args.wake:
        oww = Model(
            wakeword_models=[os.path.join(m, args.wake)],
            inference_framework="onnx",
            melspec_model_path=os.path.join(m, "melspectrogram.onnx"),
            embedding_model_path=os.path.join(m, "embedding_model.onnx"),
        )
    emit({"t": "ready", "wake": list(oww.models.keys()) if oww else [], "threshold": args.threshold})

    stdin = sys.stdin.buffer
    nbytes = CHUNK * 2
    last_wake = 0.0
    # VAD gating: the wake model (the expensive part) only runs around speech. Recent audio
    # is kept so the model sees the start of the phrase when speech begins after silence.
    from collections import deque
    history = deque(maxlen=int(1.6 / 0.08))   # ~1.6 s of chunks
    active_until = 0.0                          # keep the wake model running until this time
    wake_running = False
    while True:
        buf = stdin.read(nbytes)
        if not buf or len(buf) < nbytes:
            break
        pcm = np.frombuffer(buf, dtype=np.int16)
        history.append(pcm)
        p = float(vad.predict(pcm, frame_size=1280))
        emit({"t": "vad", "p": round(p, 3)})
        if oww is None:
            continue
        now = time.monotonic()
        if p >= args.gate:
            active_until = now + 2.0
        if now > active_until:
            wake_running = False
            continue
        if not wake_running:
            # Speech just started: rebuild the wake model's context from recent audio.
            oww.reset()
            for old in list(history)[:-1]:
                oww.predict(old)
            wake_running = True
        scores = oww.predict(pcm)
        if now - last_wake < args.cooldown:
            continue
        for name, score in scores.items():
            if score >= args.threshold:
                last_wake = now
                emit({"t": "wake", "name": name, "score": round(float(score), 3)})
                oww.reset()
                break


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
    except Exception as e:  # report and exit; the app restarts us
        print(f"sidecar error: {e!r}", file=sys.stderr)
        sys.exit(1)
