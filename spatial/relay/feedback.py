"""Feedback sessions from the RoomScan app (Settings -> Record feedback sessions): what the person
scanning saw, what the app did and what they said, on one timeline, for improving the app's UX.

A session is a folder: timeline.jsonl (one JSON object a line, `t` seconds from the start and `kind`),
screens/<t>.jpg (the app's screen about once a second) and notes/<t>.m4a (spoken notes, whose words
are on the timeline). The app shares one as a .zip, or streams it here as it records (POST
/feedback/<id>/events, PUT /feedback/<id>/screens|notes/<file>); the MCP tools read it while it grows.

Standard library only: scripts/feedback_review.py loads this file directly.
"""

from __future__ import annotations

import base64
import html
import json
import re
import tempfile
import time
import zipfile
from collections import Counter
from pathlib import Path

SESSION_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$")
FILE_RE = {"screens": re.compile(r"^[0-9]{1,6}\.[0-9]\.jpg$"), "notes": re.compile(r"^[0-9]{1,6}\.[0-9]\.m4a$")}
MAX_BYTES = {"screens": 2_000_000, "notes": 20_000_000}


class FeedbackNotFound(KeyError):
    pass


class FeedbackStore:
    """Sessions streamed from phones, under <home>/feedback/<session id>/."""

    def __init__(self, home: Path):
        self.root = Path(home) / "feedback"
        self.root.mkdir(parents=True, exist_ok=True)

    def dir(self, sid: str, create: bool = False) -> Path:
        if not SESSION_RE.match(sid or ""):
            raise FeedbackNotFound(f"not a session id: {sid!r}")
        d = self.root / sid
        if create:
            (d / "screens").mkdir(parents=True, exist_ok=True)
            (d / "notes").mkdir(parents=True, exist_ok=True)
        elif not (d / "timeline.jsonl").exists():
            raise FeedbackNotFound(f"no feedback session {sid!r}; list_feedback_sessions shows the ones there are")
        return d

    def append(self, sid: str, events: list) -> int:
        """Adds timeline lines (dicts with a numeric t and a kind); returns how many were kept."""
        good = [e for e in events if isinstance(e, dict) and isinstance(e.get("t"), (int, float)) and isinstance(e.get("kind"), str)]
        if good:
            with open(self.dir(sid, create=True) / "timeline.jsonl", "a") as f:
                for e in good:
                    f.write(json.dumps(e, separators=(",", ":")) + "\n")
        return len(good)

    def put(self, sid: str, kind: str, name: str, data: bytes) -> str:
        if kind not in FILE_RE or not FILE_RE[kind].match(name or ""):
            raise ValueError(f"not a {kind} file name: {name!r}")
        if len(data) > MAX_BYTES[kind]:
            raise ValueError(f"{kind} file too big ({len(data)} bytes)")
        p = self.dir(sid, create=True) / kind / name
        p.write_bytes(data)
        return f"{kind}/{name}"

    def list(self) -> list[dict]:
        out = []
        for d in sorted(self.root.iterdir(), reverse=True):
            if not (d / "timeline.jsonl").exists():
                continue
            ev = load(d)
            start = next((e for e in ev if e["kind"] == "start"), {})
            out.append(dict(session_id=d.name, room=start.get("room"), app=start.get("app"),
                            seconds=max((e["t"] for e in ev), default=0), ended=any(e["kind"] == "end" for e in ev),
                            notes=sum(1 for e in ev if e["kind"] == "note"),
                            screens=sum(1 for e in ev if e["kind"] == "screen"),
                            updated=time.strftime("%Y-%m-%d %H:%M:%S", time.localtime((d / "timeline.jsonl").stat().st_mtime))))
        return out


def open_session(path: Path) -> Path:
    if path.suffix == ".zip":
        out = Path(tempfile.mkdtemp(prefix="feedback-"))
        with zipfile.ZipFile(path) as z:
            z.extractall(out)
        path = out
    found = sorted(path.rglob("timeline.jsonl"))
    if not found:
        raise SystemExit(f"no timeline.jsonl in {path}")
    return found[0].parent


def load(d: Path) -> list[dict]:
    events = []
    for line in (d / "timeline.jsonl").read_text().splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if isinstance(e, dict) and "t" in e:
            events.append(e)
    return events


def clock(t: float) -> str:
    return f"{int(t // 60)}:{t % 60:04.1f}"


def summary(events: list[dict]) -> dict:
    end = max((e["t"] for e in events), default=0)
    hints: Counter = Counter()
    shown = [e for e in events if e["kind"] == "hint"]
    for a, b in zip(shown, shown[1:] + [{"t": end}]):
        if a.get("text"):
            hints[a["text"]] += b["t"] - a["t"]
    taps = Counter(e.get("button") for e in events if e["kind"] == "tap")
    cov = [e for e in events if e["kind"] == "coverage"]
    return dict(seconds=end, hints=hints.most_common(), taps=taps.most_common(), coverage=cov[-1] if cov else None,
                notes=[e for e in events if e["kind"] == "note"], errors=[e for e in events if e["kind"] == "error"],
                start=next((e for e in events if e["kind"] == "start"), {}))


