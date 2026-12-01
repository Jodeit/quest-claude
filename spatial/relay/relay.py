"""roomscan relay: RoomScan feedback sessions on the public internet, for any Claude to follow live.

The phone streams a feedback session here exactly as it would to `roomscan serve` (POST
/feedback/<id>/events, PUT /feedback/<id>/screens|notes/<file>); Claude reads it over MCP
(stateless, JSON responses) with the same tools: list_feedback_sessions, feedback_timeline,
feedback_screen, feedback_review. Live scans the app pushes (POST/PUT /scans) are kept too, the
latest capture of each, so the app's uploads don't fail; building IFC stays with `roomscan serve`.

Storage is Postgres (Neon, through DATABASE_URL) on Vercel, or SQLite (RELAY_SQLITE=path) locally
and in tests. Auth: RELAY_TOKEN, as `Authorization: Bearer <token>`, `?key=<token>`, or in the MCP
path (/mcp/<token>, for clients like claude.ai that take a URL and no headers).

Screens are re-encoded smaller on arrival (to stay inside a free database), and old sessions are
pruned: the newest RELAY_KEEP_SESSIONS (20), none older than RELAY_KEEP_DAYS (14).
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import io
import json
import os
import re
import secrets
import tempfile
import time
from pathlib import Path
from typing import Any

from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import HTMLResponse, JSONResponse, Response
from starlette.routing import Route

import feedback as fb  # a copy of spatial/roomscan/feedback.py (tests/test_relay.py keeps them equal)

VERSION = "0.1.0"
SESSION_RE = fb.SESSION_RE
FILE_RE = fb.FILE_RE
MAX_FILE = {"screens": 2_000_000, "notes": 4_000_000}  # Vercel takes request bodies up to 4.5 MB
SCREEN_WIDTH, SCREEN_QUALITY = 480, 55

INSTRUCTIONS = """\
Feedback sessions from the RoomScan iPhone app: what the person scanning saw (the app's screen about
once a second), what the app did (phases, hints, coverage, taps, errors) and what they said (spoken
notes, transcribed on the phone), streamed here while they record. They are about improving the
app's UX, not about the room.

list_feedback_sessions, then feedback_timeline: to follow a live one, call it again every so often
with `since` = the last `last_t`. feedback_screen shows the screen at any moment. Notes are what
the person said at that moment: start from those. feedback_review gives a link to the whole session
as one page.
"""

# ------------------------------------------------------------------ storage


class DB:
    """Postgres (psycopg) or SQLite, same SQL: `?` placeholders become `%s` for Postgres."""

    SCHEMA = [
        """CREATE TABLE IF NOT EXISTS fb_sessions (id TEXT PRIMARY KEY, created DOUBLE PRECISION NOT NULL,
               updated DOUBLE PRECISION NOT NULL)""",
        """CREATE TABLE IF NOT EXISTS fb_events (session TEXT NOT NULL, t DOUBLE PRECISION NOT NULL,
               kind TEXT NOT NULL, received DOUBLE PRECISION NOT NULL, body TEXT NOT NULL)""",
        "CREATE INDEX IF NOT EXISTS fb_events_st ON fb_events (session, t)",
        """CREATE TABLE IF NOT EXISTS fb_files (session TEXT NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL,
               t DOUBLE PRECISION NOT NULL, data BYTEA NOT NULL, PRIMARY KEY (session, kind, name))""",
        """CREATE TABLE IF NOT EXISTS scans (id TEXT PRIMARY KEY, name TEXT, stage TEXT NOT NULL,
               received DOUBLE PRECISION NOT NULL, updated DOUBLE PRECISION NOT NULL, updates INTEGER NOT NULL,
               body TEXT NOT NULL)""",
    ]

    def __init__(self):
        self.sqlite = os.environ.get("RELAY_SQLITE")
        self.url = os.environ.get("DATABASE_URL") or os.environ.get("POSTGRES_URL")
        if not (self.sqlite or self.url):
            raise RuntimeError("no database: set DATABASE_URL (Neon) or RELAY_SQLITE")
        self._ready = False

    def connect(self):
        if self.sqlite:
            import sqlite3

            c = sqlite3.connect(self.sqlite)
            c.execute("PRAGMA journal_mode=WAL")
        else:
            import psycopg

            c = psycopg.connect(self.url, autocommit=False)
        if not self._ready:
            for s in self.SCHEMA:
                c.execute(s.replace("BYTEA", "BLOB") if self.sqlite else s)
            c.commit()
            self._ready = True
        return c

    def run(self, fn):
        c = self.connect()
        try:
            out = fn(lambda sql, args=(): c.execute(sql if self.sqlite else sql.replace("?", "%s"), args))
            c.commit()
            return out
        finally:
            c.close()


_db: DB | None = None


def db() -> DB:
    global _db
    if _db is None:
        _db = DB()
    return _db


def shrink(data: bytes) -> bytes:
    """A screen re-encoded smaller (480 px wide, JPEG 55); as sent if Pillow can't read it."""
    try:
        from PIL import Image

        im = Image.open(io.BytesIO(data))
        if im.width > SCREEN_WIDTH:
            im = im.resize((SCREEN_WIDTH, round(im.height * SCREEN_WIDTH / im.width)), Image.LANCZOS)
        out = io.BytesIO()
        im.convert("RGB").save(out, "JPEG", quality=SCREEN_QUALITY, optimize=True)
        return out.getvalue() if out.tell() < len(data) else data
    except Exception:
        return data


