"""Windows system integration: apps, volume, battery. Uses only public user-level APIs.

Functions degrade gracefully on other platforms so the core can be tested anywhere.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import unicodedata
from pathlib import Path

import psutil

IS_WINDOWS = sys.platform == "win32"

# Portuguese / common names → what to launch.
ALIASES = {
    "calculadora": "calc.exe", "calculator": "calc.exe",
    "bloco de notas": "notepad.exe", "notepad": "notepad.exe",
    "explorador de arquivos": "explorer.exe", "explorador": "explorer.exe", "arquivos": "explorer.exe",
    "file explorer": "explorer.exe",
    "configuracoes": "ms-settings:", "configurações": "ms-settings:", "settings": "ms-settings:",
    "paint": "mspaint.exe", "terminal": "wt.exe", "prompt de comando": "cmd.exe",
    "gerenciador de tarefas": "taskmgr.exe", "task manager": "taskmgr.exe",
    "navegador": "msedge.exe", "edge": "msedge.exe", "chrome": "chrome.exe", "google chrome": "chrome.exe",
    "spotify": "spotify:", "email": "outlookmail:", "e-mail": "outlookmail:", "relogio": "ms-clock:",
    "relógio": "ms-clock:", "camera": "microsoft.windows.camera:", "câmera": "microsoft.windows.camera:",
}
PROCESS_NAMES = {"calc.exe": ["CalculatorApp.exe", "Calculator.exe", "calc.exe"], "ms-settings:": ["SystemSettings.exe"],
                 "wt.exe": ["WindowsTerminal.exe"]}


def _fold(s: str) -> str:
    return "".join(c for c in unicodedata.normalize("NFD", s.lower()) if unicodedata.category(c) != "Mn").strip()


def _start_menu_dirs() -> list[Path]:
    dirs = []
    for env in ("PROGRAMDATA", "APPDATA"):
        base = os.environ.get(env)
        if base:
            dirs.append(Path(base) / "Microsoft" / "Windows" / "Start Menu" / "Programs")
    return [d for d in dirs if d.exists()]


def find_app(name: str) -> str | None:
    """Resolves a spoken app name to something os.startfile can open."""
    key = _fold(name)
    for alias, target in ALIASES.items():
        if _fold(alias) == key:
            return target
    best, best_score = None, 0.0
    for d in _start_menu_dirs():
        for lnk in d.rglob("*.lnk"):
            stem = _fold(lnk.stem)
            if "uninstall" in stem or "desinstalar" in stem:
                continue
            if stem == key:
                return str(lnk)
            if key in stem:
                score = len(key) / len(stem)
                if score > best_score:
                    best, best_score = str(lnk), score
    return best if best_score >= 0.4 else None


def open_app(name: str) -> str:
    target = find_app(name)
    if not target:
        raise LookupError(f"Não encontrei um aplicativo chamado “{name}”.")
    if IS_WINDOWS:
        os.startfile(target)  # noqa: S606 - opens a Start-menu shortcut or a known Windows app
    elif sys.platform == "darwin":
        subprocess.run(["open", "-a", name], check=True)
    else:
        raise OSError("Abrir aplicativos só é suportado no Windows.")
    return Path(target).stem if target.endswith(".lnk") else target


def _matching_processes(name: str) -> list[psutil.Process]:
    key = _fold(name)
    target = ALIASES.get(key) or ALIASES.get(name.lower())
    exe_names = {n.lower() for n in PROCESS_NAMES.get(target or "", [])}
    if target and target.endswith(".exe"):
        exe_names.add(target.lower())
    out = []
    for p in psutil.process_iter(["name", "pid"]):
        pname = (p.info.get("name") or "").lower()
        if pname in exe_names or _fold(Path(pname).stem) == key.replace(" ", ""):
            out.append(p)
    return out


def quit_app(name: str) -> int:
    """Asks the app to close (WM_CLOSE), like clicking its X: it can still ask to save. Never force-kills."""
    procs = _matching_processes(name)
    if not procs:
        raise LookupError(f"“{name}” não está aberto.")
    pids = {p.pid for p in procs}
    if IS_WINDOWS:
        import ctypes
        from ctypes import wintypes

        user32 = ctypes.windll.user32
        WM_CLOSE = 0x0010
        closed = 0

        @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        def cb(hwnd, _):
            nonlocal closed
            pid = wintypes.DWORD()
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
            if pid.value in pids and user32.IsWindowVisible(hwnd):
                user32.PostMessageW(hwnd, WM_CLOSE, 0, 0)
                closed += 1
            return True

        user32.EnumWindows(cb, 0)
        return closed
    for p in procs:
        p.terminate()  # SIGTERM elsewhere: also a polite request
    return len(procs)


def running_apps() -> list[str]:
    names = set()
    if IS_WINDOWS:
        import ctypes
        from ctypes import wintypes

        user32 = ctypes.windll.user32
        pids = set()

        @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        def cb(hwnd, _):
            if user32.IsWindowVisible(hwnd) and user32.GetWindowTextLengthW(hwnd) > 0:
                pid = wintypes.DWORD()
                user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
                pids.add(pid.value)
            return True

        user32.EnumWindows(cb, 0)
        for pid in pids:
            try:
                names.add(Path(psutil.Process(pid).name()).stem)
            except psutil.Error:
                pass
    else:
        for p in psutil.process_iter(["name"]):
            if p.info.get("name"):
                names.add(p.info["name"])
    return sorted(names, key=str.lower)


def system_status() -> dict:
    vm = psutil.virtual_memory()
    status = {"cpu_percent": psutil.cpu_percent(interval=0.3), "memory_used_gb": round(vm.used / 2**30, 1),
              "memory_total_gb": round(vm.total / 2**30, 1)}
    bat = psutil.sensors_battery() if hasattr(psutil, "sensors_battery") else None
    if bat:
        status["battery_percent"] = round(bat.percent)
        status["charging"] = bool(bat.power_plugged)
    disk = psutil.disk_usage(os.environ.get("SYSTEMDRIVE", "C:") + "\\" if IS_WINDOWS else "/")
    status["disk_free_gb"] = round(disk.free / 2**30, 1)
    return status


def set_volume(percent: int) -> int:
    percent = max(0, min(100, int(percent)))
    if IS_WINDOWS:
        from comtypes import CLSCTX_ALL
        from pycaw.pycaw import AudioUtilities, IAudioEndpointVolume

        dev = AudioUtilities.GetSpeakers()
        iface = dev.Activate(IAudioEndpointVolume._iid_, CLSCTX_ALL, None)
        vol = iface.QueryInterface(IAudioEndpointVolume)
        vol.SetMute(0, None)
        vol.SetMasterVolumeLevelScalar(percent / 100, None)
    elif sys.platform == "darwin":
        subprocess.run(["osascript", "-e", f"set volume output volume {percent}"], check=True)
    else:
        raise OSError("Volume só é suportado no Windows.")
    return percent
