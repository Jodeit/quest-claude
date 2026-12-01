#!/usr/bin/env python3
"""A RoomScan feedback session (Settings -> Record feedback sessions; shared from the home screen as a
.zip) as one HTML page to read: the timeline, each moment's events beside the app's screen at that
moment, spoken notes highlighted, and a summary on top (how long, which hints showed for how long,
what was tapped, coverage at the end).

    python3 scripts/feedback_review.py feedback-20261201-101500-Room-6.zip [out.html]

Standard library only. Images are embedded, so the page stands alone.
"""

from __future__ import annotations

import base64
import html
import json
import sys
import tempfile
import zipfile
from collections import Counter
from pathlib import Path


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


def build(d: Path, out: Path) -> Path:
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


if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    d = open_session(Path(sys.argv[1]))
    out = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(f"feedback-{d.name}.html")
    print(build(d, out))
