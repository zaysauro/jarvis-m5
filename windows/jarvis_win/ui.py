"""Futuristic look for the Windows port: animated holographic orb, glass-like panel and a top-of-screen island.

Everything is drawn with tkinter. On Windows 11 the panel and island get real acrylic blur when the optional
`pywinstyles` package is installed; otherwise they use a translucent dark window (-alpha) with rounded corners
cut out with a transparent key color.
"""
from __future__ import annotations

import math
import sys
import time

BG = "#070d1a"          # panel background
KEY = "#010203"         # transparent key color (Windows): pixels of this color are see-through
TINTS = {"idle": "#3a7bff", "starting": "#3a7bff", "listening": "#4de0ff", "follow_up": "#4de0ff",
         "transcribing": "#9e6bff", "thinking": "#9e6bff", "tool": "#ffb847", "speaking": "#52ffbd", "error": "#ff5c66"}


def mix(c1: str, c2: str, t: float) -> str:
    """Blend two #rrggbb colors (tkinter has no alpha, so glows are faked by blending toward the background)."""
    t = max(0.0, min(1.0, t))
    a = [int(c1[i:i + 2], 16) for i in (1, 3, 5)]
    b = [int(c2[i:i + 2], 16) for i in (1, 3, 5)]
    return "#%02x%02x%02x" % tuple(round(x + (y - x) * t) for x, y in zip(a, b))


def rounded_rect(cv, x1, y1, x2, y2, r, **kw):
    pts = [x1 + r, y1, x2 - r, y1, x2, y1, x2, y1 + r, x2, y2 - r, x2, y2, x2 - r, y2, x1 + r, y2, x1, y2, x1, y2 - r,
           x1, y1 + r, x1, y1]
    return cv.create_polygon(pts, smooth=True, **kw)


def apply_glass(win) -> None:
    """Acrylic/Mica blur on Windows 11 when pywinstyles is available (optional)."""
    if sys.platform != "win32":
        return
    try:
        import pywinstyles  # type: ignore

        pywinstyles.apply_style(win, "acrylic")
    except Exception:
        win.attributes("-alpha", 0.94)


class Orb:
    """Rotating HUD arcs, a spectrum ring that follows the audio level, orbiting satellites and a glowing core."""

    def __init__(self, cv, cx: float, cy: float, r: float, bars: int = 60):
        self.cv, self.cx, self.cy, self.r = cv, cx, cy, r
        self.glow = [cv.create_oval(0, 0, 0, 0, outline="", fill=BG) for _ in range(6)]
        self.bars = [cv.create_line(0, 0, 0, 0, width=2, capstyle="round") for _ in range(bars)]
        self.arcs = [cv.create_arc(0, 0, 0, 0, style="arc", width=w, dash=d) for w, d in ((2, ()), (1, (2, 4)), (2, ()), (1, (2, 3)))]
        self.sats = [cv.create_oval(0, 0, 0, 0, outline="", fill="white") for _ in range(3)]
        self.core = [cv.create_oval(0, 0, 0, 0, outline="") for _ in range(4)]

    def draw(self, state: str, level: float, t: float) -> None:
        cv, cx, cy, r = self.cv, self.cx, self.cy, self.r
        tint = TINTS.get(state, TINTS["idle"])
        busy = state in ("thinking", "tool", "transcribing", "speaking", "starting")
        listening = state in ("listening", "follow_up")
        speed = 1.0 if busy else (0.6 if listening else 0.18)
        audio = min(1.0, level * 1.4)
        breathe = 0.5 + 0.5 * math.sin(t * (3 if busy else 1.1))
        for i, g in enumerate(self.glow):                       # soft glow: concentric blended discs
            gr = r * (1.0 - i * 0.07) * (0.85 + 0.1 * breathe + 0.15 * audio)
            cv.coords(g, cx - gr, cy - gr, cx + gr, cy + gr)
            cv.itemconfig(g, fill=mix(BG, tint, 0.05 + i * 0.045))
        n = len(self.bars)
        for i, b in enumerate(self.bars):
            a = i / n * 2 * math.pi
            wave = 0.5 + 0.5 * math.sin(a * 6 + t * 5 * speed) * math.cos(a * 3 - t * 3 * speed)
            h = r * (0.04 + 0.18 * audio * wave + (0.04 * wave if busy else 0.012 * breathe))
            inner = r * 0.6
            cv.coords(b, cx + math.cos(a) * inner, cy + math.sin(a) * inner,
                      cx + math.cos(a) * (inner + h), cy + math.sin(a) * (inner + h))
            cv.itemconfig(b, fill=mix(BG, tint, 0.35 + 0.6 * wave))
        for k, (arc, (f, span, d)) in enumerate(zip(self.arcs, ((0.92, 250, 1), (0.84, 130, -1.6), (0.76, 200, 2.3), (0.5, 290, -0.9)))):
            rr = r * f
            cv.coords(arc, cx - rr, cy - rr, cx + rr, cy + rr)
            cv.itemconfig(arc, start=(t * speed * d * 35 + k * 97) % 360, extent=span, outline=mix(BG, tint, 0.85))
        for k, s in enumerate(self.sats):                       # satellites on tilted elliptical orbits
            tilt = k * math.pi / 3 + t * 0.05
            ang = t * speed * (1.6 + 0.4 * k) * 1.4 + k * 2
            px, py = r * 0.98 * math.cos(ang), r * 0.3 * math.sin(ang)
            sx, sy = cx + px * math.cos(tilt) - py * math.sin(tilt), cy + px * math.sin(tilt) + py * math.cos(tilt)
            sr = 2.2 + 1.5 * audio
            cv.coords(s, sx - sr, sy - sr, sx + sr, sy + sr)
        cr = r * (0.3 + 0.035 * breathe + 0.12 * audio)
        for i, c in enumerate(self.core):
            rr = cr * (1 - i * 0.22)
            cv.coords(c, cx - rr, cy - rr, cx + rr, cy + rr)
            cv.itemconfig(c, fill=mix(tint, "#ffffff", i * 0.3))


