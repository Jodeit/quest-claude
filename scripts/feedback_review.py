#!/usr/bin/env python3
"""A RoomScan feedback session (Settings -> Record feedback sessions; shared from the home screen as a
.zip) as one HTML page to read: the timeline, each moment's events beside the app's screen at that
moment, spoken notes highlighted, and a summary on top (how long, which hints showed for how long,
what was tapped, coverage at the end).

    python3 scripts/feedback_review.py feedback-20261201-101500-Room-6.zip [out.html]

Standard library only. Images are embedded, so the page stands alone.
"""

from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

# The builder lives in roomscan (spatial/roomscan/feedback.py), standard library only: load the file
# itself so this runs without installing roomscan.
_spec = importlib.util.spec_from_file_location("roomscan_feedback", Path(__file__).resolve().parents[1] / "spatial/roomscan/feedback.py")
fb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(fb)

if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    d = fb.open_session(Path(sys.argv[1]))
    out = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(f"feedback-{d.name}.html")
    print(fb.build_review(d, out))
