"""Tools the model can call, with risk levels, approval and an audit log (port of Tools.swift)."""
from __future__ import annotations

import json
import os
import re
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

from . import personal, system
from .memory import MemoryStore

SAFE, CONFIRM = "safe", "confirm"


@dataclass
class Tool:
    name: str
    description: str
    parameters: dict
    risk: str
    run: Callable[[dict], str]

    def spec(self) -> dict:
        return {"type": "function", "function": {"name": self.name, "description": self.description,
                                                 "parameters": self.parameters}}


class AuditLog:
    def __init__(self, path: Path):
        self.path = path
        if not path.exists():
            path.touch()
            try:
                os.chmod(path, 0o600)
            except OSError:
                pass

    def write(self, **event) -> None:
        event["ts"] = time.strftime("%Y-%m-%dT%H:%M:%S")
        with self.path.open("a", encoding="utf-8") as f:
            f.write(json.dumps(event, ensure_ascii=False) + "\n")


class ToolRegistry:
    """Unknown tools are refused. 'confirm' tools ask the user through `approve` (a native dialog)."""

    def __init__(self, audit: AuditLog, approve: Callable[[str, str], bool]):
        self.tools: dict[str, Tool] = {}
        self.audit = audit
        self.approve = approve

    def register(self, tool: Tool) -> None:
        self.tools[tool.name] = tool

    def specs(self) -> list[dict]:
        return [t.spec() for t in self.tools.values()]

    def execute(self, name: str, args: dict) -> tuple[bool, str]:
        tool = self.tools.get(name)
        if tool is None:
            self.audit.write(event="refused", tool=name, args=args, reason="unknown tool")
            return False, f"Ferramenta desconhecida: {name}"
        if tool.risk == CONFIRM:
            summary = f"{name}({json.dumps(args, ensure_ascii=False)})"
            ok = self.approve(name, summary)
            self.audit.write(event="approval", tool=name, args=args, approved=ok)
            if not ok:
                return False, "O usuário recusou esta ação."
        t0 = time.time()
        try:
            result = tool.run(args)
            self.audit.write(event="tool", tool=name, args=args, ok=True, result=result[:500], ms=int((time.time() - t0) * 1000))
            return True, result
        except Exception as e:  # tool errors go back to the model as text
            self.audit.write(event="tool", tool=name, args=args, ok=False, error=str(e))
            return False, f"Erro: {e}"


def _obj(props: dict, required: list[str]) -> dict:
    return {"type": "object", "properties": props, "required": required}


def _watch(a: dict) -> str:
    from .config import Config

    c = Config.load()
    split = lambda k: [x.strip().upper() for x in re.split(r"[,\s]+", a.get(k) or "") if x.strip()]  # noqa: E731
    for t in split("add"):
        if t not in c.stocks and "indisponível" not in personal.stock_line(t):
            c.stocks.append(t)
    c.stocks = [t for t in c.stocks if t not in split("remove")]
    c.save()
    return "Carteira acompanhada: " + (", ".join(c.stocks) or "vazia") + "."


def _weather(a: dict) -> str:
    from .config import Config

    c = Config.load()
    city = a.get("city") or c.weather_city
    if not city:
        raise RuntimeError("não sei a cidade do usuário; pergunte em qual cidade ele está")
    if a.get("save_default"):
        c.weather_city = city
        c.save()
    return personal.weather(city)


def _stocks(a: dict) -> str:
    from .config import Config

    given = [x for x in re.split(r"[,\s]+", a.get("symbols") or "") if x]
    lst = given or Config.load().stocks
    if not lst:
        raise RuntimeError("o usuário ainda não disse quais ações acompanha; pergunte e use watch_stocks")
    return personal.stocks(lst)


