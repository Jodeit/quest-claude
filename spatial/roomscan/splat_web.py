"""Gaussian splats for the twin page: the standard 3D Gaussian Splatting .ply (what the training
notebook writes) cut down to what a phone's browser can load and draw, in a compact format the
page reads (and also writes itself, when a splat .ply is added on the page).

RSP1, little-endian, served base64-encoded as text (artifacts don't serve raw binary files):

    "RSP1"  u32 count  f32[3] lo  f32[3] size       32-byte header
    u16[count*3]   position, across the box lo .. lo+size
    u8[count*3]    log scale, across LOG_LO .. LOG_HI
    u8[count*4]    rotation w x y z, unit quaternion with w >= 0, across -1 .. 1
    u8[count*4]    colour r g b (the base colour, no view-dependent part) and opacity

17 bytes a splat against the .ply's 248. Splats nearly transparent, far outside where the
others are (floaters), or past `max_splats` by importance are dropped.
"""

from __future__ import annotations

import base64
import struct
from pathlib import Path

import numpy as np

SH_C0 = 0.28209479177387814
LOG_LO, LOG_HI = -12.0, 1.0
MAGIC = b"RSP1"


def read_3dgs_ply(path: str | Path) -> dict:
    """The fields of a binary little-endian 3DGS .ply: means (N, 3), f_dc (N, 3), opacity (N,) as a
    logit, scales (N, 3) as logs, rots (N, 4) w x y z."""
    data = Path(path).read_bytes()
    end = data.index(b"end_header\n") + len(b"end_header\n")
    header = data[:end].decode("ascii").splitlines()
    if not any("binary_little_endian" in line for line in header):
        raise ValueError("expected a binary little-endian .ply")
    n = next(int(line.split()[2]) for line in header if line.startswith("element vertex"))
    types = {"float": "<f4", "float32": "<f4", "double": "<f8", "uchar": "u1", "uint8": "u1"}
    props = [(line.split()[2], types[line.split()[1]]) for line in header if line.startswith("property")]
    rows = np.frombuffer(data, dtype=np.dtype(props), count=n, offset=end)
    need = ["x", "y", "z", "f_dc_0", "f_dc_1", "f_dc_2", "opacity", "scale_0", "scale_1", "scale_2",
            "rot_0", "rot_1", "rot_2", "rot_3"]
    missing = [k for k in need if k not in rows.dtype.names]
    if missing:
        raise ValueError(f"not a Gaussian splat .ply (missing {', '.join(missing)})")

    def cols(*k):
        return np.stack([rows[c].astype(np.float32) for c in k], 1)

    return dict(means=cols("x", "y", "z"), f_dc=cols("f_dc_0", "f_dc_1", "f_dc_2"),
                opacity=rows["opacity"].astype(np.float32), scales=cols("scale_0", "scale_1", "scale_2"),
                rots=cols("rot_0", "rot_1", "rot_2", "rot_3"))


def encode(s: dict, max_splats: int = 500_000, min_alpha: float = 0.03) -> tuple[bytes, dict]:
    """RSP1 bytes, and what was kept and dropped."""
    means, scales = s["means"].astype(np.float32), s["scales"].astype(np.float32)
    alpha = 1 / (1 + np.exp(-s["opacity"].astype(np.float64)))
    keep = (alpha >= min_alpha) & np.isfinite(means).all(1) & np.isfinite(scales).all(1)
    # Floaters: outside the middle 99.6% of splats on any axis, by more than 30 cm.
    if keep.sum() > 100:
        lo, hi = np.percentile(means[keep], 0.2, axis=0) - 0.3, np.percentile(means[keep], 99.8, axis=0) + 0.3
        keep &= (means >= lo).all(1) & (means <= hi).all(1)
    idx = np.flatnonzero(keep)
    stats = dict(read=len(means), faint=int((alpha < min_alpha).sum()), floaters=int(len(means) - len(idx)))
    stats["floaters"] -= stats["faint"]
    if len(idx) > max_splats:
        # Most visible first: opacity times the area it covers.
        weight = alpha[idx] * np.exp(scales[idx].astype(np.float64).sum(1) * 2 / 3)
        idx = idx[np.argsort(-weight, kind="stable")[:max_splats]]
        idx.sort()
    stats["kept"] = len(idx)
    m, sc = means[idx], scales[idx]
    q = s["rots"][idx].astype(np.float64)
    q /= np.linalg.norm(q, axis=1, keepdims=True) + 1e-12
    q *= np.where(q[:, :1] < 0, -1, 1)
    rgb = np.clip(0.5 + SH_C0 * s["f_dc"][idx], 0, 1)

    lo = m.min(0) if len(m) else np.zeros(3, np.float32)
    size = np.maximum((m.max(0) - lo) if len(m) else np.ones(3), 1e-6).astype(np.float32)
    pos = np.round((m - lo) / size * 65535).astype("<u2")
    s8 = np.round((np.clip(sc, LOG_LO, LOG_HI) - LOG_LO) / (LOG_HI - LOG_LO) * 255).astype(np.uint8)
    r8 = np.round((q * 0.5 + 0.5) * 255).astype(np.uint8)
    c8 = np.round(np.concatenate([rgb, alpha[idx, None]], 1) * 255).astype(np.uint8)
    head = MAGIC + struct.pack("<I3f3f", len(idx), *lo.astype(float), *size.astype(float))
    return head + pos.tobytes() + s8.tobytes() + r8.tobytes() + c8.tobytes(), stats


def decode(data: bytes) -> dict:
    """RSP1 back to means, log scales, rotations (w x y z) and rgba 0..1, as the page reads it."""
    if data[:4] != MAGIC:
        raise ValueError("not an RSP1 splat")
    n, *rest = struct.unpack_from("<I3f3f", data, 4)
    lo, size = np.array(rest[:3], np.float32), np.array(rest[3:], np.float32)
    o = 32
    pos = np.frombuffer(data, "<u2", n * 3, o).reshape(n, 3); o += n * 6
    s8 = np.frombuffer(data, np.uint8, n * 3, o).reshape(n, 3); o += n * 3
    r8 = np.frombuffer(data, np.uint8, n * 4, o).reshape(n, 4); o += n * 4
    c8 = np.frombuffer(data, np.uint8, n * 4, o).reshape(n, 4)
    return dict(means=lo + pos / 65535 * size, scales=LOG_LO + s8 / 255 * (LOG_HI - LOG_LO),
                rots=r8 / 255 * 2 - 1, rgba=c8 / 255)


def write_web_splat(ply: str | Path, out: str | Path, max_splats: int = 500_000) -> dict:
    """A trained .ply -> the twin's base64 RSP1 text file. Returns twin.json's `splat` entry."""
    data, stats = encode(read_3dgs_ply(ply), max_splats)
    Path(out).write_text(base64.b64encode(data).decode("ascii"))
    return dict(file=Path(out).name, format="RSP1", splats=stats["kept"], counts=stats)
