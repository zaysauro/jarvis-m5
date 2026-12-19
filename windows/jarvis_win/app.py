"""JARVIS M5 for Windows: tray icon, floating panel, global hotkey, voice loop.

    python -m jarvis_win                  run the app
    python -m jarvis_win ask "texto"      one question from the command line (no UI)
    python -m jarvis_win inject a.wav     run the app and play a 16 kHz WAV into the voice pipeline (testing)
    python -m jarvis_win doctor           check Ollama, models, microphone and voices
"""
from __future__ import annotations

import argparse
import os
import queue
import sys
import threading
import time
from pathlib import Path

from . import __version__, audio, ui
from .assistant import Assistant
from .config import Config, data_dir
from .controller import STATE_LABELS, Controller
from .llm import Ollama
from .memory import MemoryStore
from .tools import AuditLog, ToolRegistry, default_tools

COLORS = {"idle": "#3aa0ff", "listening": "#38e1ff", "follow_up": "#38e1ff", "transcribing": "#b38cff",
          "thinking": "#ffb84d", "tool": "#ffd24d", "speaking": "#3df5a8", "error": "#ff5c5c", "starting": "#7a8899"}


def build_core(config: Config, approve):
    llm = Ollama(config.ollama_url, config.keep_alive)
    embedder = (lambda t: llm.embed(config.embed_model, t)) if config.embed_model else None
    memory = MemoryStore(data_dir() / "memory.sqlite", embedder)
    registry = ToolRegistry(AuditLog(data_dir() / "audit.jsonl"), approve)
    for t in default_tools(memory):
        registry.register(t)
    return Assistant(config, llm, memory, registry), memory


def single_instance() -> bool:
    if sys.platform != "win32":
        return True
    import ctypes

    ctypes.windll.kernel32.CreateMutexW(None, False, "Global\\JarvisM5Windows")
    return ctypes.windll.kernel32.GetLastError() != 183  # ERROR_ALREADY_EXISTS


def tray_image(color: str = "#38e1ff"):
    from PIL import Image, ImageDraw

    img = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle((2, 2, 62, 62), 14, fill=(6, 14, 28, 255))
    d.arc((12, 12, 52, 52), 20, 300, fill=color, width=4)
    d.arc((20, 20, 44, 44), 120, 400, fill=color, width=3)
    d.ellipse((27, 27, 37, 37), fill="#e8fdff")
    return img