def _prune(q):
    keep = int(os.environ.get("RELAY_KEEP_SESSIONS", "20"))
    cutoff = time.time() - float(os.environ.get("RELAY_KEEP_DAYS", "14")) * 86400
    rows = q("SELECT id, updated FROM fb_sessions ORDER BY updated DESC").fetchall()
    for i, (sid, updated) in enumerate(rows):
        if i >= keep or updated < cutoff:
            for table, col in (("fb_events", "session"), ("fb_files", "session"), ("fb_sessions", "id")):
                q(f"DELETE FROM {table} WHERE {col} = ?", (sid,))
    old = q("SELECT id FROM scans ORDER BY updated DESC").fetchall()[keep:]
    for (sid,) in old:
        q("DELETE FROM scans WHERE id = ?", (sid,))


def _touch(q, sid: str):
    now = time.time()
    if q("SELECT 1 FROM fb_sessions WHERE id = ?", (sid,)).fetchone():
        q("UPDATE fb_sessions SET updated = ? WHERE id = ?", (now, sid))
    else:
        q("INSERT INTO fb_sessions (id, created, updated) VALUES (?, ?, ?)", (sid, now, now))
        _prune(q)


def append_events(sid: str, events: list) -> int:
    good = [e for e in events if isinstance(e, dict) and isinstance(e.get("t"), (int, float))
            and not isinstance(e.get("t"), bool) and isinstance(e.get("kind"), str)]
    if not good:
        return 0

    def go(q):
        _touch(q, sid)
        now = time.time()
        kept = 0
        for i, e in enumerate(good):
            # The app re-sends a batch when a send looked failed but had landed (a timeout, or the
            # app closing mid-send): an event already here, same time, kind and fields, is skipped.
            body = json.dumps(e, separators=(",", ":"), sort_keys=True)
            if q("SELECT 1 FROM fb_events WHERE session = ? AND t = ? AND kind = ? AND body = ?",
                 (sid, float(e["t"]), e["kind"], body)).fetchone():
                continue
            q("INSERT INTO fb_events (session, t, kind, received, body) VALUES (?, ?, ?, ?, ?)",
              (sid, float(e["t"]), e["kind"], now + i * 1e-6, body))
            kept += 1
        return kept

    return db().run(go)


