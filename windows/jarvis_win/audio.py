"""Audio for the Windows app: microphone stream, wake word + VAD, speech recognition and speech output."""
from __future__ import annotations

import io
import os
import queue
import subprocess
import sys
import threading
import time
import urllib.request
import wave
from collections import deque
from pathlib import Path
from typing import Callable, Optional

import numpy as np

RATE = 16_000
CHUNK = 1280  # 80 ms
OWW_FILES = ["melspectrogram.onnx", "embedding_model.onnx", "silero_vad.onnx", "hey_jarvis_v0.1.onnx"]
OWW_RELEASE = "https://github.com/dscripka/openWakeWord/releases/download/v0.5.1/"


# ---------------------------------------------------------------- models

def ensure_wake_models(folder: Path, log: Callable[[str], None] = print) -> Path:
    """Downloads the four small openWakeWord/Silero ONNX files (~5.5 MB) if missing."""
    folder.mkdir(parents=True, exist_ok=True)
    for name in OWW_FILES:
        dest = folder / name
        if not dest.exists() or dest.stat().st_size == 0:
            log(f"Baixando {name}…")
            tmp = dest.with_suffix(".part")
            urllib.request.urlretrieve(OWW_RELEASE + name, tmp)  # noqa: S310 - fixed https URL
            tmp.replace(dest)
    return folder


# ---------------------------------------------------------------- microphone

class MicStream:
    """Captures 16 kHz mono int16 in 80 ms chunks and calls on_chunk from the audio thread."""

    def __init__(self, on_chunk: Callable[[np.ndarray], None]):
        self.on_chunk = on_chunk
        self.stream = None
        self._pending = np.zeros(0, dtype=np.int16)
        self._ratio = 1.0

    def start(self) -> None:
        import sounddevice as sd

        try:
            self.stream = sd.InputStream(samplerate=RATE, channels=1, dtype="int16", blocksize=CHUNK, callback=self._cb)
            self._ratio = 1.0
        except Exception:
            # Device does not do 16 kHz: capture at its native rate and resample.
            native = int(sd.query_devices(kind="input")["default_samplerate"])
            self._ratio = RATE / native
            self.stream = sd.InputStream(samplerate=native, channels=1, dtype="int16",
                                         blocksize=int(CHUNK / self._ratio), callback=self._cb)
        self.stream.start()

    def stop(self) -> None:
        if self.stream:
            self.stream.stop()
            self.stream.close()
            self.stream = None

    def _cb(self, indata, frames, time_info, status) -> None:
        x = indata[:, 0].copy()
        if self._ratio != 1.0:
            n = int(round(len(x) * self._ratio))
            x = np.interp(np.linspace(0, len(x) - 1, n), np.arange(len(x)), x.astype(np.float32)).astype(np.int16)
        self._pending = np.concatenate([self._pending, x])
        while len(self._pending) >= CHUNK:
            chunk, self._pending = self._pending[:CHUNK], self._pending[CHUNK:]
            self.on_chunk(chunk)


def read_wav_16k(path: str | Path) -> np.ndarray:
    with wave.open(str(path), "rb") as w:
        if w.getframerate() != RATE or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise ValueError("WAV precisa ser 16 kHz, mono, 16 bits")
        return np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).copy()


def wav_bytes(pcm: np.ndarray) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(pcm.astype(np.int16).tobytes())
    return buf.getvalue()


# ---------------------------------------------------------------- wake word + VAD

