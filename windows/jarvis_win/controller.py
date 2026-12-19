"""Voice turn management (port of the macOS Controller): wake → listen → transcribe → think → speak → follow-up."""
from __future__ import annotations

import json
import threading
import time
from collections import deque
from typing import Callable, Optional

import numpy as np

from . import audio
from .assistant import Assistant
from .config import Config, data_dir
from .text import SentenceChunker, WakePhrase, is_meaningful

STATE_LABELS = {"starting": "Iniciando…", "idle": "Pronto", "listening": "Ouvindo…", "follow_up": "Pode continuar…",
                "transcribing": "Transcrevendo…", "thinking": "Pensando", "tool": "Executando", "speaking": "Falando…",
                "error": "Erro"}


class Controller:
    def __init__(self, config: Config, assistant: Assistant, transcriber: audio.Transcriber, speaker: audio.Speaker,
                 on_state: Callable[[str, str], None], on_entry: Callable[[str, str], None]):
        self.config, self.assistant, self.transcriber, self.speaker = config, assistant, transcriber, speaker
        self.on_state, self.on_entry = on_state, on_entry
        self.state, self.detail = "starting", ""
        self.listening_enabled = config.wake_word_enabled
        self.detector: Optional[audio.WakeDetector] = None
        self.ring: deque = deque(maxlen=int(10 / 0.08))  # 10 s of chunks
        self.lock = threading.RLock()
        # capture
        self.recording: list[np.ndarray] = []
        self.capture_started = 0.0
        self.heard_speech = False
        self.silence = 0.0
        self.follow_up = False
        # whisper phrase spotting
        self.seg_start: Optional[float] = None
        self.seg_silence = 0.0
        self.spot_busy = False
        # turns
        self.turn_cancel: Optional[threading.Event] = None
        self.last_timings: dict = {}
        self.wake_info = ""

    # ------------------------------------------------------------ state
    def set_state(self, state: str, detail: str = "") -> None:
        self.state, self.detail = state, detail
        self.on_state(state, detail)
        self._write_state()

    def hint(self) -> str:
        if self.listening_enabled and self.detector:
            return f"Diga “{self.config.wake_phrase}” ou {self.config.hotkey}"
        return f"Pressione {self.config.hotkey}"

    def _write_state(self) -> None:
        try:
            (data_dir() / "state.json").write_text(json.dumps({
                "state": self.state, "detail": self.detail, "listeningEnabled": self.listening_enabled,
                "lastWake": self.wake_info, "timings": self.last_timings, "updated": time.time()},
                ensure_ascii=False, indent=2), encoding="utf-8")
        except OSError:
            pass

    def add(self, role: str, text: str) -> None:
        self.on_entry(role, text)

    # ------------------------------------------------------------ boot
    def boot(self) -> None:
        def run():
            self.add("system", "Carregando modelos locais…")
            self.assistant.warm_up()
            self.add("system", f"Modelo principal: {self.config.main_model}"
                     + (f" · rápido: {self.config.fast_model}" if self.assistant.fast_available else ""))
            try:
                self.transcriber.warm_up()
            except Exception as e:
                self.add("system", f"Reconhecimento de fala indisponível: {e}")
            if self.listening_enabled:
                self.start_detector()
            self.set_state("idle")
            self.maybe_briefing()
        threading.Thread(target=run, daemon=True).start()

    def maybe_briefing(self, force: bool = False) -> None:
        """Speaks the daily briefing the first time JARVIS is used each day (or on demand)."""
        from . import personal
        from .config import Config

        today = time.strftime("%Y-%m-%d")
        c = Config.load()
        if not force and (not c.briefing_enabled or c.last_briefing == today):
            return
        if self.state != "idle":
            return
        c.last_briefing = today
        c.save()
        self.add("system", "Preparando o briefing do dia…")
        self.set_state("tool", "briefing")

        def run():
            data = personal.gather_briefing(c)
            self._start_turn(text="Briefing do dia", spoken=True, briefing=data)
        threading.Thread(target=run, daemon=True).start()

    def start_detector(self) -> None:
        try:
            models = audio.ensure_wake_models(
                __import__("pathlib").Path(self.config.wake_models_dir) if self.config.wake_models_dir
                else data_dir() / "models" / "oww", log=lambda m: self.add("system", m))
            self.detector = audio.WakeDetector(models, self.config.wake_threshold, wake=self.config.uses_openwakeword)
            mode = "openWakeWord" if self.config.uses_openwakeword else "Whisper"
            self.add("system", f"Escuta contínua ligada · {mode} · “{self.config.wake_phrase}”")
        except Exception as e:
            self.detector = None
            self.add("system", f"Palavra de ativação indisponível ({e}); use {self.config.hotkey}.")

    def toggle_listening(self) -> None:
        self.listening_enabled = not self.listening_enabled
        self.config.wake_word_enabled = self.listening_enabled
        self.config.save()
        if self.listening_enabled and not self.detector:
            self.start_detector()
        self.add("system", "Escuta contínua " + ("ligada" if self.listening_enabled else "desligada"))
        self.set_state(self.state, self.detail)

    # ------------------------------------------------------------ audio input (audio thread)
    def feed(self, chunk: np.ndarray) -> None:
        now = time.monotonic()
        # Microphone level for the orb animation (0…1, smoothed).
        rms = float(np.sqrt(np.mean((chunk.astype(np.float32) / 32768) ** 2))) if len(chunk) else 0.0
        self.level = 0.7 * getattr(self, "level", 0.0) + 0.3 * min(1.0, rms * 12)
        with self.lock:
            self.ring.append(chunk)
            capturing = self.state in ("listening", "follow_up")
            if capturing:
                self.recording.append(chunk)
        p, wake = 0.0, None
        if self.detector and (self.listening_enabled or capturing):
            p, wake = self.detector.process(chunk, now)
        else:
            p = 1.0 if float(np.sqrt(np.mean((chunk.astype(np.float32) / 32768) ** 2))) > 0.02 else 0.0
        if wake is not None and self.listening_enabled:
            self.handle_wake(wake, "hey_jarvis")
        if capturing:
            self._capture_vad(p, now)
        elif (self.state == "idle" and self.listening_enabled and self.detector
              and not self.config.uses_openwakeword):
            self._spot_vad(p, now)

    # ------------------------------------------------------------ wake / hotkey
    def handle_wake(self, score: float, source: str) -> None:
        self.wake_info = f"{source} {score:.2f}"
        if self.state == "idle":
            self.start_capture(follow_up=False)
        elif self.state == "speaking":
            if score >= 0.85:  # no hardware echo cancellation: demand a clear detection while talking
                self.barge_in()
        elif self.state == "follow_up":
            pass

    def hotkey(self) -> None:
        if self.state == "idle":
            self.start_capture(False)
        elif self.state in ("listening", "follow_up"):
            self.finish_capture()
        elif self.state in ("speaking", "thinking", "tool"):
            self.barge_in()

    def barge_in(self) -> None:
        if self.turn_cancel:
            self.turn_cancel.set()
        self.speaker.stop()
        self.start_capture(False)

    def stop_speaking(self) -> None:
        if self.turn_cancel:
            self.turn_cancel.set()
        self.speaker.stop()
        self.set_state("idle")

    # ------------------------------------------------------------ capture
    def start_capture(self, follow_up: bool) -> None:
        with self.lock:
            pre = 0 if follow_up else int(0.4 / 0.08)
            self.recording = list(self.ring)[-pre:] if pre else []
            self.capture_started = time.monotonic()
            self.heard_speech = False
            self.silence = 0.0
            self.follow_up = follow_up
        if self.config.earcon and not follow_up:
            audio.earcon()
        self.set_state("follow_up" if follow_up else "listening")

    def _capture_vad(self, p: float, now: float) -> None:
        elapsed = now - self.capture_started
        if p >= 0.5:
            self.heard_speech = True
            self.silence = 0.0
        elif p < 0.3 and self.heard_speech:
            self.silence += 0.08
        if self.heard_speech and self.silence >= self.config.silence_seconds:
            self.finish_capture()
        elif not self.heard_speech:
            limit = self.config.follow_up_seconds if self.follow_up else self.config.max_initial_silence_seconds
            if elapsed >= limit:
                with self.lock:
                    self.recording = []
                self.set_state("idle")
        elif elapsed >= self.config.max_recording_seconds:
            self.finish_capture()

    def finish_capture(self) -> None:
        with self.lock:
            pcm = np.concatenate(self.recording) if self.recording else np.zeros(0, dtype=np.int16)
            self.recording = []
            heard = self.heard_speech
        if not heard or len(pcm) < RATE_MIN:
            self.set_state("idle")
            return
        self.set_state("transcribing")
        self._start_turn(pcm=pcm)

    # ------------------------------------------------------------ whisper phrase spotting
    def _spot_vad(self, p: float, now: float) -> None:
        if p >= 0.5:
            if self.seg_start is None:
                self.seg_start = now
            self.seg_silence = 0.0
            return
        if self.seg_start is None:
            return
        self.seg_silence += 0.08
        if self.seg_silence < 0.6:
            return
        dur = now - self.seg_start - self.seg_silence
        self.seg_start, self.seg_silence = None, 0.0
        if not (0.25 <= dur <= 8) or self.spot_busy:
            return
        with self.lock:
            n = int((dur + 1.0) / 0.08)
            pcm = np.concatenate(list(self.ring)[-n:])
        self.spot_busy = True

        def run():
            try:
                text = self.transcriber.transcribe(pcm)
                ok, _ = WakePhrase.match(text, self.config.wake_phrase)
                self.wake_info = f"whisper: {text}"
                if not ok or self.state != "idle":
                    return
                rest = WakePhrase.strip_leading_wake(text, self.config.wake_phrase)
                if len(rest.split()) >= 2:
                    self._start_turn(text=rest)
                else:
                    self.start_capture(False)
            except Exception as e:
                self.wake_info = f"spot erro: {e}"
            finally:
                self.spot_busy = False
        threading.Thread(target=run, daemon=True).start()

    # ------------------------------------------------------------ turns
    def submit_text(self, text: str) -> None:
        if text.strip():
            if self.turn_cancel:
                self.turn_cancel.set()
            self.speaker.stop()
            self._start_turn(text=text.strip(), spoken=False)

    def _start_turn(self, pcm: np.ndarray | None = None, text: str | None = None, spoken: bool = True,
                    briefing: str | None = None) -> None:
        cancel = threading.Event()
        if self.turn_cancel:
            self.turn_cancel.set()
        self.turn_cancel = cancel
        threading.Thread(target=self._turn, args=(pcm, text, spoken, cancel, briefing), daemon=True).start()

    def _turn(self, pcm, text, spoken, cancel: threading.Event, briefing: str | None = None) -> None:
        t0 = time.monotonic()
        timings = {}
        try:
            if pcm is not None:
                raw = self.transcriber.transcribe(pcm)
                timings["stt"] = round(time.monotonic() - t0, 2)
                text = WakePhrase.strip_leading_wake(raw, self.config.wake_phrase)
                if not is_meaningful(text):
                    self.set_state("idle")
                    return
            if cancel.is_set():
                return
            if briefing is None:
                self.add("user", text)
            chunker = SentenceChunker()
            first = {"t": None}

            def on_first():
                if first["t"] is None:
                    first["t"] = time.monotonic()
                    self.set_state("speaking")
            self.speaker.first_audio = on_first

            def on_event(kind, payload):
                if cancel.is_set():
                    return
                if kind == "thinking":
                    self.set_state("thinking", payload)
                elif kind == "tool_started":
                    self.set_state("tool", payload)
                elif kind == "tool_finished":
                    d = json.loads(payload)
                    self.add("tool", f"{'✓' if d['ok'] else '✗'} {d['name']}: {d['result']}")
                elif kind == "delta" and self.config.streaming_speech and spoken:
                    for s in chunker.push(payload):
                        self.speaker.enqueue(s)
            t_llm = time.monotonic()
            answer = (self.assistant.narrate(personal_instruction(), briefing, on_event) if briefing is not None
                      else self.assistant.handle(text, on_event, stream=True, cancel=cancel))
            timings["llm"] = round(time.monotonic() - t_llm, 2)
            if cancel.is_set():
                return
            self.add("jarvis", answer)
            if spoken:
                if self.config.streaming_speech:
                    for s in chunker.flush():
                        self.speaker.enqueue(s)
                else:
                    self.speaker.enqueue(answer)
                self.speaker.wait_until_done(cancel)
                if first["t"]:
                    timings["toFirstAudio"] = round(first["t"] - t0, 2)
            timings["total"] = round(time.monotonic() - t0, 2)
            self.last_timings = timings
            if cancel.is_set():
                return
            if spoken and self.config.follow_up_seconds > 0 and (self.listening_enabled or self.detector):
                time.sleep(0.35)  # let our own voice fade before reopening the mic
                if not cancel.is_set() and self.state not in ("listening",):
                    self.start_capture(follow_up=True)
                    return
            self.set_state("idle")
        except Exception as e:
            if cancel.is_set():
                return
            self.add("system", f"Erro: {e}")
            self.set_state("idle")


RATE_MIN = int(audio.RATE * 0.3)


def personal_instruction() -> str:
    from .personal import BRIEFING_INSTRUCTION
    return BRIEFING_INSTRUCTION