class App:
    def __init__(self, inject: str | None = None):
        import tkinter as tk

        self.tk = tk
        self.config = Config.load()
        self.ui_q: queue.Queue = queue.Queue()
        self.root = tk.Tk()
        self.root.title("JARVIS M5")
        self.root.attributes("-topmost", True)
        self.root.configure(bg=ui.BG)
        self.root.geometry("400x600+60+60")
        self.root.protocol("WM_DELETE_WINDOW", self.hide)
        try:
            self.root.iconphoto(True, __import__("PIL.ImageTk", fromlist=["PhotoImage"]).PhotoImage(tray_image()))
        except Exception:
            pass
        ui.apply_glass(self.root)
        top = tk.Frame(self.root, bg=ui.BG)
        top.pack(fill="x", padx=14, pady=(10, 0))
        tk.Label(top, text="J·A·R·V·I·S", fg="#9fc4ff", bg=ui.BG, font=("Consolas", 11, "bold")).pack(side="left")
        tk.Button(top, text="⌃", command=self.minimize_to_island, bg="#14213a", fg="#dce9f7", relief="flat",
                  width=3, cursor="hand2").pack(side="right")
        self.clock = tk.Label(top, text="", fg="#6f86a3", bg=ui.BG, font=("Consolas", 9))
        self.clock.pack(side="right", padx=8)
        self.canvas = tk.Canvas(self.root, width=210, height=210, bg=ui.BG, highlightthickness=0, cursor="hand2")
        self.canvas.pack(pady=(4, 2))
        self.orb = ui.Orb(self.canvas, 105, 105, 95)
        self.canvas.bind("<Button-1>", lambda e: self.controller.hotkey())
        self.state, self.detail_text, self.level, self.phase = "starting", "", 0.0, 0.0
        self.label = tk.Label(self.root, text="Iniciando…", fg="#cfe8ff", bg="#101a30", font=("Segoe UI", 10, "bold"),
                              padx=14, pady=4)
        self.label.pack()
        self.hint = tk.Label(self.root, text="", fg="#6f86a3", bg=ui.BG, font=("Segoe UI", 9))
        self.hint.pack()
        self.log = tk.Text(self.root, height=12, bg="#0c1528", fg="#dce9f7", relief="flat", wrap="word",
                           font=("Segoe UI", 10), padx=8, pady=6, state="disabled")
        self.log.tag_configure("user", foreground="#8fd3ff")
        self.log.tag_configure("jarvis", foreground="#e9f4ff")
        self.log.tag_configure("tool", foreground="#ffd27a")
        self.log.tag_configure("system", foreground="#6f86a3")
        self.log.pack(fill="both", expand=True, padx=12, pady=8)
        row = tk.Frame(self.root, bg="#0a1220")
        row.pack(fill="x", padx=12, pady=(0, 12))
        self.entry = tk.Entry(row, bg="#16243a", fg="#ffffff", insertbackground="#ffffff", relief="flat",
                              font=("Segoe UI", 11))
        self.entry.pack(side="left", fill="x", expand=True, ipady=6)
        self.entry.bind("<Return>", lambda e: self.send_text())
        self.entry.bind("<Escape>", lambda e: self.hide())
        tk.Button(row, text="🎤", command=lambda: self.controller.hotkey(), bg="#16243a", fg="#ffffff",
                  relief="flat", width=3).pack(side="left", padx=(6, 0))
        self.ear = tk.Button(row, text="👂", command=lambda: self.controller.toggle_listening(), bg="#16243a",
                             fg="#ffffff", relief="flat", width=3)
        self.ear.pack(side="left", padx=(6, 0))

        assistant, self.memory = build_core(self.config, self.approve)
        transcriber = audio.Transcriber(self.config.stt_engine, self.config.whisper_model, self.config.whisper_device,
                                        self.config.whisper_server_url, self.config.language,
                                        data_dir() / "models" / "whisper")
        self.speaker = audio.Speaker(self.config.voice, self.config.speech_rate, self.config.language)
        self.controller = Controller(self.config, assistant, transcriber, self.speaker,
                                     on_state=lambda s, d: self.ui_q.put(("state", s, d)),
                                     on_entry=lambda r, t: self.ui_q.put(("entry", r, t)))
        self.inject = inject
        self.mic = audio.MicStream(self.controller.feed)
        self.tray = None
        self.island = ui.Island(self)
        self.root.after(100, self.pump)
        self.root.after(33, self.animate)

    # ------------------------------------------------------------ UI plumbing
    def pump(self) -> None:
        try:
            while True:
                kind, a, b = self.ui_q.get_nowait()
                if kind == "state":
                    self.render_state(a, b)
                elif kind == "entry":
                    self.append(a, b)
                elif kind == "call":
                    a()
        except queue.Empty:
            pass
        self.root.after(80, self.pump)

    def animate(self) -> None:
        """~30 fps while visible: orb, island and audio level (the level decays smoothly)."""
        t = time.monotonic()
        speaking = self.state == "speaking"
        target = self.controller.level if hasattr(self.controller, "level") else 0.0
        if speaking and not target:
            target = 0.35 + 0.25 * abs(__import__("math").sin(t * 7))
        self.level += (target - self.level) * 0.35
        if self.root.state() == "normal":
            self.orb.draw(self.state, self.level, t)
            self.label.config(bg=ui.mix("#101a30", ui.TINTS.get(self.state, "#3a7bff"), 0.25))
            self.clock.config(text=time.strftime("%H:%M"))
        if self.island.visible:
            label = STATE_LABELS.get(self.state, self.state)
            self.island.draw(self.state, label, self.detail_text if self.state in ("speaking", "tool", "error") else "", self.level, t)
        busy = self.state not in ("idle",) or self.island.visible
        self.root.after(33 if busy else 66, self.animate)

    def minimize_to_island(self) -> None:
        self.root.withdraw()
        self.island.show()

    def expand_from_island(self) -> None:
        self.island.hide()
        self.show()

    def render_state(self, state: str, detail: str) -> None:
        self.state = state
        if state in ("tool", "error"):
            self.detail_text = detail
        color = COLORS.get(state, "#3aa0ff")
        label = STATE_LABELS.get(state, state)
        if detail and state in ("thinking", "tool"):
            label += f" · {detail}"
        if state == "idle":
            label += f" · {self.controller.hint()}"
        self.label.config(text=label)
        self.ear.config(relief="sunken" if self.controller.listening_enabled else "flat")
        if self.tray:
            self.tray.title = f"JARVIS M5 — {label}"

    def append(self, role: str, text: str) -> None:
        self.log.config(state="normal")
        prefix = {"user": "Você: ", "jarvis": "Jarvis: ", "tool": "", "system": ""}.get(role, "")
        if role == "jarvis":
            self.detail_text = text
        self.log.insert("end", prefix + text + "\n\n", role)
        self.log.see("end")
        self.log.config(state="disabled")

    def on_ui(self, fn) -> None:
        self.ui_q.put(("call", fn, None))

    def send_text(self) -> None:
        text = self.entry.get().strip()
        self.entry.delete(0, "end")
        if text:
            self.controller.submit_text(text)

    def show(self) -> None:
        self.controller.maybe_briefing()
        self.root.deiconify()
        self.root.lift()
        self.root.attributes("-topmost", True)
        self.entry.focus_set()

    def hide(self) -> None:
        self.root.withdraw()

    def approve(self, tool: str, summary: str) -> bool:
        """Native confirmation dialog on the UI thread; the model's text can never approve."""
        from tkinter import messagebox

        result = {"ok": False}
        done = threading.Event()

        def ask():
            self.show()
            result["ok"] = messagebox.askyesno("JARVIS M5 — confirmar", f"Permitir esta ação?\n\n{summary}",
                                               parent=self.root, icon="warning")
            done.set()
        self.on_ui(ask)
        done.wait(120)  # no answer = refused
        return result["ok"]

    # ------------------------------------------------------------ tray + hotkey
    def start_tray(self) -> None:
        try:
            import pystray

            item = pystray.MenuItem
            menu = pystray.Menu(
                item("Mostrar JARVIS", lambda: self.on_ui(self.expand_from_island), default=True),
                item("Minimizar para a island", lambda: self.on_ui(self.minimize_to_island)),
                item(f"Falar ({self.config.hotkey})", lambda: self.controller.hotkey()),
                item("Briefing do dia agora", lambda: self.controller.maybe_briefing(force=True)),
                item("Parar de falar", lambda: self.controller.stop_speaking()),
                item("Escuta contínua", lambda: self.controller.toggle_listening(),
                     checked=lambda i: self.controller.listening_enabled),
                item("Abrir pasta de dados", lambda: os.startfile(data_dir()) if sys.platform == "win32" else None),
                item("Sair do JARVIS", lambda: self.on_ui(self.quit)),
            )
            self.tray = pystray.Icon("jarvis_m5", tray_image(), "JARVIS M5", menu)
            self.tray.run_detached()
        except Exception as e:
            self.append("system", f"Ícone da bandeja indisponível: {e}")

    def start_hotkey(self) -> None:
        try:
            from pynput import keyboard

            self.hk = keyboard.GlobalHotKeys({self.config.hotkey: lambda: self.controller.hotkey()})
            self.hk.start()
        except Exception as e:
            self.append("system", f"Atalho global indisponível: {e}")

    def quit(self) -> None:
        self.speaker.stop()
        try:
            self.mic.stop()
        except Exception:
            pass
        if self.tray:
            self.tray.stop()
        self.root.destroy()

    # ------------------------------------------------------------ run
    def run(self) -> int:
        if not self.inject:  # test runs stay headless-ish: no tray or global hotkey hooks
            self.start_tray()
            self.start_hotkey()
        self.controller.boot()
        if self.inject:
            threading.Thread(target=self._inject, daemon=True).start()
        else:
            try:
                self.mic.start()
            except Exception as e:
                self.append("system", f"Microfone indisponível: {e}")
        self.root.mainloop()
        return 0

    def _inject(self) -> None:
        while self.controller.state == "starting":
            time.sleep(0.1)
        pcm = audio.read_wav_16k(self.inject)
        self.controller.add("system", f"inject: {len(pcm) / audio.RATE:.1f}s de áudio de teste")
        t = time.monotonic()
        for i in range(0, len(pcm) - audio.CHUNK + 1, audio.CHUNK):
            self.controller.feed(pcm[i:i + audio.CHUNK])
            t += audio.CHUNK / audio.RATE
            time.sleep(max(0, t - time.monotonic()))
        # keep feeding silence so end-of-turn and follow-up timers run
        silence = __import__("numpy").zeros(audio.CHUNK, dtype="int16")
        while True:
            self.controller.feed(silence)
            t += audio.CHUNK / audio.RATE
            time.sleep(max(0, t - time.monotonic()))


