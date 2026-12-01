"""Vercel's entry point: the relay app (../relay.py)."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from relay import app  # noqa: E402,F401