class WakeDetector:
    """Silero VAD on every chunk; openWakeWord only around speech (same logic as the macOS sidecar)."""

    def __init__(self, models: Path, threshold: float = 0.5, wake: bool = True, gate: float = 0.3, cooldown: float = 2.0):
        import onnxruntime as ort

        ort.set_default_logger_severity(3)
        _Session = ort.InferenceSession

        def quiet(path, sess_options=None, **kw):
            so = sess_options or ort.SessionOptions()
            so.intra_op_num_threads = 1
            so.inter_op_num_threads = 1
            so.add_session_config_entry("session.intra_op.allow_spinning", "0")
            so.add_session_config_entry("session.inter_op.allow_spinning", "0")
            kw.setdefault("providers", ["CPUExecutionProvider"])
            return _Session(path, sess_options=so, **kw)

        ort.InferenceSession = quiet
        try:
            from openwakeword.model import Model
            from openwakeword.vad import VAD

            self.vad = VAD(model_path=str(models / "silero_vad.onnx"))
            self.oww = Model(wakeword_models=[str(models / "hey_jarvis_v0.1.onnx")], inference_framework="onnx",
                             melspec_model_path=str(models / "melspectrogram.onnx"),
                             embedding_model_path=str(models / "embedding_model.onnx")) if wake else None
        finally:
            ort.InferenceSession = _Session
        self.threshold, self.gate, self.cooldown = threshold, gate, cooldown
        self.history: deque = deque(maxlen=int(1.6 / 0.08))
        self.active_until = 0.0
        self.running = False
        self.last_wake = 0.0

    def process(self, pcm: np.ndarray, now: float | None = None) -> tuple[float, Optional[float]]:
        """Returns (speech probability, wake score or None)."""
        now = time.monotonic() if now is None else now
        self.history.append(pcm)
        p = float(self.vad.predict(pcm, frame_size=CHUNK))
        if self.oww is None:
            return p, None
        if p >= self.gate:
            self.active_until = now + 2.0
        if now > self.active_until:
            self.running = False
            return p, None
        if not self.running:
            self.oww.reset()
            for old in list(self.history)[:-1]:
                self.oww.predict(old)
            self.running = True
        scores = self.oww.predict(pcm)
        if now - self.last_wake < self.cooldown:
            return p, None
        best = max(scores.values()) if scores else 0.0
        if best >= self.threshold:
            self.last_wake = now
            self.oww.reset()
            return p, float(best)
        return p, None


# ---------------------------------------------------------------- speech recognition

