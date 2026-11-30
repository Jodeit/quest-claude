"""The client report's drawings: the floor plan (each wall and unit a link) and elevations, each wall
and each unit seen straight on and to scale, as inline SVG. The same drawings the twin page's
Elevations tab makes, in inches."""

from __future__ import annotations

import math
import re
from html import escape

M_TO_IN = 39.37007874


def anchor(key: str) -> str:
    """A unit's or wall's id in the page: "3 Storage" -> "u-3-storage", "Wall W2" -> "wall-w2"."""
    k = re.sub(r"[^a-z0-9]+", "-", str(key).lower()).strip("-")
    return ("wall-" + k[5:]) if k.startswith("wall-") else "u-" + k


def _fin(m: float) -> str:
    from .report import fmt_in

    return fmt_in(m * M_TO_IN)


def _num(v, default=None):
    try:
        f = float(v)
    except (TypeError, ValueError):
        return default
    return f if math.isfinite(f) else default


def _xyz(v, n=3):
    return [float(x) for x in v] if isinstance(v, (list, tuple)) and len(v) >= n and all(_num(x) is not None for x in v[:n]) else None


def wall_items(t: dict, k: int, units: list[dict]) -> list[dict]:
    """Doors, windows and openings in wall k, and units standing against it: u from the wall's left end
    (seen from the room), v up from its foot, in metres."""
    w = t["walls"][k]
    a, b, n = _xyz(w.get("a"), 2), _xyz(w.get("b"), 2), _xyz(w.get("normal"), 2)
    L = _num(w.get("length"), 0)
    if not (a and b and n and L > 0):
        return []
    ax, az = (b[0] - a[0]) / L, (b[1] - a[1]) / L
    y0 = _num(w.get("y0"), 0)
    out = []
    for j, o in enumerate(t.get("openings") or []):
        c = _xyz(o.get("center"))
        ow, oh = _num(o.get("width")), _num(o.get("height"))
        if not c or ow is None or oh is None:
            continue
        dx, dz = c[0] - a[0], c[2] - a[1]
        if abs(dx * n[0] + dz * n[1]) > 0.3:
            continue
        u = dx * ax + dz * az
        if u < -0.1 or u > L + 0.1:
            continue
        v = c[1] - y0
        kind = str(o.get("kind") or "opening")
        out.append(dict(kind=kind, label=f"{kind.title()} {j + 1}", u0=u - ow / 2, u1=u + ow / 2, v0=v - oh / 2, v1=v + oh / 2,
                        w=ow, h=oh))
    for o in units:
        c, ax_o, size = _xyz(o.get("center")), _xyz(o.get("axis"), 2), _xyz(o.get("size"))
        if not (c and ax_o and size):
            continue
        x, z = ax_o, (-ax_o[1], ax_o[0])
        us, ds = [], []
        for s, q in ((-1, -1), (1, -1), (1, 1), (-1, 1)):
            px = c[0] + x[0] * size[0] / 2 * s + z[0] * size[2] / 2 * q - a[0]
            pz = c[2] + x[1] * size[0] / 2 * s + z[1] * size[2] / 2 * q - a[1]
            us.append(px * ax + pz * az)
            ds.append(px * n[0] + pz * n[1])
        near = min(ds)
        if near > 0.4 or near < -0.3 or max(us) <= 0 or min(us) >= L:
            continue
        v0 = c[1] - size[1] / 2 - y0
        out.append(dict(kind="unit", key=o["key"], label=o["_title"], u0=min(us), u1=max(us), v0=v0, v1=v0 + size[1]))
    return out