def describe(e: dict) -> str:
    k = e["kind"]
    if k == "hint":
        return f"Hint: {e.get('text') or '(none)'}"
    if k == "tap":
        return f"Tapped <b>{html.escape(str(e.get('button')))}</b>" + (f" ({e['weakWalls']} weak walls)" if e.get("weakWalls") else "")
    if k == "coverage":
        return f"Coverage {e.get('overall')}% · walls {e.get('walls')} · {e.get('weak')} weak" + (
            f" · floor near {e['floorNear']}%" if "floorNear" in e else "")
    if k == "phase":
        return f"<b>{html.escape(str(e.get('phase')))}</b>"
    if k == "stop":
        return "Left the stop" if e.get("id") is None else f"Stop {e['id']}: {e.get('percent')}% round, floor {'✓' if e.get('down') else '·'} ceiling {'✓' if e.get('up') else '·'}"
    if k == "note":
        return f"🗣 “{html.escape(e.get('text') or '(nothing heard)')}”"
    rest = {a: b for a, b in e.items() if a not in ("t", "kind")}
    return f"{html.escape(k)} {html.escape(json.dumps(rest)) if rest else ''}"


def img(d: Path, rel: str | None) -> str:
    if not rel or not (d / rel).is_file():
        return ""
    return "data:image/jpeg;base64," + base64.b64encode((d / rel).read_bytes()).decode()


def build_review(d: Path, out: Path) -> Path:
    """The session as one HTML page: summary on top, then each moment's events beside the screen then."""
    events = load(d)
    s = summary(events)
    screens = [e for e in events if e["kind"] == "screen"]
    shown_kinds = {"hint", "tap", "coverage", "phase", "stop", "note", "error", "photo", "rename", "screens on", "screens off", "start", "end"}
    rows, last_screen = [], None
    for e in events:
        if e["kind"] not in shown_kinds:
            continue
        # the screen nearest before this moment (or just after, at the start)
        before = [x for x in screens if x["t"] <= e["t"] + 0.5]
        sc = (before[-1] if before else (screens[0] if screens else None))
        thumb = ""
        if sc and (sc is not last_screen or e["kind"] == "note"):
            thumb = f'<img src="{img(d, sc.get("file"))}" alt="screen at {clock(sc["t"])}">'
            last_screen = sc
        cls = "note" if e["kind"] == "note" else "err" if e["kind"] == "error" else "tap" if e["kind"] == "tap" else ""
        rows.append(f'<tr class="{cls}"><td class="t">{clock(e["t"])}</td><td>{describe(e)}</td><td class="s">{thumb}</td></tr>')
    st = s["start"]
    hints = "".join(f"<li>{html.escape(h)} <span>{secs:.0f}s</span></li>" for h, secs in s["hints"][:12])
    taps = ", ".join(f"{html.escape(str(b))} ×{n}" for b, n in s["taps"])
    notes = "".join(f'<li><span>{clock(n["t"])}</span> “{html.escape(n.get("text") or "")}”</li>' for n in s["notes"])
    cov = s["coverage"]
    page = f"""<!doctype html><meta charset="utf-8"><title>Feedback · {html.escape(d.name)}</title>
<style>body{{font:15px/1.45 -apple-system,Helvetica,Arial,sans-serif;max-width:1000px;margin:24px auto;padding:0 16px;color:#222}}
h1{{font-size:22px}}table{{border-collapse:collapse;width:100%}}td{{border-top:1px solid #eee;padding:6px 8px;vertical-align:top}}
td.t{{font:13px ui-monospace,Menlo,monospace;color:#777;white-space:nowrap}}td.s img{{width:150px;border-radius:6px;border:1px solid #ddd}}
tr.note td{{background:#fff7d6}}tr.err td{{background:#fde2e2}}tr.tap td:nth-child(2){{color:#1d4ed8}}
.sum{{display:grid;grid-template-columns:1fr 1fr;gap:16px;background:#f6f6f4;padding:12px 16px;border-radius:10px;margin-bottom:18px}}
.sum ul{{margin:4px 0;padding-left:18px}}.sum span{{color:#777;font-size:13px}}</style>
<h1>{html.escape(st.get("room", d.name))} · feedback session</h1>
<p>{clock(s["seconds"])} long · {html.escape(str(st.get("device", "")))} · iOS {html.escape(str(st.get("ios", "")))} · RoomScan {html.escape(str(st.get("app", "")))} · {len(screens)} screens · {len(s["notes"])} notes · {len(s["errors"])} errors</p>
<div class="sum"><div><b>Notes</b><ul>{notes or "<li>none</li>"}</ul><b>Taps</b><p>{taps or "none"}</p></div>
<div><b>Hints, by time on screen</b><ul>{hints or "<li>none</li>"}</ul>
<b>Coverage at the end</b><p>{f"{cov.get('overall')}% · walls {cov.get('walls')} · {cov.get('weak')} weak" if cov else "none"}</p></div></div>
<table>{"".join(rows)}</table>"""
    out.write_text(page)
    return out


