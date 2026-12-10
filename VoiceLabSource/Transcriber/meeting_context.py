"""Bounded, session-bound context shared by all meeting processors.

Text events are deltas at receipt time, not aligned audio utterances. They are
supplementary evidence; the original-audio transcript remains authoritative.
"""
import hashlib
import json
from pathlib import Path

LIMIT = 16 * 1024 * 1024


def read_context(session, session_id):
    root = Path(session)
    context = {"schema_version": 1, "session_id": session_id, "artifacts": {},
               "live_text": [], "timing": "receipt_only; audio alignment unknown"}
    for name in ("manifest.json", "live-text.jsonl"):
        path = root / name
        if path.is_symlink():
            raise ValueError("linked meeting context")
        if not path.exists():
            continue
        if not path.is_file() or path.stat().st_size > LIMIT:
            raise ValueError("meeting context exceeds limit")
        raw = path.read_bytes()
        context["artifacts"][name] = {"file": name, "sha256": hashlib.sha256(raw).hexdigest()}
        if name == "manifest.json":
            manifest = json.loads(raw)
            if manifest.get("session_id", "").lower() != session_id.lower():
                raise ValueError("foreign meeting context")
            # Explicit portable fields only: never send local paths or arbitrary
            # capture metadata to an API as part of the context.
            context["tracks"] = [{k: track[k] for k in (
                "id", "file", "role", "language", "clock_status", "clock_reason") if k in track}
                for track in manifest.get("tracks", [])]
        else:
            for line in raw.splitlines():
                row = json.loads(line)
                if row.get("session_id", "").lower() != session_id.lower():
                    raise ValueError("foreign live text")
                if row.get("kind") not in ("source", "translation") or not isinstance(row.get("text"), str):
                    raise ValueError("invalid live text")
                context["live_text"].append({k: row[k] for k in (
                    "id", "kind", "direction", "flow", "text", "received_at_ms", "timing_status", "audio_alignment") if k in row})
    revision = hashlib.sha256(json.dumps(context, sort_keys=True, ensure_ascii=False).encode()).hexdigest()
    return context, revision