# ---------------------------------------------------------------- CLI

def cmd_ask(text: str, yes: bool) -> int:
    config = Config.load()
    assistant, _ = build_core(config, lambda tool, s: yes or input(f"Permitir {s}? [s/N] ").lower().startswith("s"))
    t0 = time.monotonic()
    answer = assistant.handle(text, lambda k, p: print(f"  [{k}] {p}", file=sys.stderr) if k != "delta" else None)
    print(answer)
    print(f"  ({time.monotonic() - t0:.1f}s, modelo {assistant.model_for(text)})", file=sys.stderr)
    return 0


def cmd_doctor() -> int:
    config = Config.load()
    ok = True
    print(f"JARVIS M5 for Windows {__version__} · dados em {data_dir()}")
    try:
        models = Ollama(config.ollama_url).installed_models()
        for m in (config.main_model, config.fast_model):
            print(f"  {'✓' if m in models else '✗'} modelo {m}" + ("" if m in models else f"  →  ollama pull {m}"))
            ok &= m in models or m == config.fast_model
    except Exception as e:
        ok = False
        print(f"  ✗ Ollama em {config.ollama_url}: {e}  →  instale em https://ollama.com")
    try:
        import sounddevice as sd

        print(f"  ✓ microfone: {sd.query_devices(kind='input')['name']}")
    except Exception as e:
        ok = False
        print(f"  ✗ microfone: {e}")
    folder = Path(config.wake_models_dir) if config.wake_models_dir else data_dir() / "models" / "oww"
    have = all((folder / f).exists() for f in audio.OWW_FILES)
    print(f"  {'✓' if have else '•'} modelos de ativação em {folder}" + ("" if have else " (baixados na primeira execução)"))
    sp = audio.Speaker(config.voice, config.speech_rate)
    time.sleep(1.0)
    print(f"  • voz: {sp.voice_name or '(padrão do sistema)'}")
    return 0 if ok else 1


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="jarvis")
    sub = ap.add_subparsers(dest="cmd")
    a = sub.add_parser("ask")
    a.add_argument("text", nargs="+")
    a.add_argument("--yes", action="store_true", help="aprova ações que pedem confirmação")
    i = sub.add_parser("inject")
    i.add_argument("wav")
    sub.add_parser("doctor")
    args = ap.parse_args(argv)
    if args.cmd == "ask":
        return cmd_ask(" ".join(args.text), args.yes)
    if args.cmd == "doctor":
        return cmd_doctor()
    if not single_instance():
        return 0
    return App(inject=getattr(args, "wav", None)).run()