def put_file(sid: str, kind: str, name: str, data: bytes) -> str:
    if kind not in FILE_RE or not FILE_RE[kind].match(name or ""):
        raise ValueError(f"not a {kind} file name: {name!r}")
    if len(data) > MAX_FILE[kind]:
        raise ValueError(f"{kind} file too big ({len(data)} bytes)")
    if kind == "screens":
        data = shrink(data)
    t = float(name.rsplit(".", 1)[0])

    def go(q):
        _touch(q, sid)
        q("DELETE FROM fb_files WHERE session = ? AND kind = ? AND name = ?", (sid, kind, name))
        q("INSERT INTO fb_files (session, kind, name, t, data) VALUES (?, ?, ?, ?, ?)", (sid, kind, name, t, data))

    db().run(go)
    return f"{kind}/{name}"


def events_of(sid: str) -> list[dict] | None:
    def go(q):
        if not q("SELECT 1 FROM fb_sessions WHERE id = ?", (sid,)).fetchone():
            return None
        rows = q("SELECT body FROM fb_events WHERE session = ? ORDER BY t, received", (sid,)).fetchall()
        return [json.loads(r[0]) for r in rows]

    return db().run(go)


def list_sessions() -> list[dict]:
    def go(q):
        out = []
        for sid, updated in q("SELECT id, updated FROM fb_sessions ORDER BY updated DESC").fetchall():
            start = q("SELECT body FROM fb_events WHERE session = ? AND kind = 'start' LIMIT 1", (sid,)).fetchone()
            start = json.loads(start[0]) if start else {}
            agg = dict(q("SELECT kind, COUNT(*) FROM fb_events WHERE session = ? GROUP BY kind", (sid,)).fetchall())
            last = q("SELECT MAX(t) FROM fb_events WHERE session = ?", (sid,)).fetchone()[0] or 0
            out.append(dict(session_id=sid, room=start.get("room"), app=start.get("app"), seconds=last,
                            ended="end" in agg, notes=agg.get("note", 0), screens=agg.get("screen", 0),
                            updated=time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime(updated))))
        return out

    return db().run(go)


def screen_at(sid: str, t: float | None) -> bytes | None:
    def go(q):
        if t is not None:
            r = q("SELECT data FROM fb_files WHERE session = ? AND kind = 'screens' AND t <= ? ORDER BY t DESC LIMIT 1",
                  (sid, t + 0.05)).fetchone()
            if r:
                return bytes(r[0])
        order = "DESC" if t is None else "ASC"
        r = q(f"SELECT data FROM fb_files WHERE session = ? AND kind = 'screens' ORDER BY t {order} LIMIT 1", (sid,)).fetchone()
        return bytes(r[0]) if r else None

    return db().run(go)


def session_dir(sid: str) -> Path | None:
    """The session written out as roomscan keeps one (timeline.jsonl, screens/), for feedback.build_review."""
    ev = events_of(sid)
    if ev is None:
        return None
    d = Path(tempfile.mkdtemp(prefix="relay-")) / sid
    (d / "screens").mkdir(parents=True)
    (d / "timeline.jsonl").write_text("".join(json.dumps(e) + "\n" for e in ev))
    rows = db().run(lambda q: q("SELECT name, data FROM fb_files WHERE session = ? AND kind = 'screens'", (sid,)).fetchall())
    for name, data in rows:
        (d / "screens" / name).write_bytes(bytes(data))
    return d


def save_scan(body: Any, name: str | None, stage: str, scan_id: str | None = None) -> dict | None:
    if not isinstance(body, dict):
        raise ValueError("not a RoomPlan export (expected a JSON object)")
    text = json.dumps(body, separators=(",", ":"))

    def go(q):
        now = time.time()
        if scan_id is None:
            slug = re.sub(r"[^a-z0-9]+", "-", (name or "scan").lower()).strip("-")[:40] or "scan"
            sid = time.strftime("%Y%m%d-%H%M%S", time.gmtime(now)) + "-" + slug + "-" + secrets.token_hex(2)
            q("INSERT INTO scans (id, name, stage, received, updated, updates, body) VALUES (?, ?, ?, ?, ?, 0, ?)",
              (sid, name, stage, now, now, text))
            _prune(q)
            return dict(scan_id=sid)
        row = q("SELECT updates, name FROM scans WHERE id = ?", (scan_id,)).fetchone()
        if not row:
            return None
        q("UPDATE scans SET stage = ?, updated = ?, updates = ?, name = ?, body = ? WHERE id = ?",
          (stage, now, row[0] + 1, name or row[1], text, scan_id))
        return dict(scan_id=scan_id, stage=stage, updates=row[0] + 1)

    return db().run(go)


