# roomscan: room scans to IFC, over MCP

Scan a room with an iPhone Pro (Apple RoomPlan, LiDAR), and let any LLM turn it into an IFC4
building model: check it, fix it, add what the scanner missed, name things, set properties.

```
iPhone (RoomPlan export) ──POST /scans──▶ roomscan MCP server ◀──MCP── Claude / any LLM
                                              │
                                              └─▶ IfcOpenShell ─▶ model.ifc
```

The phone side is [RoomScan](../ios/RoomScan/README.md), an iOS app that streams the room to the
server while you scan and sends the processed result at the end.

The server runs anywhere Python does: the Quest headset's Ubuntu (Qlaude keeps it running), a Mac,
a PC, a cloud box.

![Floor plan of the sample scan, as get_plan draws it](../docs/roomscan-plan.png)

## Quick start

```bash
scripts/roomscan setup                      # once: a venv with ifcopenshell, mcp, pillow
scripts/roomscan convert spatial/samples/living-room.json room.ifc
```

On the headset, `scripts/setup.sh` puts `roomscan` on the PATH; run `roomscan setup` once
(needs `apt install -y python3-venv`).

### With Claude Code on the same machine (stdio)

```bash
claude mcp add roomscan -- roomscan serve
```

Then: *"Import ~/scans/lounge.json, check it against the plan, and build the IFC model."*

### For other machines and LLMs (HTTP)

```bash
roomscan serve --http 0.0.0.0:8765
```

It prints a bearer token (made once, kept in `~/.local/share/roomscan/token`). Every request
except `GET /health` needs `Authorization: Bearer <token>`.

| Endpoint | What it does |
|---|---|
| `POST /mcp` | MCP over streamable HTTP |
| `GET /scans` | The scans stored here |
| `POST /scans?name=Lounge` | Upload a RoomPlan export (JSON body); add `&stage=live` while still scanning |
| `PUT /scans/<id>` | A newer capture of the same scan (`?stage=live` while scanning, none for the final one; `?name=` renames it) |
| `POST /feedback/<id>/events` | Feedback session timeline lines from the app (a JSON array) |
| `PUT /feedback/<id>/screens/<t>.jpg`, `.../notes/<t>.m4a` | A session's screens and spoken notes |
| `GET /feedback` | The feedback sessions here |
| `GET /scans/<id>/model.ifc` | Download the last built model |
| `GET /health` | Liveness, no token |

To reach it from claude.ai or another cloud client, put it behind an HTTPS tunnel (Cloudflare
Tunnel, Tailscale Funnel) and pass `--public-url https://…` so `build_ifc` returns download links.

## Digital twin: a scan as a shared page

```bash
roomscan twin Scans.zip out/        # the app's More -> Share scan bundle, zipped or unzipped
roomscan twin Scans.zip out/ --splat room.ply   # with a Gaussian splat trained from it (splat/)
```

**Elevations** shows every wall and every cabinet or storage unit straight on, to scale. A unit is
drawn as an architect would (outline, side panels, ¾" shelf boards unless a tape says otherwise,
clear openings chained up the side, overall height and width, feet-inch notation) beside its front
photo; tape readings replace the estimates; walls
outline their doors, windows and the units against them, each unit a link to its own elevation.
On the **Plan** tab each wall and unit links to its elevation, and opening a wall turns the 3D
view to face it.

The client report (`roomscan report`) carries the same drawings: a plan whose walls and units
link to their sections, each unit's front elevation leading its section, and an elevation page
for each wall with a photo or a unit in the report against it (units on it link to theirs).

**Splat** shows a Gaussian splat of the room, trained on a free GPU from the scan's own frames
([`splat/`](splat/README.md)): built in with `--splat`, or added on the page from the notebook's
`.ply` (shared with the team like an added scan).

makes `out/index.html` and what it loads: the room as a photo-real LiDAR mesh (when the scan has a
photo-real pass) and as a dollhouse of photo walls, its spots with the shelves found and their
sizes, photos, and a plan. Publish the folder as a Claude artifact (the `make_twin` MCP tool returns
the recipe) and share it: the team walks the room, measures in it, names spots, and records tape
measurements, products and notes per spot, kept in the artifact's shared store.

The mesh is processed the way photogrammetry tools do it: lined up with RoomPlan's room (undoing
the world jump ARKit makes when its mesh mode starts, then a point-to-plane fit), trimmed to the
room, walls flattened by snapping vertices within 4 cm onto RoomPlan's planes, painted per triangle
from the sharpest (Laplacian variance), most head-on, closest frame where it's the nearest surface
(a depth buffer per frame), with per-frame exposure gains solved from overlaps, re-wound to face
that frame so near walls vanish in the dollhouse view, and shrunk by vertex clustering (2.5 cm).
On a real office scan: 12 s, 96% of the surface painted, 276k triangles.

## MCP tools