def _svg(W, H, label, inner, img=None):
    big = max(W, H)
    fs, pad = big * 0.034, big * 0.13
    t = fs * 0.35
    dy, dx = H + pad * 0.45, -pad * 0.45
    body = [f'<svg class="elev" viewBox="{-pad:.3f} {-fs * 1.2:.3f} {W + pad * 1.25:.3f} {H + pad + fs * 1.2:.3f}" role="img" '
            f'aria-label="{escape(label)}" xmlns="http://www.w3.org/2000/svg">']
    if img:
        body.append(f'<image href="{img}" x="0" y="0" width="{W:.3f}" height="{H:.3f}" preserveAspectRatio="none"/>')
    else:
        body.append(f'<rect x="0" y="0" width="{W:.3f}" height="{H:.3f}" fill="#f4efe6"/>')
    body.append(inner(fs))
    ln = lambda x1, y1, x2, y2: (f'<line x1="{x1:.3f}" y1="{y1:.3f}" x2="{x2:.3f}" y2="{y2:.3f}" stroke="#2b2926" '
                                 'stroke-width="1" vector-effect="non-scaling-stroke"/>')
    body.append(f'<rect x="0" y="0" width="{W:.3f}" height="{H:.3f}" fill="none" stroke="#2b2926" stroke-width="1.5" vector-effect="non-scaling-stroke"/>')
    body += [ln(0, dy, W, dy), ln(-t, dy + t, t, dy - t), ln(W - t, dy + t, W + t, dy - t),
             ln(dx, 0, dx, H), ln(dx - t, t, dx + t, -t), ln(dx - t, H + t, dx + t, H - t)]
    return body, fs, dx, dy


def _txt(x, y, s, fs, extra=""):
    return (f'<text x="{x:.3f}" y="{y:.3f}" font-size="{fs:.3f}" text-anchor="middle" dominant-baseline="middle" '
            f'font-family="IBM Plex Mono, Menlo, monospace" fill="#2b2926" {extra}>{escape(s)}</text>')


def unit_elevation(o: dict, img: str | None, tape: dict | None) -> str:
    """A unit's front, to scale: its front photo (shelves, openings) or the scan's box."""
    fr = o.get("front") or {}
    size = _xyz(o.get("size")) or [0.5, 0.5, 0.5]
    W = _num(fr.get("width"), size[0]) or size[0]
    H = _num(fr.get("height"), size[1]) or size[1]
    tape = tape or {}
    tw, th = _num(tape.get("width")), _num(tape.get("height"))
    shelves = [h for h in (_num(x) for x in fr.get("shelves") or []) if h is not None and 0 < h < H]
    sure = fr.get("confirmed")

    def inner(fs):
        out = []
        for i, h in enumerate(shelves):
            dash = "" if not sure or i >= len(sure) or sure[i] else ' stroke-dasharray="7 5"'
            out.append(f'<line x1="0" x2="{W:.3f}" y1="{H - h:.3f}" y2="{H - h:.3f}" stroke="#ffb000" stroke-width="2.5"{dash} '
                       'vector-effect="non-scaling-stroke"/>')
        edges = [0.0] + sorted(shelves) + [H]
        opens = [(edges[i - 1], edges[i]) for i in range(1, len(edges)) if edges[i] - edges[i - 1] > 0.05][::-1]
        if len(opens) > 1:
            for i, (b, top) in enumerate(opens):
                size_ = min(fs * 0.85, (top - b) * 0.6)
                lab = f"{i + 1}: ≈ {_fin(top - b)}"
                tw_ = len(lab) * size_ * 0.62
                x1, y = W - size_ * 0.4, H - (b + top) / 2
                out.append(f'<rect x="{x1 - tw_ - size_ * 0.25:.3f}" y="{y - size_ * 0.62:.3f}" width="{tw_ + size_ * 0.5:.3f}" '
                           f'height="{size_ * 1.24:.3f}" rx="{size_ * 0.3:.3f}" fill="#ffb000"/>')
                out.append(_txt(x1, y, lab, size_, 'text-anchor="end" font-weight="600" fill="#1c1300"').replace('text-anchor="middle" ', ""))
        return "".join(out)

    title = o["_title"]
    body, fs, dx, dy = _svg(W, H, f"Front elevation of {title}", inner, img if fr else None)
    body.append(_txt(W / 2, dy + fs * 0.95, f"✓ {_fin(tw / M_TO_IN)}" if tw else f"≈ {_fin(W)}", fs))
    body.append(_txt(dx - fs * 0.9, H / 2, f"✓ {_fin(th / M_TO_IN)}" if th else f"≈ {_fin(H)}", fs,
                     f'transform="rotate(-90 {dx - fs * 0.9:.3f} {H / 2:.3f})"'))
    body.append("</svg>")
    depth = _num((tape or {}).get("depth"))
    cap = ("Front photo at its real size; shelf edges in yellow (dashed: not confirmed by the depth scan)." if fr and img
           else "Drawn from the scan's box: the front wasn't photographed straight on, so no shelves are shown.")
    cap += f" Depth {'✓ ' + _fin(depth / M_TO_IN) if depth else '≈ ' + _fin(size[2])}."
    return f'<figure class="elev">{"".join(body)}<figcaption class="note">{escape(cap)}</figcaption></figure>'


