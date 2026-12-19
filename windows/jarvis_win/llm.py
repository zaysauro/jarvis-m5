"""Ollama client with streaming and tool calls (port of LLM.swift), plus the model router."""
from __future__ import annotations

import json
import re
import threading
from dataclasses import dataclass, field
from typing import Callable, Optional

import requests


@dataclass
class ToolCall:
    id: str
    name: str
    arguments: dict


@dataclass
class Reply:
    content: str
    tool_calls: list[ToolCall] = field(default_factory=list)


class Cancelled(Exception):
    pass


class Ollama:
    def __init__(self, url: str, keep_alive: str = "15m"):
        self.url = url.rstrip("/")
        self.keep_alive = keep_alive

    def installed_models(self) -> list[str]:
        r = requests.get(f"{self.url}/api/tags", timeout=5)
        r.raise_for_status()
        return [m["name"] for m in r.json().get("models", [])]

    def preload(self, model: str) -> None:
        requests.post(f"{self.url}/api/generate", json={"model": model, "keep_alive": self.keep_alive}, timeout=300)

    def embed(self, model: str, text: str) -> Optional[list[float]]:
        r = requests.post(f"{self.url}/api/embed", json={"model": model, "input": text}, timeout=30)
        r.raise_for_status()
        e = r.json().get("embeddings") or []
        return e[0] if e else None

    def chat_stream(self, model: str, messages: list[dict], tools: list[dict] | None = None,
                    on_delta: Callable[[str], None] | None = None,
                    cancel: threading.Event | None = None) -> Reply:
        body = {"model": model, "messages": messages, "stream": True, "think": False, "keep_alive": self.keep_alive}
        if tools:
            body["tools"] = tools
        content, calls = [], []
        in_think = False
        with requests.post(f"{self.url}/api/chat", json=body, stream=True, timeout=(5, 600)) as r:
            r.raise_for_status()
            for line in r.iter_lines():
                if cancel is not None and cancel.is_set():
                    raise Cancelled()
                if not line:
                    continue
                obj = json.loads(line)
                if "error" in obj:
                    raise RuntimeError(obj["error"])
                msg = obj.get("message") or {}
                piece = msg.get("content") or ""
                # Drop <think> blocks if a model emits them despite think:false.
                if "<think>" in piece:
                    in_think = True
                    piece = piece.split("<think>")[0]
                if in_think:
                    if "</think>" in (msg.get("content") or ""):
                        in_think = False
                        piece = (msg.get("content") or "").split("</think>", 1)[1]
                    else:
                        piece = ""
                if piece:
                    content.append(piece)
                    if on_delta:
                        on_delta(piece)
                for i, tc in enumerate(msg.get("tool_calls") or []):
                    fn = tc.get("function", {})
                    args = fn.get("arguments") or {}
                    if isinstance(args, str):
                        try:
                            args = json.loads(args)
                        except ValueError:
                            args = {}
                    calls.append(ToolCall(id=f"call_{len(calls) + i}", name=fn.get("name", ""), arguments=args))
                if obj.get("done"):
                    break
        return Reply(content="".join(content).strip(), tool_calls=calls)


_COMMAND_VERBS = {"abra", "abre", "abrir", "feche", "fecha", "fechar", "aumente", "aumenta", "diminua", "diminui",
                  "ajuste", "ajusta", "coloque", "coloca", "liste", "lista", "mostre", "mostra", "inicie", "inicia",
                  "open", "close", "quit", "launch", "start", "list", "show", "set", "mute"}
_FILLER = {"jarvis", "ei", "hey", "ok", "por", "favor", "please"}


def classify(text: str) -> str:
    """'simple' requests (direct commands) go to the fast model; everything else to the main one."""
    words = [w for w in re.findall(r"[\wÀ-ÿ]+", text.lower()) if w not in _FILLER]
    if words and len(words) <= 12 and words[0] in _COMMAND_VERBS:
        return "simple"
    return "complex"