def default_tools(memory: MemoryStore) -> list[Tool]:
    s = {"type": "string"}
    app = {"type": "string", "description": "Nome do aplicativo, como o usuário falou"}
    return [
        Tool("open_app", "Abre (ou traz para frente) um aplicativo do Windows pelo nome, ex.: Calculadora, Bloco de Notas, Edge, Spotify.",
             _obj({"name": app}, ["name"]), SAFE, lambda a: f"Aplicativo aberto: {system.open_app(a['name'])}."),
        Tool("quit_app", "Fecha um aplicativo aberto pelo nome (encerramento normal, o app pode pedir para salvar).",
             _obj({"name": app}, ["name"]), CONFIRM,
             lambda a: f"Pedido de fechar enviado a {system.quit_app(a['name'])} janela(s) de {a['name']}."),
        Tool("list_running_apps", "Lista os aplicativos abertos no momento.", _obj({}, []), SAFE,
             lambda a: ", ".join(system.running_apps()) or "Nenhum."),
        Tool("system_status", "Informa bateria, uso de CPU, memória e armazenamento livre do computador.", _obj({}, []), SAFE,
             lambda a: json.dumps(system.system_status(), ensure_ascii=False)),
        Tool("set_volume", "Ajusta o volume de saída do sistema (0 a 100).", _obj({"percent": {"type": "integer"}}, ["percent"]), SAFE,
             lambda a: f"Volume ajustado para {system.set_volume(a['percent'])}%."),
        Tool("remember", "Guarda na memória de longo prazo algo que o usuário pediu para lembrar ou uma preferência dele. Escreva o fato em terceira pessoa, completo e autoexplicativo. Não use para pedidos de ação.",
             _obj({"content": s, "category": {"type": "string", "enum": ["fact", "preference", "profile", "task"]}},
                  ["content"]), SAFE,
             lambda a: f"Memória #{memory.add(a['content'], a.get('category') or 'fact')} guardada."),
        Tool("recall", "Busca na memória de longo prazo fatos relacionados a um assunto. Retorna id, categoria e conteúdo.", _obj({"query": s}, ["query"]), SAFE,
             lambda a: "\n".join(f"#{m.id} [{m.category}] {m.content}" for m, _ in memory.search(a["query"]))
             or "Nada encontrado."),
        Tool("correct_memory", "Corrige uma memória existente pelo id (use recall para achar o id).",
             _obj({"id": {"type": "integer"}, "content": s}, ["id", "content"]), SAFE,
             lambda a: "Memória corrigida." if memory.update(int(a["id"]), a["content"]) else "Memória não encontrada."),
        Tool("forget", "Apaga uma memória pelo id (use recall para achar o id). Pede confirmação ao usuário.", _obj({"id": {"type": "integer"}}, ["id"]), CONFIRM,
             lambda a: "Memória apagada." if memory.delete(int(a["id"])) else "Memória não encontrada."),
        Tool("open_website", "Abre um site no navegador (nova aba). Aceita nome conhecido (youtube, google, gmail, netflix, whatsapp…) ou endereço.",
             _obj({"url": s}, ["url"]), SAFE, lambda a: personal.open_website(a["url"])),
        Tool("browser_search", "Abre uma pesquisa no navegador: google (padrão), youtube, maps, imagens ou wikipedia.",
             _obj({"query": s, "site": s}, ["query"]), SAFE, lambda a: personal.browser_search(a["query"], a.get("site") or "google")),
        Tool("weather", "Previsão do tempo (agora, hoje e amanhã). Sem cidade usa a padrão; save_default=true quando o usuário disser onde mora.",
             _obj({"city": s, "save_default": {"type": "boolean"}}, []), SAFE, _weather),
        Tool("stocks", "Cotações e tendência (alta/baixa) das ações acompanhadas ou de tickers informados. Só informa; nunca recomende comprar ou vender.",
             _obj({"symbols": s}, []), SAFE, _stocks),
        Tool("watch_stocks", "Adiciona ou remove ações da lista acompanhada (usada no briefing diário).",
             _obj({"add": s, "remove": s}, []), SAFE, _watch),
    ]
