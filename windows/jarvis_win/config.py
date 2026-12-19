"""Configuration and data paths. Mirrors the macOS JarvisConfig keys where they apply."""
from __future__ import annotations

import json
import os
from dataclasses import asdict, dataclass, field, fields
from pathlib import Path


def data_dir() -> Path:
    if os.environ.get("JARVIS_HOME"):
        d = Path(os.environ["JARVIS_HOME"])
    elif os.name == "nt":
        d = Path(os.environ.get("APPDATA", Path.home())) / "JarvisM5"
    else:
        d = Path.home() / ".jarvis-m5-win"
    d.mkdir(parents=True, exist_ok=True)
    (d / "tmp").mkdir(exist_ok=True)
    return d


@dataclass
class Config:
    language: str = "pt-BR"
    assistant_name: str = "Jarvis"
    wake_phrase: str = "Hey Jarvis"
    ollama_url: str = "http://127.0.0.1:11434"
    main_model: str = "qwen3.5:9b"
    fast_model: str = "qwen3.5:2b"
    keep_alive: str = "15m"
    embed_model: str = ""  # optional Ollama embedding model, e.g. "nomic-embed-text"
    # Speech recognition: "faster-whisper" (local, default) or "whisper-server" (whisper.cpp HTTP on 127.0.0.1)
    stt_engine: str = "faster-whisper"
    whisper_model: str = "large-v3-turbo"
    whisper_device: str = "auto"  # auto | cpu | cuda
    whisper_server_url: str = "http://127.0.0.1:18178"
    voice: str = ""  # SAPI voice name substring; empty = best pt-BR voice
    speech_rate: int = 1  # SAPI rate, -10..10
    silence_seconds: float = 1.1
    max_recording_seconds: float = 20
    max_initial_silence_seconds: float = 6
    max_conversation_turns: int = 12
    wake_word_enabled: bool = True
    wake_threshold: float = 0.5
    follow_up_seconds: float = 4
    streaming_speech: bool = True
    earcon: bool = True
    hotkey: str = "<ctrl>+<alt>+j"
    weather_city: str = ""  # city for weather and the daily briefing
    stocks: list = field(default_factory=list)  # tickers the user follows (information only)
    briefing_enabled: bool = True  # speak a briefing the first time JARVIS is opened each day
    last_briefing: str = ""
    wake_models_dir: str = ""  # folder with hey_jarvis/melspectrogram/embedding/silero ONNX files; empty = openwakeword's own

    @property
    def uses_openwakeword(self) -> bool:
        from .text import WakePhrase
        return WakePhrase.is_hey_jarvis(self.wake_phrase)

    @classmethod
    def path(cls) -> Path:
        return data_dir() / "config.json"

    @classmethod
    def load(cls) -> "Config":
        p = cls.path()
        cfg = cls()
        if p.exists():
            try:
                raw = json.loads(p.read_text(encoding="utf-8"))
                known = {f.name for f in fields(cls)}
                for k, v in raw.items():
                    if k in known:
                        setattr(cfg, k, v)
            except (OSError, ValueError):
                pass  # keep defaults; never overwrite a file we could not read
                return cfg
        else:
            cfg.save()
        return cfg

    def save(self) -> None:
        self.path().write_text(json.dumps(asdict(self), indent=2, ensure_ascii=False, sort_keys=True), encoding="utf-8")