| Tool | |
|---|---|
| `list_scans`, `import_scan` | What's stored; store a RoomPlan JSON from a local file |
| `get_scan` | The scan as plan data: spaces (outline, area), walls, doors/windows (host wall, offset, sill), objects (category, IFC class, centre, size, rotation), warnings |
| `get_plan` | The floor plan as a PNG, labelled with element ids |
| `edit_element` | Rename, reclassify, remove a false detection, wall thickness and which side of the scanned face it goes |
| `set_properties` | Any property set, e.g. `Pset_WallCommon.IsExternal` |
| `add_element` | Something the scanner missed, as a box (radiator, column, built-in) |
| `set_names`, `set_defaults`, `add_note` | Project/building/storey names; default wall thickness; notes |
| `build_ifc` | Write the model; returns counts, schema validation errors and a download link |
| `make_twin` | A RoomScan scan bundle -> a shared 3D twin page folder, with the Artifact publish recipe |

Resources: `scans://index`, `scan://<id>/summary` (updates are announced to subscribers),
`scan://<id>/plan.svg`.

While a phone is still scanning, a scan's stage is `live` and its capture is replaced every couple
of seconds; `get_scan` says so. Read it to coach the person scanning; edit once it's `final`
(element ids can shift until then).

Edits never touch the scan. They're kept in `edits.json` next to it, so the model is always
scan + edits, rebuilt from scratch.

## What the model contains

- **Walls**: `IfcWall` per scanned wall, its thickness (default 0.15 m) added *outside* the room
  because the scanner only sees the room-side face. Walls run past corners so outside corners close.
- **Doors and windows**: an `IfcOpeningElement` cuts the wall; a parametric `IfcDoor`/`IfcWindow`
  fills it. RoomPlan openings without a door become just the cut.
- **Spaces**: `IfcSpace` from the wall loop (area, perimeter, volume as `Qto_SpaceBaseQuantities`),
  named from RoomPlan's room label where it has one, over a 200 mm `IfcSlab` floor.
- **Objects**: RoomPlan's 16 categories mapped to IFC (sofa → `IfcFurniture.SOFA`, toilet →
  `IfcSanitaryTerminal.TOILETPAN`, fridge → `IfcElectricAppliance.REFRIGERATOR`, …) as boxes.
- **Provenance**: every element has `Pset_QlaudeScan` with its element id, RoomPlan UUID and scan
  confidence.

## Coordinates

RoomPlan works in ARKit's frame (Y up, origin where the phone started). roomscan converts to IFC's
Z up (`x, -z, y`) and puts each story's floor at z = 0. All tools use that frame, in metres.

## Limits

- Wall thickness is a guess unless the LLM or you set it.
- Several rooms (a RoomPlan `CapturedStructure`) are read, but interior walls get thickness on one
  side only; set `thickness_side: "center"` on shared walls. If the walls don't close into one
  loop, the space outline falls back to a convex hull (with a warning).
- Curved walls are modelled straight (with a warning).
- Objects are boxes, which is all RoomPlan measures.
- The JSON layout follows `JSONEncoder` output of RoomPlan's `CapturedRoom`. The reader accepts the
  variants seen in the wild (16-float or 4×4 transforms, `{"wall":{}}` or `"wall"` categories), but
  it's tested against the generated sample in `samples/`, not yet a real device export.

## Development

```bash
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt pytest
.venv/bin/python -m pytest tests
python -m roomscan sample samples/living-room.json   # regenerate the sample
```

The tests check geometry against the sample room's known layout, run every tool through an
in-process MCP client, and the HTTP token and upload paths.

## Feedback sessions (the app's UX)

With **Record feedback sessions** on in RoomScan, each scan streams a timeline here (under
`~/.local/share/roomscan/feedback/`): the app's screen about once a second, phases, hints and how
long they stayed, coverage, taps, errors, and spoken notes transcribed on the phone. A Claude
connected to the server follows it with `list_feedback_sessions`, `feedback_timeline` (pass
`since` = the last `last_t`), `feedback_screen` (the screen at a moment) and `feedback_review` (one
HTML page). `scripts/feedback_review.py` makes the same page from a session the app shared as a .zip.

### The relay: feedback sessions on the public internet (Vercel + Neon)

`spatial/relay/` is a small stand-in for `roomscan serve` that runs free on Vercel, so the phone
can stream a feedback session from anywhere and any Claude (claude.ai, a cloud Claude Code session)
can follow it live. It takes the same uploads the app already makes (`/feedback/...`, and
`/scans` so live scan uploads don't fail; it keeps only each scan's latest capture and builds no
IFC) and serves the four feedback tools over MCP (stateless, JSON replies). Storage is Neon
Postgres; screens are re-encoded to about 30 KB, and only the newest 20 sessions (none older than
14 days) are kept, to stay inside the free tiers.

- Vercel project: Root Directory `spatial/relay`, connected to this repo, so a push to `main`
  deploys it. Add Neon from the project's Storage tab (sets `DATABASE_URL`), and set `RELAY_TOKEN`
  (any long random string). Optional: `RELAY_KEEP_SESSIONS`, `RELAY_KEEP_DAYS`.
- Phone: RoomScan → Settings → server `https://<project>.vercel.app`, the token.
- Claude: add a custom connector at `https://<project>.vercel.app/mcp/<token>` (the token in the
  path, for clients that take only a URL), or send `Authorization: Bearer <token>` to `/mcp`.
- `relay/feedback.py` is a copy of `roomscan/feedback.py` (Vercel deploys the folder alone);
  `tests/test_relay.py` fails when they differ. Locally: `RELAY_SQLITE=relay.db RELAY_TOKEN=…
  uvicorn relay:app` from `spatial/relay`.
