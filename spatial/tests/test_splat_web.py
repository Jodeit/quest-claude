"""The twin page's splat format: a trained .ply cut down for the browser, and the twin carrying it."""

import base64
import json
import shutil
import sys
from pathlib import Path

import numpy as np

from roomscan.splat_web import LOG_HI, LOG_LO, decode, encode, read_3dgs_ply, write_web_splat
from roomscan.twin import build_twin

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "splat"))
import train_splat as ts  # noqa: E402

SAMPLE = Path(__file__).resolve().parents[1] / "samples" / "living-room.json"


def trained_ply(path: Path, n=400, seed=0) -> dict:
    """A .ply as the notebook writes it, with a few splats to drop."""
    rng = np.random.default_rng(seed)
    means = rng.uniform([-2, 0, -1.5], [2, 2.5, 1.5], (n, 3)).astype(np.float32)
    means[0] = [40, 1, 0]  # a floater
    opacity = rng.normal(1, 1, n).astype(np.float32)
    opacity[1] = -6  # nearly transparent
    scales = rng.uniform(-6, -3, (n, 3)).astype(np.float32)
    rots = rng.normal(size=(n, 4)).astype(np.float32)
    rgb = rng.uniform(0.1, 0.9, (n, 3)).astype(np.float32)
    sh0 = ((rgb - 0.5) / ts.SH_C0)[:, None, :]
    ts.write_splat_ply(path, means, scales, rots, opacity, sh0, np.zeros((n, 15, 3)))
    return dict(means=means, opacity=opacity, scales=scales, rots=rots, rgb=rgb)


def test_encode_round_trip_and_pruning(tmp_path):
    src = trained_ply(tmp_path / "s.ply")
    s = read_3dgs_ply(tmp_path / "s.ply")
    np.testing.assert_allclose(s["means"], src["means"])
    data, stats = encode(s)
    assert stats["faint"] >= 1 and stats["floaters"] == 1
    assert len(data) == 32 + 17 * stats["kept"]
    d = decode(data)
    alpha = 1 / (1 + np.exp(-src["opacity"]))
    keep = (alpha >= 0.03) & (np.abs(src["means"][:, 0]) < 10)
    assert stats["kept"] == keep.sum()
    # Positions to well under a millimetre across a 4 m room; scales to one quantum; colours and opacity to 1/255.
    np.testing.assert_allclose(d["means"], src["means"][keep], atol=1e-4)
    np.testing.assert_allclose(d["scales"], src["scales"][keep], atol=(LOG_HI - LOG_LO) / 255)
    np.testing.assert_allclose(d["rgba"][:, :3], src["rgb"][keep], atol=1 / 255 + 1e-6)
    np.testing.assert_allclose(d["rgba"][:, 3], alpha[keep], atol=1 / 255 + 1e-6)
    q = src["rots"][keep] / np.linalg.norm(src["rots"][keep], axis=1, keepdims=True)
    q *= np.where(q[:, :1] < 0, -1, 1)
    np.testing.assert_allclose(d["rots"], q, atol=1 / 255 + 1e-6)


def test_caps_at_max_splats_keeping_the_most_visible(tmp_path):
    trained_ply(tmp_path / "s.ply", n=300)
    s = read_3dgs_ply(tmp_path / "s.ply")
    data, stats = encode(s, max_splats=50)
    assert stats["kept"] == 50
    d = decode(data)
    alpha = 1 / (1 + np.exp(-s["opacity"]))
    ok = alpha >= 0.03
    weight = np.where(ok, alpha * np.exp(s["scales"].sum(1) * 2 / 3), -1)
    top = np.sort(np.argsort(-weight, kind="stable")[:50])  # the most visible, in file order
    np.testing.assert_allclose(d["means"], s["means"][top], atol=1e-3)


def test_twin_carries_the_splat(tmp_path):
    bundle = tmp_path / "scan"
    bundle.mkdir()
    shutil.copyfile(SAMPLE, bundle / "room.json")
    (bundle / "info.json").write_text(json.dumps({"name": "Den"}))
    trained_ply(tmp_path / "room.ply")
    twin = build_twin(bundle, tmp_path / "twin", splat=tmp_path / "room.ply")
    assert twin["splat"]["file"] == "splat.b64.txt" and twin["splat"]["splats"] > 300
    raw = base64.b64decode((tmp_path / "twin" / "splat.b64.txt").read_text())
    assert raw[:4] == b"RSP1"
    assert json.loads((tmp_path / "twin" / "twin.json").read_text())["splat"]["format"] == "RSP1"
    page = (tmp_path / "twin" / "index.html").read_text()
    assert 'id="m-splat"' in page and "makeSplat" in page
    assert build_twin(bundle, tmp_path / "twin2")["splat"] is None


def test_write_web_splat(tmp_path):
    trained_ply(tmp_path / "s.ply", n=120)
    entry = write_web_splat(tmp_path / "s.ply", tmp_path / "s.txt")
    assert entry["format"] == "RSP1" and entry["counts"]["read"] == 120
    assert decode(base64.b64decode((tmp_path / "s.txt").read_text()))["means"].shape == (entry["splats"], 3)
