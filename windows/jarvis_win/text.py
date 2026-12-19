"""Text helpers shared by the voice pipeline (ports of the macOS SpeechText.swift)."""
from __future__ import annotations

import re
import unicodedata

_HALLUCINATIONS = {"", "...", "obrigado.", "obrigada.", "legendas pela comunidade amara.org",
                   "thank you.", "thanks for watching!", "tchau.", "e aí", "[música]", "(música)"}


def is_meaningful(text: str) -> bool:
    t = text.strip().lower()
    if t in _HALLUCINATIONS:
        return False
    return sum(ch.isalpha() for ch in t) >= 2


def clean_for_speech(text: str) -> str:
    t = re.sub(r"<think>.*?</think>", "", text, flags=re.S)
    t = re.sub(r"```.*?```", " ", t, flags=re.S)
    t = re.sub(r"[*_`#>]+", "", t)
    t = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", t)
    t = re.sub(r"^\s*[-•]\s+", "", t, flags=re.M)
    return re.sub(r"[ \t]+", " ", t).strip()


class SentenceChunker:
    """Turns streamed text into speakable sentences."""

    def __init__(self, min_length: int = 12, max_length: int = 180):
        self.buf = ""
        self.min_length = min_length
        self.max_length = max_length

    def push(self, delta: str) -> list[str]:
        self.buf += delta
        out: list[str] = []
        while True:
            cut = self._find_cut()
            if cut is None:
                break
            piece, self.buf = self.buf[:cut], self.buf[cut:]
            piece = clean_for_speech(piece)
            if piece:
                out.append(piece)
        return out

    def flush(self) -> list[str]:
        piece = clean_for_speech(self.buf)
        self.buf = ""
        return [piece] if piece else []

    def _find_cut(self) -> int | None:
        b = self.buf
        for m in re.finditer(r"[.!?…;:](?=\s)|\n", b):
            end = m.end()
            if len(b[:end].strip()) >= self.min_length:
                return end
        if len(b) > self.max_length:
            window = b[: self.max_length]
            i = window.rfind(",")
            if i < self.min_length:
                i = window.rfind(" ")
            return (i + 1) if i > 0 else self.max_length
        return None


def _fold(s: str) -> str:
    s = unicodedata.normalize("NFD", s.lower())
    return "".join(c for c in s if unicodedata.category(c) != "Mn")


def _words(s: str) -> list[str]:
    return re.findall(r"[a-z0-9]+", _fold(s))


class WakePhrase:
    @staticmethod
    def levenshtein(a: str, b: str) -> int:
        prev = list(range(len(b) + 1))
        for i, ca in enumerate(a, 1):
            cur = [i]
            for j, cb in enumerate(b, 1):
                cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
            prev = cur
        return prev[-1]

    @staticmethod
    def is_hey_jarvis(phrase: str) -> bool:
        return _words(phrase) == ["hey", "jarvis"]

    @classmethod
    def _word_ok(cls, heard: str, want: str) -> bool:
        allowed = 1 if len(want) <= 3 else 2
        return cls.levenshtein(heard, want) <= allowed

    @classmethod
    def match(cls, text: str, phrase: str) -> tuple[bool, int]:
        """Returns (matched, index of the first word after the phrase)."""
        heard, want = _words(text), _words(phrase)
        if not want:
            return False, 0
        for start in range(0, min(3, max(0, len(heard) - len(want) + 1))):
            if all(cls._word_ok(heard[start + k], w) for k, w in enumerate(want)):
                return True, start + len(want)
        return False, 0

    @classmethod
    def strip_leading_wake(cls, text: str, phrase: str) -> str:
        matched, idx = cls.match(text, phrase)
        if not matched:
            return text.strip()
        # Drop the first idx words of the original text, keeping its punctuation/accents.
        tokens = re.findall(r"\S+", text)
        count = 0
        for i, tok in enumerate(tokens):
            count += len(_words(tok))
            if count >= idx:
                rest = " ".join(tokens[i + 1:])
                return rest.lstrip(" ,.!?;:").strip()
        return ""
