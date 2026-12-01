"""The Vercel relay (spatial/relay): the app's feedback uploads in, the MCP tools out, over SQLite."""

import asyncio
import base64
import importlib
import io
import json
import sys
from pathlib import Path

import httpx2 as httpx
import pytest
from mcp import Client
from PIL import Image

RELAY = Path(__file__).resolve().parents[1] / "relay"
TOKEN = "test-token-0123456789"


def test_feedback_copy_matches_roomscan():
    """relay/feedback.py is a copy (Vercel deploys spatial/relay alone): keep it equal to the original."""
    assert (RELAY / "feedback.py").read_bytes() == (RELAY.parent / "roomscan" / "feedback.py").read_bytes(), \
        "copy spatial/roomscan/feedback.py to spatial/relay/feedback.py"


@pytest.fixture
def relay(tmp_path, monkeypatch):
    monkeypatch.setenv("RELAY_SQLITE", str(tmp_path / "relay.db"))
    monkeypatch.setenv("RELAY_TOKEN", TOKEN)
    monkeypatch.delenv("DATABASE_URL", raising=False)
    monkeypatch.syspath_prepend(str(RELAY))
    for m in ("relay", "feedback"):
        sys.modules.pop(m, None)
    mod = importlib.import_module("relay")
    yield mod
    sys.modules.pop("relay", None)


def client(mod, auth=True):
    headers = {"Authorization": f"Bearer {TOKEN}"} if auth else {}
    return httpx.AsyncClient(transport=httpx.ASGITransport(app=mod.app), base_url="http://relay.test", headers=headers)


def jpeg(w=1080, h=2340) -> bytes:
    out = io.BytesIO()
    Image.effect_noise((w, h), 60).convert("RGB").save(out, "JPEG", quality=90)
    return out.getvalue()


def upload_session(mod, sid="feedback-20261201-101500-Lounge"):
    async def go():
        async with client(mod) as c:
            r = await c.post(f"/feedback/{sid}/events", json=[
                {"t": 0, "kind": "start", "room": "Lounge", "app": "1.4 (40)"},
                {"t": 0.5, "kind": "phase", "phase": "scanning"},
                {"t": 1.0, "kind": "screen", "file": "screens/00001.0.jpg"},
                {"t": 2.0, "kind": "hint", "text": "Move slower"},
                {"t": 4.0, "kind": "note", "text": "the hint covers the button"},
                {"t": 5.0, "kind": "tap", "button": "Done"},
                {"kind": "bad"}])
            assert r.json() == {"kept": 6}
            big = jpeg()
            r = await c.put(f"/feedback/{sid}/screens/00001.0.jpg", content=big)
            assert r.json() == {"stored": "screens/00001.0.jpg"}
            r = await c.put(f"/feedback/{sid}/screens/00003.0.jpg", content=jpeg(400, 800))
            assert r.status_code == 200
            assert (await c.put(f"/feedback/{sid}/screens/../x.jpg", content=b"x")).status_code in (400, 404)
            assert (await c.put(f"/feedback/{sid}/other/00001.0.jpg", content=b"x")).status_code == 400
            return len(big)
    return asyncio.run(go())


def test_auth_and_health(relay):
    async def go():
        async with client(relay, auth=False) as c:
            assert (await c.get("/health")).json()["configured"] is True
            assert (await c.get("/feedback")).status_code == 401
            assert (await c.get("/feedback", headers={"Authorization": "Bearer nope"})).status_code == 401
            assert (await c.get(f"/feedback?key={TOKEN}")).status_code == 200
            r = await c.post(f"/mcp/{TOKEN}", json={"jsonrpc": "2.0", "id": 1, "method": "ping"})
            assert r.json()["result"] == {}
            assert (await c.post("/mcp/wrong-key", json={"jsonrpc": "2.0", "id": 1, "method": "ping"})).status_code == 401
    asyncio.run(go())


def test_uploads_shrink_screens_and_list(relay):
    big = upload_session(relay)
    stored = relay.screen_at("feedback-20261201-101500-Lounge", 1.0)
    assert len(stored) < big / 2 and Image.open(io.BytesIO(stored)).width == relay.SCREEN_WIDTH
    [s] = relay.list_sessions()
    assert (s["room"], s["notes"], s["screens"], s["seconds"], s["ended"]) == ("Lounge", 1, 1, 5.0, False)


def test_app_scan_uploads_are_accepted(relay):
    async def go():
        async with client(relay) as c:
            r = await c.post("/scans?name=Lounge&stage=live", json={"walls": []})
            assert r.status_code == 201
            sid = r.json()["scan_id"]
            r = await c.put(f"/scans/{sid}", json={"walls": [1]})
            assert r.json() == {"scan_id": sid, "stage": "final", "updates": 1}
            assert (await c.put("/scans/nope", json={})).status_code == 404
            assert (await c.get("/scans")).json()["scans"][0]["id"] == sid
    asyncio.run(go())


def test_mcp_tools_with_the_sdk_client(relay):
    """The real MCP client, over streamable HTTP, against the relay's stateless JSON replies."""
    upload_session(relay)
    sid = "feedback-20261201-101500-Lounge"

    async def go():
        http = client(relay)
        async with http, _sdk(http) as c:
            names = {t.name for t in (await c.list_tools()).tools}
            assert names == {"list_feedback_sessions", "feedback_timeline", "feedback_screen", "feedback_review"}
            r = await c.call_tool("feedback_timeline", {"session_id": sid, "since": 2})
            tl = r.structured_content
            assert [e["kind"] for e in tl["events"]] == ["hint", "note", "tap"]
            assert tl["last_t"] == 5.0 and tl["summary"]["notes"][0]["text"] == "the hint covers the button"
            r = await c.call_tool("feedback_screen", {"session_id": sid, "t": 2.5})
            assert r.content[0].type == "image" and r.content[0].mime_type == "image/jpeg"
            r = await c.call_tool("feedback_review", {"session_id": sid})
            url = r.structured_content["url"]
            assert url.startswith(f"http://relay.test/feedback/{sid}/review?exp=")
            return url

    url = asyncio.run(go())

    async def page():
        async with client(relay, auth=False) as c:
            r = await c.get(url.replace("http://relay.test", ""))
            assert r.status_code == 200 and "the hint covers the button" in r.text and "data:image/jpeg;base64," in r.text
            assert (await c.get(f"/feedback/{sid}/review?exp=9999999999&sig=forged")).status_code == 401
    asyncio.run(page())


def _sdk(http):
    from mcp.client.streamable_http import streamable_http_client
    return Client(streamable_http_client("http://relay.test/mcp", http_client=http))


def test_prune_keeps_the_newest(relay, monkeypatch):
    monkeypatch.setenv("RELAY_KEEP_SESSIONS", "2")
    for i in range(4):
        relay.append_events(f"s{i}", [{"t": 0, "kind": "start"}])
    assert [s["session_id"] for s in relay.list_sessions()] == ["s3", "s2"]


def test_a_resent_batch_is_kept_once(relay):
    """The app re-sends a batch whose send looked failed; its keys can come in another order."""
    batch = [{"t": 1.0, "kind": "tap", "button": "Close"}, {"t": 1.5, "kind": "end", "screens": 3, "notes": 0}]
    assert relay.append_events("s", batch) == 2
    assert relay.append_events("s", [{"notes": 0, "screens": 3, "kind": "end", "t": 1.5}, {"t": 2.0, "kind": "x"}]) == 1
    assert [e["kind"] for e in relay.events_of("s")] == ["tap", "end", "x"]
