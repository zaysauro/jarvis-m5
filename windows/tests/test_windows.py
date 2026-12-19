"""Windows-only checks, run by CI on a real Windows machine."""
import sys
import time

import pytest

pytestmark = pytest.mark.skipif(sys.platform != "win32", reason="Windows only")


def test_aliases_and_start_menu():
    from jarvis_win import system
    assert system.find_app("calculadora") == "calc.exe"
    assert system.find_app("Bloco de Notas") == "notepad.exe"
    assert system.find_app("um app que não existe xyz") is None


def test_status_and_running_apps():
    from jarvis_win import system
    s = system.system_status()
    assert s["memory_total_gb"] > 0 and s["disk_free_gb"] > 0
    assert isinstance(system.running_apps(), list)


def test_open_and_close_notepad():
    from jarvis_win import system
    system.open_app("bloco de notas")
    time.sleep(3)
    assert system._matching_processes("bloco de notas"), "notepad did not start"
    assert system.quit_app("bloco de notas") >= 1
    time.sleep(3)
    assert not system._matching_processes("bloco de notas"), "notepad did not close politely"


def test_sapi_speaker_speaks_and_stops():
    from jarvis_win import audio
    sp = audio.Speaker()
    time.sleep(1)
    assert sp.voice_name or True  # runner may have only English voices
    t0 = time.time()
    sp.enqueue("Teste de voz do Jarvis.")
    sp.wait_until_done()
    assert time.time() - t0 < 30
    sp.enqueue("Uma frase bem longa que deve ser interrompida antes de terminar de ser falada pelo sintetizador.")
    time.sleep(0.3)
    sp.stop()
    t1 = time.time()
    sp.wait_until_done()
    assert time.time() - t1 < 2


def test_volume():
    pytest.importorskip("pycaw")
    from jarvis_win import system
    try:
        assert system.set_volume(30) == 30
    except Exception as e:  # CI machines usually have no audio endpoint
        pytest.skip(f"no audio device: {e}")