def wall_elevation(t: dict, k: int, img: str | None, units: list[dict], linked: set[str]) -> str:
    w = t["walls"][k]
    W, H = _num(w.get("length"), 1), _num(w.get("height"), 2.4)
    items = wall_items(t, k, units)
    colours = {"door": "#a0602a", "window": "#2f6fbf"}

    def inner(fs):
        out = []
        for it in items:
            x0, x1 = max(0, it["u0"]), min(W, it["u1"])
            y0, y1 = H - min(H, it["v1"]), H - max(0, it["v0"])
            if x1 - x0 < 0.02 or y1 - y0 < 0.02:
                continue
            c = colours.get(it["kind"], "#8c7a55")
            txt = it["label"] if it["kind"] == "unit" else f'{it["label"]} {_fin(it["w"])} × {_fin(it["h"])}'
            ls = fs * 0.8
            lw = len(txt) * ls * 0.56 + ls * 0.5
            lx = max(0.0, min(x0, W - lw))  # the label stays inside the drawing
            g = (f'<rect x="{x0:.3f}" y="{y0:.3f}" width="{x1 - x0:.3f}" height="{y1 - y0:.3f}" fill="none" stroke="{c}" stroke-width="2"'
                 + (' stroke-dasharray="6 4"' if it["kind"] == "unit" else "") + ' vector-effect="non-scaling-stroke"/>'
                 + f'<rect x="{lx:.3f}" y="{y0:.3f}" width="{lw:.3f}" height="{ls * 1.35:.3f}" fill="{c}"/>'
                 + f'<text x="{lx + ls * 0.25:.3f}" y="{y0 + ls * 0.7:.3f}" font-size="{ls:.3f}" dominant-baseline="middle" '
                   f'font-family="Jost, Helvetica, Arial, sans-serif" font-weight="600" fill="#fff">{escape(txt)}</text>')
            if it["kind"] == "unit" and it["key"] in linked:
                g = f'<a href="#{anchor(it["key"])}">{g}</a>'
            out.append(g)
        return "".join(out)

    body, fs, dx, dy = _svg(W, H, f"Elevation of {w.get('key', 'wall')}", inner, img)
    body.append(_txt(W / 2, dy + fs * 0.95, _fin(W), fs))
    body.append(_txt(dx - fs * 0.9, H / 2, _fin(H), fs, f'transform="rotate(-90 {dx - fs * 0.9:.3f} {H / 2:.3f})"'))
    body.append("</svg>")
    cap = ("Photo projected onto the wall, seen from inside the room: flat things are to scale; anything standing out "
           "from it looks stretched." if img else "No photo of this wall: drawn from the scan.")
    return f'<figure class="elev">{"".join(body)}<figcaption class="note">{escape(cap)}</figcaption></figure>'