class Transcriber:
    def __init__(self, engine: str, model: str, device: str, server_url: str, language: str, cache: Path):
        self.engine, self.model_name, self.device = engine, model, device
        self.server_url, self.language, self.cache = server_url.rstrip("/"), language.split("-")[0], cache
        self._model = None
        self._lock = threading.Lock()

    def warm_up(self) -> None:
        if self.engine == "faster-whisper":
            self._load()
            self.transcribe(np.zeros(RATE // 2, dtype=np.int16))

    def _load(self):
        if self._model is None:
            from faster_whisper import WhisperModel

            device = self.device
            if device == "auto":
                try:
                    import ctranslate2
                    device = "cuda" if ctranslate2.get_cuda_device_count() > 0 else "cpu"
                except Exception:
                    device = "cpu"
            compute = "float16" if device == "cuda" else "int8"
            self._model = WhisperModel(self.model_name, device=device, compute_type=compute,
                                       download_root=str(self.cache))
        return self._model

    def transcribe(self, pcm: np.ndarray) -> str:
        if self.engine == "whisper-server":
            import requests

            r = requests.post(f"{self.server_url}/inference",
                              files={"file": ("a.wav", wav_bytes(pcm), "audio/wav")},
                              data={"response_format": "json", "language": self.language, "temperature": "0"},
                              timeout=60)
            r.raise_for_status()
            return r.json().get("text", "").strip()
        with self._lock:
            model = self._load()
            audio = pcm.astype(np.float32) / 32768.0
            segments, _ = model.transcribe(audio, language=self.language, beam_size=1, vad_filter=False,
                                           condition_on_previous_text=False)
            return " ".join(s.text.strip() for s in segments).strip()


# ---------------------------------------------------------------- speech output

class Speaker:
    """Queues sentences and speaks them in order; stop() is immediate.

    Windows: SAPI (built-in voices, e.g. Microsoft Maria / Daniel for pt-BR) on its own COM thread.
    Elsewhere: macOS `say` (for development only).
    """

    def __init__(self, voice_hint: str = "", rate: int = 1, language: str = "pt-BR"):
        self.q: queue.Queue = queue.Queue()
        self.voice_hint, self.rate, self.language = voice_hint, rate, language
        self.idle = threading.Event()
        self.idle.set()
        self.first_audio: Optional[Callable[[], None]] = None
        self._pending = 0
        self._lock = threading.Lock()
        self._proc: Optional[subprocess.Popen] = None
        self.voice_name = ""
        self.error = ""  # why speech is unavailable, if it is
        threading.Thread(target=self._run_sapi if sys.platform == "win32" else self._run_say, daemon=True).start()

    def enqueue(self, text: str) -> None:
        text = text.strip()
        if not text:
            return
        with self._lock:
            self._pending += 1
            self.idle.clear()
        self.q.put(("say", text))

    def stop(self) -> None:
        with self._lock:
            self._pending = 0
        # Drain anything not yet spoken, then interrupt the current sentence.
        try:
            while True:
                self.q.get_nowait()
        except queue.Empty:
            pass
        self.q.put(("stop", ""))

    def wait_until_done(self, cancel: threading.Event | None = None) -> None:
        while not self.idle.wait(0.05):
            if cancel is not None and cancel.is_set():
                return

    def _done_one(self) -> None:
        with self._lock:
            self._pending = max(0, self._pending - 1)
            if self._pending == 0 and self.q.empty():
                self.idle.set()

    # --- Windows SAPI
    def _run_sapi(self) -> None:
        """Runs SAPI; if it fails (no audio device, broken voice), speech is skipped instead of blocking forever."""
        try:
            self._sapi_loop()
        except Exception as e:
            self.error = f"{type(e).__name__}: {e}"
            self._discard_speech()

    def _discard_speech(self) -> None:
        """Keeps the queue moving without sound so wait_until_done() always returns."""
        with self._lock:
            self._pending = 0
        self.idle.set()
        while True:
            cmd, _ = self.q.get()
            if cmd == "quit":
                return
            if self.q.empty():
                with self._lock:
                    self._pending = 0
                self.idle.set()

    def _sapi_loop(self) -> None:
        import pythoncom
        import win32com.client

        pythoncom.CoInitialize()
        voice = win32com.client.Dispatch("SAPI.SpVoice")
        hints = [h for h in [self.voice_hint, "pt-BR", "Portuguese", "Português", "Maria", "Daniel", "Francisca", "Thalita"] if h]
        voices = voice.GetVoices()
        chosen = None
        for h in hints:
            for i in range(voices.Count):
                v = voices.Item(i)
                if h.lower() in v.GetDescription().lower():
                    chosen = v
                    break
            if chosen:
                break
        if chosen:
            voice.Voice = chosen
            self.voice_name = chosen.GetDescription()
        voice.Rate = self.rate
        ASYNC, PURGE = 1, 2
        speaking = 0  # sentences handed to SAPI and not finished
        while True:
            try:
                cmd, text = self.q.get(timeout=0.05)
            except queue.Empty:
                cmd = None
            if cmd == "say":
                voice.Speak(text, ASYNC)
                if speaking == 0 and self.first_audio:
                    self.first_audio()
                speaking += 1
            elif cmd == "stop":
                voice.Speak("", ASYNC | PURGE)
                speaking = 0
                with self._lock:
                    self._pending = 0
                self.idle.set()
            # SAPI plays its own queue; when it finishes everything, mark all handed-off sentences done.
            if speaking and voice.WaitUntilDone(0):
                for _ in range(speaking):
                    self._done_one()
                speaking = 0

    # --- macOS / dev fallback
    def _run_say(self) -> None:
        while True:
            cmd, text = self.q.get()
            if cmd == "stop":
                if self._proc and self._proc.poll() is None:
                    self._proc.terminate()
                with self._lock:
                    self._pending = 0
                self.idle.set()
                continue
            if cmd == "say":
                if self.first_audio:
                    self.first_audio()
                args = ["say"] + (["-v", self.voice_hint or "Luciana"] if sys.platform == "darwin" else []) + [text]
                try:
                    self._proc = subprocess.Popen(args)
                    while self._proc.poll() is None:
                        try:
                            nxt = self.q.get(timeout=0.05)
                            if nxt[0] == "stop":
                                self._proc.terminate()
                                with self._lock:
                                    self._pending = 0
                                self.idle.set()
                                break
                            self.q.queue.appendleft(nxt)  # keep order
                            time.sleep(0.05)
                        except queue.Empty:
                            pass
                except FileNotFoundError:
                    print(f"[fala] {text}")
                self._done_one()


def earcon() -> None:
    """A short soft tone when JARVIS starts listening."""
    def play():
        try:
            import sounddevice as sd

            t = np.linspace(0, 0.09, int(22050 * 0.09), False)
            tone = 0.18 * np.sin(2 * np.pi * 1318.5 * t) * np.exp(-t * 30)
            sd.play(tone.astype(np.float32), 22050)
        except Exception:
            pass
    threading.Thread(target=play, daemon=True).start()
