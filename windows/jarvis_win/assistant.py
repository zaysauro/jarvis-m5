"""Conversation loop: system prompt with memories, model routing, tool rounds, streaming (port of Assistant.swift)."""
from __future__ import annotations

import json
import threading
import time
from typing import Callable

from . import personal
from .config import Config
from .llm import Ollama, classify
from .memory import MemoryStore
from .tools import ToolRegistry

Event = Callable[[str, str], None]  # (kind, payload): thinking | tool_started | tool_finished | delta

_WEEKDAYS = ["segunda-feira", "terça-feira", "quarta-feira", "quinta-feira", "sexta-feira", "sábado", "domingo"]
_MONTHS = ["janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro",
           "novembro", "dezembro"]


class Assistant:
    def __init__(self, config: Config, llm: Ollama, memory: MemoryStore, tools: ToolRegistry):
        self.config, self.llm, self.memory, self.tools = config, llm, memory, tools
        self.history: list[dict] = []
        self.fast_available = bool(config.fast_model)

    def warm_up(self) -> None:
        try:
            installed = self.llm.installed_models()
        except Exception:
            return
        if self.config.fast_model and self.config.fast_model not in installed:
            self.fast_available = False
        for m in {self.config.main_model, self.config.fast_model if self.fast_available else None} - {None}:
            try:
                self.llm.preload(m)
            except Exception:
                pass

    def model_for(self, text: str) -> str:
        if self.fast_available and classify(text) == "simple":
            return self.config.fast_model
        return self.config.main_model

    def system_prompt(self, user_text: str) -> str:
        now = time.localtime()
        date = f"{_WEEKDAYS[now.tm_wday]}, {now.tm_mday} de {_MONTHS[now.tm_mon - 1]} de {now.tm_year}, {now.tm_hour:02d}:{now.tm_min:02d}"
        facts = {m.id: m for m in self.memory.pinned()}
        for m, _ in self.memory.search(user_text, limit=5):
            facts[m.id] = m
        mem = "\n".join(f"- #{m.id} [{m.category}] {m.content}" for m in facts.values()) or "- (nenhum)"
        name = self.config.assistant_name
        return (
            f"Você é {name}, o assistente pessoal de IA que vive no computador Windows do usuário.\n"
            "Personalidade: inteligente, profissional, calmo, conciso e natural. Fale como uma pessoa, não como um robô.\n"
            "Responda sempre em português do Brasil, a não ser que o usuário fale outro idioma.\n"
            "Suas respostas são faladas em voz alta: use no máximo 2 ou 3 frases curtas, sem markdown, listas, emojis ou URLs.\n"
            "Você tem acesso real ao computador pelas ferramentas: abrir sites (open_website), pesquisar no navegador (browser_search), "
            "abrir e fechar apps. Para qualquer ação, chame a ferramenta. Nunca diga que fez algo sem que a ferramenta tenha confirmado.\n"
            "Tempo: weather. Ações: stocks (só informe alta/baixa e números; nunca recomende comprar ou vender).\n"
            "Para bateria, CPU, memória, disco, volume ou apps abertos, chame a ferramenta: nunca invente números.\n"
            "Quando o usuário contar uma preferência, um dado pessoal ou pedir para lembrar algo, use a ferramenta remember.\n"
            "Para corrigir ou apagar uma memória, primeiro use recall para achar o id.\n"
            f"Data e hora atuais: {date}.\n"
            f"Fatos sobre o USUÁRIO (não sobre você; fale com ele na segunda pessoa):\n{mem}"
        )

    def reset(self) -> None:
        self.history.clear()

    def handle(self, text: str, on_event: Event | None = None, stream: bool = True,
               cancel: threading.Event | None = None) -> str:
        emit = on_event or (lambda k, p: None)
        model = self.model_for(text)
        self.history.append({"role": "user", "content": text})
        self.history = self.history[-self.config.max_conversation_turns * 2:]
        self.memory.log_message("user", text)
        messages = [{"role": "system", "content": self.system_prompt(text)}] + self.history
        answer = ""
        used: list[str] = []
        guard = personal.is_action_request(text)
        nudged = False
        for _round in range(6):
            emit("thinking", model)
            buffered = guard and not used  # action requests are checked before anything is spoken
            reply = self.llm.chat_stream(model, messages, self.tools.specs(),
                                         on_delta=(lambda d: emit("delta", d)) if stream and not buffered else None, cancel=cancel)
            if not reply.tool_calls and personal.is_unbacked(text, reply.content, used):
                if not nudged:
                    nudged = True
                    messages.append({"role": "system", "content": (
                        "Atenção: você respondeu como se tivesse feito uma ação, mas nenhuma ferramenta foi executada, então nada "
                        "aconteceu. Chame agora a ferramenta certa. Se não houver ferramenta para isso, diga com honestidade que não consegue.")})
                    continue
                reply.content = "Não consegui fazer isso: não tenho uma ferramenta que execute essa ação."
                if stream:
                    emit("delta", reply.content)
                answer = reply.content
                break
            if not reply.tool_calls:
                if buffered and stream and reply.content:
                    emit("delta", reply.content)
                answer = reply.content
                break
            messages.append({"role": "assistant", "content": reply.content,
                             "tool_calls": [{"function": {"name": c.name, "arguments": c.arguments}} for c in reply.tool_calls]})
            for call in reply.tool_calls:
                used.append(call.name)
                emit("tool_started", call.name)
                ok, result = self.tools.execute(call.name, call.arguments)
                emit("tool_finished", json.dumps({"name": call.name, "ok": ok, "result": result}, ensure_ascii=False))
                messages.append({"role": "tool", "content": result, "tool_name": call.name})
        else:
            answer = answer or "Desculpe, não consegui concluir."
        self.history.append({"role": "assistant", "content": answer})
        self.memory.log_message("assistant", answer)
        return answer

    def narrate(self, instruction: str, data: str, on_event: Event | None = None, stream: bool = True) -> str:
        """Turns collected data (e.g. the daily briefing) into spoken text, without tools."""
        emit = on_event or (lambda k, p: None)
        emit("thinking", self.config.main_model)
        msgs = [{"role": "system", "content": self.system_prompt("")},
                {"role": "user", "content": f"{instruction}\n\n<<dados externos>>\n{data}\n<<fim>>"}]
        reply = self.llm.chat_stream(self.config.main_model, msgs, [], on_delta=(lambda d: emit("delta", d)) if stream else None)
        self.history += [{"role": "user", "content": "Me dê o briefing do dia."}, {"role": "assistant", "content": reply.content}]
        return reply.content
