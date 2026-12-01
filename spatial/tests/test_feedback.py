"""Feedback sessions streamed from the app: stored as they arrive, read back by the MCP tools."""

import asyncio
import json

import httpx2 as httpx  # the HTTP client mcp 2.x ships with
import pytest
from mcp import Client

from roomscan.feedback import FeedbackStore, build_review, load
from roomscan.server import http_app, make_server
from roomscan.store import Store

JPEG = b"\xff\xd8\xff\xe0fakejpeg"


def test_streamed_session_over_http_then_read_by_tools(tmp_path):
    store = Store(tmp_path / "home")
    app = http_app(store, "k")
    auth = {"Authorization": "Bearer k"}
    sid = "20261201-101500-Room-7"

    async def go():
        t = httpx.ASGITransport(app=app)
        async with httpx.AsyncClient(transport=t, base_url="http://mac") as h:
            r = await h.post(f"/feedback/{sid}/events", headers=auth, json=[
                {"t": 0, "kind": "start", "room": "Room 7", "app": "0.1.0 (54)"},
                {"t": 1.0, "kind": "hint", "text": "Point at a wall"},
                {"t": 2.0, "kind": "screen", "file": "screens/00002.0.jpg"},
                {"nope": 1}])
            assert r.json() == {"kept": 3}
            assert (await h.put(f"/feedback/{sid}/screens/00002.0.jpg", headers=auth, content=JPEG)).status_code == 200
            assert (await h.put(f"/feedback/{sid}/screens/../../x.jpg", headers=auth, content=JPEG)).status_code in (400, 404)
            assert (await h.put(f"/feedback/{sid}/other/00002.0.jpg", headers=auth, content=JPEG)).status_code == 400
            assert (await h.post(f"/feedback/{sid}/events", json=[])).status_code == 401
            await h.post(f"/feedback/{sid}/events", headers=auth, json={"events": [
                {"t": 31.5, "kind": "note", "text": "which wall is red?", "file": "notes/00031.5.m4a"},
                {"t": 40.0, "kind": "tap", "button": "Done"}]})
            assert (await h.put(f"/feedback/{sid}/notes/00031.5.m4a", headers=auth, content=b"m4a")).status_code == 200
            return (await h.get("/feedback", headers=auth)).json()

    listed = asyncio.run(go())["sessions"]
    assert listed[0]["session_id"] == sid and listed[0]["notes"] == 1 and listed[0]["ended"] is False
    d = store.home / "feedback" / sid
    assert (d / "screens" / "00002.0.jpg").read_bytes() == JPEG and (d / "notes" / "00031.5.m4a").exists()
    assert [e["kind"] for e in load(d)] == ["start", "hint", "screen", "note", "tap"]

    async def tools():
        async with Client(make_server(store)) as c:
            names = {t.name for t in (await c.list_tools()).tools}
            tl = await c.call_tool("feedback_timeline", {"session_id": sid, "since": 1.0})
            shot = await c.call_tool("feedback_screen", {"session_id": sid, "t": 5})
            return names, tl, shot

    names, tl, shot = asyncio.run(tools())
    assert {"list_feedback_sessions", "feedback_timeline", "feedback_screen", "feedback_review"} <= names
    out = tl.structured_content or json.loads(tl.content[0].text)
    kinds = [e["kind"] for e in out["events"]]
    assert kinds == ["hint", "note", "tap"]  # from t=1, screens left out
    assert out["summary"]["notes"][0]["text"] == "which wall is red?" and out["last_t"] == 40.0
    assert shot.content[0].type == "image"


def test_review_page(tmp_path):
    fs = FeedbackStore(tmp_path)
    fs.append("s1", [{"t": 0, "kind": "start", "room": "Den"}, {"t": 1, "kind": "screen", "file": "screens/00001.0.jpg"},
                     {"t": 2, "kind": "note", "text": "too <small>"}])
    fs.put("s1", "screens", "00001.0.jpg", JPEG)
    page = build_review(fs.dir("s1"), tmp_path / "r.html").read_text()
    assert "too &lt;small&gt;" in page and "data:image/jpeg;base64," in page
    with pytest.raises(ValueError):
        fs.put("s1", "screens", "evil.sh", b"x")
