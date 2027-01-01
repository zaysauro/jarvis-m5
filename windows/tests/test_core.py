import json
import threading

import pytest

from jarvis_win.config import Config
from jarvis_win.llm import classify
from jarvis_win.memory import MemoryStore
from jarvis_win.text import SentenceChunker, WakePhrase, clean_for_speech, is_meaningful
from jarvis_win.tools import CONFIRM, SAFE, AuditLog, Tool, ToolRegistry


@pytest.fixture(autouse=True)
def home(tmp_path, monkeypatch):
    monkeypatch.setenv("JARVIS_HOME", str(tmp_path))
    return tmp_path


def test_config_roundtrip(home):
    c = Config.load()
    assert (home / "config.json").exists()
    c.wake_phrase = "Ei Jarvis"
    c.save()
    assert Config.load().wake_phrase == "Ei Jarvis"
    assert not Config.load().uses_openwakeword
    raw = json.loads((home / "config.json").read_text(encoding="utf-8"))
    raw["unknown_key"] = 1
    (home / "config.json").write_text(json.dumps(raw), encoding="utf-8")
    assert Config.load().wake_phrase == "Ei Jarvis"


def test_memory_add_search_update_delete(home):
    m = MemoryStore(home / "m.sqlite")
    a = m.add("Meu apelido é Chefe", "profile")
    assert m.add("meu apelido é chefe", "profile") == a  # dedupe
    m.add("Prefiro respostas curtas", "preference")
    m.add("O carro fica na garagem 2")
    hits = m.search("qual é o meu apelido?")
    assert hits and hits[0][0].id == a
    assert {x.category for x in m.pinned()} == {"profile", "preference"}
    assert m.update(a, "Meu apelido é Capitão")
    assert "Capitão" in m.search("apelido")[0][0].content
    assert m.delete(a) and not m.delete(a)


def test_router():
    assert classify("Jarvis, abra a calculadora") == "simple"
    assert classify("ajuste o volume para 30") == "simple"
    assert classify("Explique como funciona um motor elétrico") == "complex"
    assert classify("qual é o meu apelido?") == "complex"


def test_chunker_and_cleaning():
    c = SentenceChunker()
    out = c.push("Olá! Tudo bem? ")
    out += c.push("Um motor elétrico **converte** energia. Depois")
    out += c.flush()
    assert out[0] == "Olá! Tudo bem?"
    assert "converte" in out[1] and "**" not in out[1]
    assert out[-1] == "Depois"
    assert clean_for_speech("<think>x</think>- item `a`") == "item a"


def test_wake_phrase():
    assert WakePhrase.is_hey_jarvis("Hey, Jarvis!")
    assert WakePhrase.match("Ei Jarvis, abra as notas.", "Ei Jarvis")[0]
    assert WakePhrase.match("ei jarves", "Ei Jarvis")[0]
    assert not WakePhrase.match("hoje o dia está bonito", "Ei Jarvis")[0]
    assert WakePhrase.strip_leading_wake("Ei Jarvis, abra as notas.", "Ei Jarvis") == "abra as notas."
    assert WakePhrase.strip_leading_wake("Que horas são?", "Hey Jarvis") == "Que horas são?"


def test_is_meaningful():
    assert not is_meaningful("...")
    assert not is_meaningful("Obrigado.")
    assert is_meaningful("Abra o Safari")


def test_registry_policy(home):
    asked = []
    reg = ToolRegistry(AuditLog(home / "audit.jsonl"), lambda t, s: asked.append(t) or False)
    reg.register(Tool("safe_one", "", {"type": "object", "properties": {}}, SAFE, lambda a: "ok"))
    reg.register(Tool("danger", "", {"type": "object", "properties": {}}, CONFIRM, lambda a: "done"))
    assert reg.execute("safe_one", {}) == (True, "ok")
    ok, msg = reg.execute("danger", {})
    assert not ok and asked == ["danger"]
    assert not reg.execute("nope", {})[0]
    lines = [json.loads(x) for x in (home / "audit.jsonl").read_text(encoding="utf-8").splitlines()]
    assert [x["event"] for x in lines] == ["tool", "approval", "refused"]


def test_speaker_stop_is_immediate(monkeypatch):
    # The queue logic must not hang when stopped; uses the dev fallback on non-Windows.
    import sys
    if sys.platform == "win32":
        pytest.skip("SAPI path tested manually")
    from jarvis_win import audio
    monkeypatch.setattr(audio.subprocess, "Popen", lambda args: type("P", (), {"poll": lambda s: None, "terminate": lambda s: None})())
    sp = audio.Speaker()
    sp.enqueue("uma frase")
    sp.enqueue("outra frase")
    sp.stop()
    done = threading.Event()
    threading.Thread(target=lambda: (sp.wait_until_done(), done.set()), daemon=True).start()
    assert done.wait(2)


def test_action_guard_and_urls():
    from jarvis_win import personal

    assert personal.is_unbacked("abra o youtube", "Pronto, abri o YouTube.", [])
    assert not personal.is_unbacked("abra o youtube", "Pronto, abri o YouTube.", ["open_website"])
    assert not personal.is_unbacked("qual a capital da França?", "Paris, pronto.", [])
    assert personal.normalize_url("youtube") == "https://youtube.com"
    assert personal.normalize_url("receitas de bolo") is None
    assert personal.stock_symbol("petr4") == "PETR4.SA" and personal.stock_symbol("ibov") == "^BVSP"


def test_speaker_without_audio_never_blocks(monkeypatch):
    """A broken voice engine (e.g. no audio device) must not leave the assistant stuck in "speaking"."""
    import threading
    import time
    from jarvis_win import audio

    def broken(self):
        self.q.get()
        raise RuntimeError("no audio device")

    monkeypatch.setattr(audio.sys, "platform", "win32")
    monkeypatch.setattr(audio.Speaker, "_sapi_loop", broken)
    sp = audio.Speaker()
    for text in ("primeira", "segunda"):
        sp.enqueue(text)
        t = threading.Thread(target=sp.wait_until_done, daemon=True)
        t.start()
        t.join(3)
        assert not t.is_alive(), "wait_until_done blocked"
    assert "no audio device" in sp.error
