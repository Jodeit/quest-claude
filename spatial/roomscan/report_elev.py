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


def arch(m: float) -> str:
    """As on an architect's drawing: 2'-3 1/2", 15 1/2", 3/4" (to the eighth under 2", else the half inch)."""
    inches = m * M_TO_IN
    step = 8 if inches < 2 else 2
    n = round(inches * step)
    whole, part = divmod(n, step)
    frac = ""
    if part:
        num, den = part, step
        while num % 2 == 0 and den % 2 == 0:
            num //= 2
            den //= 2
        frac = f"{num}/{den}"
    feet, whole = divmod(whole, 12)
    inch = frac if whole == 0 and frac else (f"{whole} {frac}" if frac else f"{whole}")
    return f"{feet}'-{inch}\"" if feet else f"{inch}\""


TYPICAL_SHELF = 0.019


def clear_openings(shelves, height, thickness=TYPICAL_SHELF):
    from .twin import clear_openings as c

    return c(shelves, height, thickness)


def casework_svg(W: float, H: float, D: float, shelves: list[float], t: float, taped: dict, title: str,
                 has_front: bool, thickness_taped: bool = False) -> str:
    """A unit's front elevation as an architect draws it: the outline heavy, side panels and shelf boards
    (each `t` thick, on its shelf line) light, the clear openings chained up the right with the overall
    height outside, the width below, 45-degree ticks, and a title. `taped` holds tape measurements in
    metres (width, height, depth, "opening N" top first); they replace the estimates, marked with a tick."""
    k = 300 / max(W, H, 0.1)
    x0, top = 24.0, 14.0
    x1, bot = x0 + W * k, top + H * k
    opens = clear_openings(shelves, H, t)[::-1]  # top first
    chain = len(opens) > 1
    xc = x1 + 22
    xo = x1 + (58 if chain else 22)
    vw, vh = xo + 34, bot + 96
    y = lambda v: bot - v * k
    ink, faint = "#2b2926", "#7a736a"
    out = [f'<svg class="arch" viewBox="0 0 {vw:.1f} {vh:.1f}" role="img" aria-label="{escape("Front elevation of " + title)}" '
           'xmlns="http://www.w3.org/2000/svg" font-family="Jost, Helvetica, Arial, sans-serif">',
           f'<rect width="{vw:.1f}" height="{vh:.1f}" fill="#fff"/>']
    ln = lambda a, b, c, d, w=0.6, col=ink: out.append(f'<line x1="{a:.1f}" y1="{b:.1f}" x2="{c:.1f}" y2="{d:.1f}" stroke="{col}" stroke-width="{w}"/>')
    tick = lambda px, py: ln(px - 3, py + 3, px + 3, py - 3, 1)

    def txt(px, py, s, size=8.5, weight=400, rot=False, anchor="middle", col=ink):
        tr = f' transform="rotate(-90 {px:.1f} {py:.1f})"' if rot else ""
        out.append(f'<text x="{px:.1f}" y="{py:.1f}" font-size="{size}" font-weight="{weight}" text-anchor="{anchor}" '
                   f'dominant-baseline="middle" fill="{col}"{tr}>{escape(s)}</text>')

    def val(field, est):
        v = taped.get(field)
        return f"{arch(v)} ✓" if v else arch(est)

    out.append(f'<rect x="{x0:.1f}" y="{top:.1f}" width="{x1 - x0:.1f}" height="{bot - top:.1f}" fill="none" stroke="{ink}" stroke-width="1.6"/>')
    tp = t * k
    if shelves:
        ln(x0 + tp, top, x0 + tp, bot)
        ln(x1 - tp, top, x1 - tp, bot)
        for sh in shelves:
            yt = y(min(H, sh + t))
            out.append(f'<rect x="{x0 + tp:.1f}" y="{yt:.1f}" width="{x1 - x0 - 2 * tp:.1f}" height="{max(0.8, tp):.1f}" '
                       f'fill="#dcdcdc" stroke="{ink}" stroke-width="0.6"/>')
    if chain:
        for n, (b, tt) in enumerate(opens):
            txt(x0 + tp + 7, (y(tt) + y(b)) / 2, str(n + 1), 8, 600, anchor="start", col=faint)
        marks = sorted({round(y(v), 2) for o in opens for v in o})
        for m in marks:
            ln(x1 + 3, m, xc + 4, m, 0.4, faint)
        ln(xc, marks[0], xc, marks[-1])
        for m in marks:
            tick(xc, m)
        for n, (b, tt) in enumerate(opens):
            txt(xc + 9, (y(tt) + y(b)) / 2, val(f"opening {n + 1}", tt - b), 7.5, 500, rot=True)
    for m in (top, bot):
        ln(x1 + 3, m, xo + 4, m, 0.4, faint)
    ln(xo, top, xo, bot)
    tick(xo, top)
    tick(xo, bot)
    txt(xo + 10, (top + bot) / 2, val("height", H), 9, 600, rot=True)
    yw = bot + 20
    for xx in (x0, x1):
        ln(xx, bot + 3, xx, yw + 4, 0.4, faint)
    ln(x0, yw, x1, yw)
    tick(x0, yw)
    tick(x1, yw)
    txt((x0 + x1) / 2, yw - 7, val("width", W), 9, 600)
    ty = yw + 24
    txt(x0, ty, "FRONT ELEVATION", 9.5, 700, anchor="start")
    ln(x0, ty + 8, x0 + 112, ty + 8, 1.2)
    txt(x0, ty + 20, f"{title.upper()}   ·   DEPTH {val('depth', D)}", 7.5, 400, anchor="start", col=faint)
    note = ("No straight-on photo of its front, so no shelves: drawn from the scan's box." if not has_front
            else "No shelves found in its front photo." if not shelves
            else f"Shelves drawn {arch(t)} thick{' (taped)' if thickness_taped else ' (typical): tape one to correct'}.")
    txt(x0, ty + 33, note, 7, 400, anchor="start", col=faint)
    txt(x0, ty + 44, "Sizes are scan estimates unless marked ✓.", 7, 400, anchor="start", col=faint)
    out.append("</svg>")
    return "".join(out)


def unit_elevation(o: dict, img: str | None, tape: dict | None) -> str:
    """A unit's front elevation (architect's drawing) and, beside it, the front photo it was drawn from."""
    fr = o.get("front") or {}
    size = _xyz(o.get("size")) or [0.5, 0.5, 0.5]
    W = _num(fr.get("width"), size[0]) or size[0]
    H = _num(fr.get("height"), size[1]) or size[1]
    tape = {k: v / M_TO_IN for k, v in (tape or {}).items() if _num(v)}  # report tape is in inches
    shelves = [h for h in (_num(x) for x in fr.get("shelves") or []) if h is not None and 0 < h < H]
    t = tape.get("shelf thickness") or _num(fr.get("shelf_thickness"), TYPICAL_SHELF) or TYPICAL_SHELF
    svg = casework_svg(W, H, _num(fr.get("depth"), size[2]) or size[2], shelves, t, tape, o["_title"], bool(fr),
                       "shelf thickness" in tape)
    photo = (f'<figure class="ref"><img alt="Front of {escape(o["_title"])}, from the scan" src="{img}">'
             '<figcaption class="note">Front, from the scan</figcaption></figure>') if img and fr else ""
    return f'<div class="elevrow"><figure class="elev arch">{svg}</figure>{photo}</div>'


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