def list_scans() -> list[dict]:
    rows = db().run(lambda q: q("SELECT id, name, stage, received, updates FROM scans ORDER BY updated DESC").fetchall())
    return [dict(id=r[0], name=r[1], stage=r[2], received=time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime(r[3])),
                 updates=r[4], has_edits=False, has_model=False) for r in rows]


# ------------------------------------------------------------------ the tools


def t_list_feedback_sessions(_args, _req) -> Any:
    return list_sessions()


def t_feedback_timeline(a, _req) -> Any:
    ev = events_of(str(a.get("session_id", "")))
    if ev is None:
        return {"error": f"no feedback session {a.get('session_id')!r}; list_feedback_sessions shows the ones there are"}
    since, kinds, limit = float(a.get("since") or 0), a.get("kinds"), int(a.get("limit") or 300)
    sel = [e for e in ev if e["t"] >= since and ((e["kind"] in kinds) if kinds else e["kind"] != "screen")]
    s = fb.summary(ev)
    return dict(summary=dict(seconds=s["seconds"], start=s["start"], hints=s["hints"], taps=s["taps"],
                             coverage=s["coverage"], notes=s["notes"], errors=s["errors"],
                             screens=sum(1 for e in ev if e["kind"] == "screen"),
                             ended=any(e["kind"] == "end" for e in ev)),
                events=sel[-max(1, limit):], last_t=max((e["t"] for e in ev), default=0))


def t_feedback_screen(a, _req) -> Any:
    sid = str(a.get("session_id", ""))
    if events_of(sid) is None:
        return f"no feedback session {sid!r}"
    data = screen_at(sid, None if a.get("t") is None else float(a["t"]))
    if data is None:
        return "No screens in this session (screen capture was refused, or none has arrived yet)."
    return {"type": "image", "data": base64.b64encode(data).decode(), "mimeType": "image/jpeg"}


def sign(sid: str, expires: int) -> str:
    return hmac.new(token().encode(), f"review:{sid}:{expires}".encode(), hashlib.sha256).hexdigest()[:32]


def base_url(req: Request) -> str:
    proto = req.headers.get("x-forwarded-proto", req.url.scheme)
    host = req.headers.get("x-forwarded-host") or req.headers.get("host") or req.url.netloc
    return f"{proto}://{host}"


def t_feedback_review(a, req) -> Any:
    sid = str(a.get("session_id", ""))
    if events_of(sid) is None:
        return {"error": f"no feedback session {sid!r}"}
    exp = int(time.time()) + 7 * 86400
    return {"url": f"{base_url(req)}/feedback/{sid}/review?exp={exp}&sig={sign(sid, exp)}",
            "note": "The whole session as one page (summary, then each moment beside the screen then); the link works for 7 days."}


