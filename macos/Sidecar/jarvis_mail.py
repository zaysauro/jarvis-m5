#!/usr/bin/env python3
"""Read-only Gmail access over IMAP (stdlib only). One request per run.

stdin : {"user": "you@gmail.com", "password": "<app password>", "action": "list"|"search"|"read",
         "query": "from:ana newer_than:7d", "limit": 10, "unread": true, "id": "12345"}
stdout: {"ok": true, "messages": [...]} or {"ok": false, "error": "..."}

The mailbox is opened with EXAMINE (read-only): nothing is marked as read, moved or deleted.
The password arrives on stdin (never on the command line or in the environment).
"""
import email
import email.header
import email.utils
import html
import imaplib
import json
import re
import sys


def dec(s):
    if not s:
        return ""
    out = []
    for part, enc in email.header.decode_header(s):
        out.append(part.decode(enc or "utf-8", "replace") if isinstance(part, bytes) else part)
    return "".join(out).strip()


def body_text(msg, limit):
    text = ""
    parts = msg.walk() if msg.is_multipart() else [msg]
    plain = html_part = None
    for p in parts:
        ct = p.get_content_type()
        if p.get("Content-Disposition", "").startswith("attachment"):
            continue
        if ct == "text/plain" and plain is None:
            plain = p
        elif ct == "text/html" and html_part is None:
            html_part = p
    p = plain or html_part
    if p is not None:
        raw = p.get_payload(decode=True) or b""
        text = raw.decode(p.get_content_charset() or "utf-8", "replace")
        if p is html_part:
            text = re.sub(r"(?is)<(script|style).*?</\1>", " ", text)
            text = html.unescape(re.sub(r"<[^>]+>", " ", text))
    text = re.sub(r"\n\s*\n+", "\n", re.sub(r"[ \t\r]+", " ", text)).strip()
    return text[:limit]


def summary(imap, uid, with_body):
    what = "(BODY.PEEK[] X-GM-LABELS FLAGS)" if with_body else "(BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)] BODY.PEEK[TEXT]<0.1500> FLAGS)"
    typ, data = imap.uid("FETCH", uid, what)
    if typ != "OK" or not data or data[0] is None:
        return None
    raw = b"".join(x[1] for x in data if isinstance(x, tuple))
    flags = b" ".join(x if isinstance(x, bytes) else x[0] for x in data)
    msg = email.message_from_bytes(raw)
    item = {"id": uid.decode() if isinstance(uid, bytes) else uid, "from": dec(msg.get("From")), "subject": dec(msg.get("Subject")),
            "date": msg.get("Date", ""), "unread": b"\\Seen" not in flags}
    item["text" if with_body else "preview"] = body_text(msg, 6000 if with_body else 300)
    return item


def main():
    req = json.loads(sys.stdin.read())
    imap = imaplib.IMAP4_SSL("imap.gmail.com", 993, timeout=30)
    try:
        imap.login(req["user"], req["password"])
    except imaplib.IMAP4.error:
        return {"ok": False, "error": "login recusado (use uma senha de app do Google, não a senha da conta)"}
    imap.select('"[Gmail]/All Mail"' if req.get("all") else "INBOX", readonly=True)
    action = req.get("action", "list")
    limit = max(1, min(int(req.get("limit", 10)), 25))
    if action == "read":
        m = summary(imap, req["id"].encode(), True)
        return {"ok": bool(m), "message": m} if m else {"ok": False, "error": "e-mail não encontrado"}
    if action == "search":
        q = req.get("query", "")
        typ, data = imap.uid("SEARCH", "X-GM-RAW", '"' + q.replace('"', "") + '"')
    else:
        typ, data = imap.uid("SEARCH", "UNSEEN" if req.get("unread", True) else "ALL")
    uids = (data[0] or b"").split()[-limit:][::-1]
    msgs = [m for m in (summary(imap, u, False) for u in uids) if m]
    imap.logout()
    return {"ok": True, "messages": msgs}


if __name__ == "__main__":
    try:
        print(json.dumps(main(), ensure_ascii=False))
    except Exception as e:
        print(json.dumps({"ok": False, "error": str(e)}, ensure_ascii=False))