def plan_svg(t: dict, units: list[dict], wall_links: set[int], unit_links: set[str]) -> str:
    """From above: walls with their lengths and the units, each a link to its elevation."""
    walls = [(k, w, _xyz(w.get("a"), 2), _xyz(w.get("b"), 2), _xyz(w.get("normal"), 2)) for k, w in enumerate(t.get("walls") or [])]
    walls = [x for x in walls if x[2] and x[3]]
    if not walls:
        return ""
    pts = [p for _, _, a, b, _ in walls for p in (a, b)]
    x0, x1 = min(p[0] for p in pts) - 0.7, max(p[0] for p in pts) + 0.7
    z0, z1 = min(p[1] for p in pts) - 0.7, max(p[1] for p in pts) + 0.7
    out = [f'<svg class="plan" viewBox="{x0:.3f} {z0:.3f} {x1 - x0:.3f} {z1 - z0:.3f}" role="img" aria-label="Floor plan" '
           'xmlns="http://www.w3.org/2000/svg">']
    poly = (t.get("floor") or {}).get("polygon") or []
    if len(poly) > 2:
        out.append('<polygon points="' + " ".join(f"{p[0]:.3f},{p[1]:.3f}" for p in poly) + '" fill="#fff"/>')
    # Units without a page first, and not catching taps, so a linked unit under one still opens.
    for o in sorted(units, key=lambda o: o["key"] in unit_links):
        c, ax, size = _xyz(o.get("center")), _xyz(o.get("axis"), 2), _xyz(o.get("size"))
        if not (c and ax and size):
            continue
        z = (-ax[1], ax[0])
        corner = lambda s, q: (c[0] + ax[0] * size[0] / 2 * s + z[0] * size[2] / 2 * q, c[2] + ax[1] * size[0] / 2 * s + z[1] * size[2] / 2 * q)
        pts_ = " ".join(f"{x:.3f},{y:.3f}" for x, y in (corner(-1, -1), corner(1, -1), corner(1, 1), corner(-1, 1)))
        linked = o["key"] in unit_links
        g = (f'<polygon points="{pts_}" fill="{"#f1e8d6" if linked else "none"}" stroke="#8c7a55" stroke-width="0.025"'
             + ("" if linked else ' pointer-events="none"') + '/>'
             f'<text x="{c[0]:.3f}" y="{c[2]:.3f}" font-size="0.15" text-anchor="middle" dominant-baseline="middle" '
             f'font-family="Jost, Helvetica, Arial, sans-serif" fill="#2b2926"' + ("" if linked else ' pointer-events="none"')
             + f'>{escape(o["key"].split(" ")[0])}</text>')
        out.append(f'<a href="#{anchor(o["key"])}"><title>{escape(o["_title"])}: elevation</title>{g}</a>' if linked else g)
    for k, w, a, b, n in walls:
        g = (f'<line x1="{a[0]:.3f}" y1="{a[1]:.3f}" x2="{b[0]:.3f}" y2="{b[1]:.3f}" stroke="#2b2926" stroke-width="0.08" stroke-linecap="square"/>')
        if n:
            mx, mz = (a[0] + b[0]) / 2 - n[0] * 0.32, (a[1] + b[1]) / 2 - n[1] * 0.32
            label = f'{str(w.get("key", f"Wall W{k + 1}")).replace("Wall ", "")} {_fin(_num(w.get("length"), 0))}'
            ang = math.degrees(math.atan2(b[1] - a[1], b[0] - a[0]))
            ang = ang - 180 if ang > 90 else ang + 180 if ang < -90 else ang  # along the wall, never upside down
            g += (f'<text x="{mx:.3f}" y="{mz:.3f}" font-size="0.17" text-anchor="middle" dominant-baseline="middle" '
                  f'transform="rotate({ang:.1f} {mx:.3f} {mz:.3f})" '
                  f'font-family="IBM Plex Mono, Menlo, monospace" fill="{"#8c7a55" if k in wall_links else "#7a736a"}"'
                  + (' text-decoration="underline"' if k in wall_links else "") + f'>{escape(label)}</text>')
        if k in wall_links:
            g = (f'<a href="#wall-w{k + 1}"><title>{escape(w.get("key", ""))}: elevation</title>'
                 f'<line x1="{a[0]:.3f}" y1="{a[1]:.3f}" x2="{b[0]:.3f}" y2="{b[1]:.3f}" stroke="transparent" stroke-width="0.4"/>{g}</a>')
        out.append(g)
    out.append("</svg>")
    return "".join(out)