TOOLS = {
    "list_feedback_sessions": (t_list_feedback_sessions, {
        "description": "Feedback sessions from the RoomScan app, newest first: what the person scanning saw, what the app "
                       "did and what they said, streamed here while they record (`ended` is false until they close the "
                       "scan). For improving the app's UX, not the room. Read one with feedback_timeline.",
        "inputSchema": {"type": "object", "properties": {}}}),
    "feedback_timeline": (t_feedback_timeline, {
        "description": "A feedback session's timeline from `since` seconds (pass the last `last_t` to follow a live one): "
                       "events with `t` seconds and `kind` (phase, hint, coverage, stop, tap, photo, note, error, ...; "
                       "screen events left out unless asked for in `kinds`), plus a summary: length, hints by time on "
                       "screen, taps, the last coverage and every note (what they said, transcribed on the phone). "
                       "feedback_screen shows the screen at any moment.",
        "inputSchema": {"type": "object", "required": ["session_id"], "properties": {
            "session_id": {"type": "string"}, "since": {"type": "number", "default": 0},
            "kinds": {"type": "array", "items": {"type": "string"}}, "limit": {"type": "integer", "default": 300}}}}),
    "feedback_screen": (t_feedback_screen, {
        "description": "The app's screen in a feedback session at `t` seconds (the last one saved at or before it; the "
                       "latest without `t`), as the person scanning saw it.",
        "inputSchema": {"type": "object", "required": ["session_id"], "properties": {
            "session_id": {"type": "string"}, "t": {"type": "number"}}}}),
    "feedback_review": (t_feedback_review, {
        "description": "A link to the feedback session as one HTML page: summary, then each moment's events beside the "
                       "screen then, notes highlighted.",
        "inputSchema": {"type": "object", "required": ["session_id"], "properties": {"session_id": {"type": "string"}}}}),
}

PROTOCOLS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")


def mcp_reply(msg: dict, req: Request) -> dict | None:
    mid, method, params = msg.get("id"), msg.get("method"), msg.get("params") or {}
    if mid is None:  # a notification
        return None

    def ok(result):
        return {"jsonrpc": "2.0", "id": mid, "result": result}

    if method == "initialize":
        asked = params.get("protocolVersion")
        return ok({"protocolVersion": asked if asked in PROTOCOLS else PROTOCOLS[0],
                   "capabilities": {"tools": {"listChanged": False}},
                   "serverInfo": {"name": "roomscan-relay", "version": VERSION}, "instructions": INSTRUCTIONS})
    if method == "ping":
        return ok({})
    if method == "tools/list":
        return ok({"tools": [{"name": n, **spec} for n, (_, spec) in TOOLS.items()]})
    if method == "tools/call":
        name = params.get("name")
        if name not in TOOLS:
            return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": f"unknown tool {name!r}"}}
        try:
            out = TOOLS[name][0](params.get("arguments") or {}, req)
        except Exception as ex:
            return ok({"content": [{"type": "text", "text": f"{type(ex).__name__}: {ex}"}], "isError": True})
        if isinstance(out, dict) and out.get("type") == "image":
            return ok({"content": [out], "isError": False})
        if isinstance(out, str):
            return ok({"content": [{"type": "text", "text": out}], "isError": False})
        structured = out if isinstance(out, dict) else {"result": out}
        return ok({"content": [{"type": "text", "text": json.dumps(out)}], "structuredContent": structured,
                   "isError": isinstance(out, dict) and "error" in out})
    empty = {"resources/list": "resources", "resources/templates/list": "resourceTemplates", "prompts/list": "prompts"}
    if method in empty:
        return ok({empty[method]: []})
    return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"method not found: {method}"}}


# ------------------------------------------------------------------ HTTP


def token() -> str:
    t = os.environ.get("RELAY_TOKEN", "")
    if len(t) < 16:
        raise RuntimeError("RELAY_TOKEN is not set (or shorter than 16 characters)")
    return t


def authorized(req: Request, path_key: str | None = None) -> bool:
    want = token().encode()
    auth = req.headers.get("authorization", "")
    given = auth[7:] if auth.startswith("Bearer ") else (path_key or req.query_params.get("key") or "")
    return secrets.compare_digest(given.encode(), want)


def guard(fn):
    async def inner(req: Request):
        try:
            if not authorized(req, req.path_params.get("key")):
                return JSONResponse({"error": "missing or wrong bearer token"}, status_code=401)
            return await fn(req)
        except RuntimeError as ex:  # not configured
            return JSONResponse({"error": str(ex)}, status_code=503)
    return inner


async def health(_: Request):
    configured = bool(os.environ.get("RELAY_TOKEN")) and bool(
        os.environ.get("RELAY_SQLITE") or os.environ.get("DATABASE_URL") or os.environ.get("POSTGRES_URL"))
    return JSONResponse({"ok": True, "relay": VERSION, "configured": configured})