class Island:
    """Minimized JARVIS: a capsule at the top center of the screen with a live mini orb and the current state."""

    W, H = 440, 64

    def __init__(self, app):
        tk = app.tk
        self.app = app
        self.win = tk.Toplevel(app.root)
        self.win.withdraw()
        self.win.overrideredirect(True)
        self.win.attributes("-topmost", True)
        bg = KEY if sys.platform == "win32" else BG
        self.win.configure(bg=bg)
        if sys.platform == "win32":
            self.win.attributes("-transparentcolor", KEY)
            self.win.attributes("-alpha", 0.95)
        self.cv = tk.Canvas(self.win, width=self.W, height=self.H, bg=bg, highlightthickness=0)
        self.cv.pack()
        self.border = rounded_rect(self.cv, 2, 2, self.W - 2, self.H - 2, 30, fill=BG, outline=TINTS["idle"], width=1.5)
        self.orb = Orb(self.cv, 32, self.H / 2, 20, bars=24)
        self.title = self.cv.create_text(62, 18, anchor="w", text="JARVIS", fill="#cfe4ff", font=("Consolas", 9, "bold"))
        self.label = self.cv.create_text(118, 18, anchor="w", text="Pronto", fill="#e6f0ff", font=("Segoe UI", 10))
        self.detail = self.cv.create_text(62, 42, anchor="w", text="", fill="#ffffff", font=("Segoe UI", 10), width=self.W - 110)
        self.bars = [self.cv.create_line(0, 0, 0, 0, width=3, capstyle="round") for _ in range(5)]
        self.expand_btn = self.cv.create_text(self.W - 22, self.H / 2, text="⤢", fill="#9fb4d0", font=("Segoe UI Symbol", 13))
        self.cv.bind("<Button-1>", lambda e: app.expand_from_island())
        self.visible = False

    def show(self) -> None:
        sw = self.win.winfo_screenwidth()
        self.win.geometry(f"{self.W}x{self.H}+{(sw - self.W) // 2}+8")
        self.win.deiconify()
        self.win.lift()
        self.visible = True
        apply_glass(self.win) if sys.platform != "win32" else None

    def hide(self) -> None:
        self.win.withdraw()
        self.visible = False

    def draw(self, state: str, label: str, detail: str, level: float, t: float) -> None:
        tint = TINTS.get(state, TINTS["idle"])
        busy = state in ("thinking", "tool", "transcribing", "speaking", "listening", "follow_up")
        glow = 0.55 + 0.45 * math.sin(t * (4 if busy else 1.5))
        self.cv.itemconfig(self.border, outline=mix(BG, tint, glow))
        self.cv.itemconfig(self.title, fill=tint)
        self.cv.itemconfig(self.label, text=label)
        self.cv.itemconfig(self.detail, text=(detail[-110:] if detail else ""))
        self.cv.coords(self.title, 62, 18 if detail else self.H / 2)
        self.cv.coords(self.label, 118, 18 if detail else self.H / 2)
        self.orb.draw(state, level, t)
        for i, b in enumerate(self.bars):
            w = 0.5 + 0.5 * math.sin(t * (6 + i) + i * 1.3)
            h = 4 + (14 * (0.25 + min(1, level * 1.6)) * w if busy else 0)
            x = self.W - 70 + i * 6
            self.cv.coords(b, x, self.H / 2 - h / 2, x, self.H / 2 + h / 2)
            self.cv.itemconfig(b, fill=tint)


def now() -> float:
    return time.monotonic()
