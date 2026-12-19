"""Persistent memory in SQLite (port of MemoryStore.swift). Embeddings are optional (Ollama)."""
from __future__ import annotations

import json
import math
import re
import sqlite3
import threading
import time
import unicodedata
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Optional

Embedder = Callable[[str], Optional[list[float]]]

_STOP = set("a o os as de da do das dos e em no na nos nas um uma uns umas que eu meu minha me mim "
            "voce você seu sua para por com se ao à é the of to and in is my i you".split())


def _tokens(s: str) -> set[str]:
    s = "".join(c for c in unicodedata.normalize("NFD", s.lower()) if unicodedata.category(c) != "Mn")
    return {w for w in re.findall(r"[a-z0-9]+", s) if w not in _STOP and len(w) > 1}


@dataclass
class Memory:
    id: int
    category: str
    content: str
    source: str
    created_at: float
    updated_at: float


class MemoryStore:
    def __init__(self, path: Path, embedder: Embedder | None = None):
        self.lock = threading.Lock()
        self.db = sqlite3.connect(str(path), check_same_thread=False)
        self.embedder = embedder
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS memories(id INTEGER PRIMARY KEY, category TEXT NOT NULL, content TEXT NOT NULL,
                source TEXT NOT NULL DEFAULT 'user', created_at REAL NOT NULL, updated_at REAL NOT NULL, embedding TEXT);
            CREATE TABLE IF NOT EXISTS messages(id INTEGER PRIMARY KEY, role TEXT NOT NULL, content TEXT NOT NULL, created_at REAL NOT NULL);
        """)
        self.db.commit()

    def _embed(self, text: str) -> Optional[list[float]]:
        if not self.embedder:
            return None
        try:
            return self.embedder(text)
        except Exception:
            return None

    def add(self, content: str, category: str = "fact", source: str = "user") -> int:
        content = content.strip()
        with self.lock:
            row = self.db.execute("SELECT id FROM memories WHERE lower(content)=lower(?)", (content,)).fetchone()
            if row:
                return row[0]
            now = time.time()
            emb = self._embed(content)
            cur = self.db.execute(
                "INSERT INTO memories(category,content,source,created_at,updated_at,embedding) VALUES(?,?,?,?,?,?)",
                (category, content, source, now, now, json.dumps(emb) if emb else None))
            self.db.commit()
            return cur.lastrowid

    def update(self, mid: int, content: str) -> bool:
        with self.lock:
            emb = self._embed(content)
            cur = self.db.execute("UPDATE memories SET content=?, updated_at=?, embedding=? WHERE id=?",
                                  (content.strip(), time.time(), json.dumps(emb) if emb else None, mid))
            self.db.commit()
            return cur.rowcount > 0

    def delete(self, mid: int) -> bool:
        with self.lock:
            cur = self.db.execute("DELETE FROM memories WHERE id=?", (mid,))
            self.db.commit()
            return cur.rowcount > 0

    def all(self) -> list[Memory]:
        with self.lock:
            rows = self.db.execute("SELECT id,category,content,source,created_at,updated_at FROM memories ORDER BY id").fetchall()
        return [Memory(*r) for r in rows]

    def pinned(self) -> list[Memory]:
        return [m for m in self.all() if m.category in ("preference", "profile")]

    def search(self, query: str, limit: int = 5, min_score: float = 0.35) -> list[tuple[Memory, float]]:
        q_tokens = _tokens(query)
        q_emb = self._embed(query)
        with self.lock:
            rows = self.db.execute("SELECT id,category,content,source,created_at,updated_at,embedding FROM memories").fetchall()
        scored = []
        for r in rows:
            m = Memory(*r[:6])
            score = 0.0
            if q_emb and r[6]:
                score = _cosine(q_emb, json.loads(r[6]))
            t = _tokens(m.content)
            if q_tokens and t:
                overlap = len(q_tokens & t) / len(q_tokens)
                if overlap > 0:
                    score = max(score, 0.4 + 0.6 * overlap)
            if score >= min_score:
                scored.append((m, score))
        scored.sort(key=lambda x: -x[1])
        return scored[:limit]

    def log_message(self, role: str, content: str) -> None:
        with self.lock:
            self.db.execute("INSERT INTO messages(role,content,created_at) VALUES(?,?,?)", (role, content, time.time()))
            self.db.commit()

    def recent_messages(self, limit: int = 12) -> list[tuple[str, str]]:
        with self.lock:
            rows = self.db.execute("SELECT role,content FROM messages ORDER BY id DESC LIMIT ?", (limit,)).fetchall()
        return list(reversed(rows))


def _cosine(a: list[float], b: list[float]) -> float:
    if len(a) != len(b) or not a:
        return 0.0
    dot = sum(x * y for x, y in zip(a, b))
    na, nb = math.sqrt(sum(x * x for x in a)), math.sqrt(sum(y * y for y in b))
    return dot / (na * nb) if na and nb else 0.0