@guard
async def mcp(req: Request):
    if req.method != "POST":
        return Response(status_code=405, headers={"Allow": "POST"})
    try:
        msg = await req.json()
    except ValueError:
        return JSONResponse({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}}, status_code=400)
    if isinstance(msg, list):
        replies = [r for r in (mcp_reply(m, req) for m in msg if isinstance(m, dict)) if r]
        return JSONResponse(replies) if replies else Response(status_code=202)
    if not isinstance(msg, dict):
        return JSONResponse({"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "invalid request"}}, status_code=400)
    reply = mcp_reply(msg, req)
    return JSONResponse(reply) if reply else Response(status_code=202)


def stage_of(req: Request) -> str:
    return "live" if req.query_params.get("stage") == "live" else "final"


@guard
async def scans(req: Request):
    if req.method == "GET":
        return JSONResponse({"scans": list_scans()})
    try:
        out = save_scan(await req.json(), req.query_params.get("name"), stage_of(req))
    except ValueError as ex:
        return JSONResponse({"error": f"not a RoomPlan export: {ex}"}, status_code=400)
    return JSONResponse(out, status_code=201)


@guard
async def scan_update(req: Request):
    try:
        out = save_scan(await req.json(), req.query_params.get("name"), stage_of(req), req.path_params["scan_id"])
    except ValueError as ex:
        return JSONResponse({"error": f"not a RoomPlan export: {ex}"}, status_code=400)
    return JSONResponse(out) if out else JSONResponse({"error": "no such scan"}, status_code=404)


@guard
async def feedback_list(_: Request):
    return JSONResponse({"sessions": list_sessions()})


@guard
async def feedback_events(req: Request):
    sid = req.path_params["sid"]
    if not SESSION_RE.match(sid):
        return JSONResponse({"error": f"not a session id: {sid!r}"}, status_code=400)
    try:
        body = await req.json()
    except ValueError:
        return JSONResponse({"error": "expected a JSON array of events"}, status_code=400)
    events = body.get("events", []) if isinstance(body, dict) else body
    return JSONResponse({"kept": append_events(sid, events if isinstance(events, list) else [])})


@guard
async def feedback_file(req: Request):
    pp = req.path_params
    if not SESSION_RE.match(pp["sid"]):
        return JSONResponse({"error": f"not a session id: {pp['sid']!r}"}, status_code=400)
    try:
        return JSONResponse({"stored": put_file(pp["sid"], pp["kind"], pp["name"], await req.body())})
    except ValueError as ex:
        return JSONResponse({"error": str(ex)}, status_code=400)


async def feedback_review(req: Request):
    """The review page: with the token, or with a link feedback_review signed."""
    sid = req.path_params["sid"]
    try:
        exp = int(req.query_params.get("exp", "0"))
        signed = exp > time.time() and secrets.compare_digest(req.query_params.get("sig", ""), sign(sid, exp))
        if not (signed or authorized(req)):
            return JSONResponse({"error": "this link has expired, or needs the token"}, status_code=401)
    except RuntimeError as ex:
        return JSONResponse({"error": str(ex)}, status_code=503)
    d = session_dir(sid) if SESSION_RE.match(sid) else None
    if d is None:
        return JSONResponse({"error": "no such session"}, status_code=404)
    return HTMLResponse(fb.build_review(d, d / "review.html").read_text())


routes = [
    Route("/health", health),
    Route("/", health),
    Route("/mcp", mcp, methods=["GET", "POST", "DELETE"]),
    Route("/mcp/{key}", mcp, methods=["GET", "POST", "DELETE"]),
    Route("/scans", scans, methods=["GET", "POST"]),
    Route("/scans/{scan_id}", scan_update, methods=["PUT"]),
    Route("/feedback", feedback_list),
    Route("/feedback/{sid}/events", feedback_events, methods=["POST"]),
    Route("/feedback/{sid}/review", feedback_review),
    Route("/feedback/{sid}/{kind}/{name}", feedback_file, methods=["PUT"]),
]

app = Starlette(routes=routes)
