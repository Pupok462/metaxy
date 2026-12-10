#!/usr/bin/env python3
"""Review VoiceLab's local, content-free monitor journal or older quality snapshots."""

import argparse
from collections import Counter, defaultdict, deque
import json
from pathlib import Path
import re
import sys

DEFAULT_ROOT = Path.home() / "Library/Application Support/LiveCallTranslator"
MAX_LINE = 64 * 1024
MAX_FILE = 16 * 1024 * 1024
MAX_EVENTS = 240

# Match labels individually. Earlier builds omit some fields.
NUMBER = r"(\d+(?:[.,]\d+)?)"
LEGACY_METRICS = {
    "sent_s": "отправлено ~ с",
    "received_s": "PCM API ~ с",
    "playback_queue_s": "очередь аудиовыхода ~ с",
    "drops": "сбросы ~",
    "first_api_voice_s": "первый PCM API ~ с",
    "first_driver_voice_s": "первый голос подтверждён драйвером ~ с",
    "silence_removed_s": "убрано цифровой тишины ~ с",
    "capture_queue_p95_ms capture_queue_peak_ms": "очередь захвата p95 ~ мс / max ~ мс",
    "send_p95_ms send_peak_ms": "отправка p95 ~ мс / max ~ мс",
    "api_voiced_s": "PCM API выше порога голоса ~ с",
    "pending_send_ms": "незавершённая отправка ~ мс",
    "original_fifo_s original_fifo_peak_s": "FIFO оригинала ~ с / max ~ с",
    "playback_drains": "опустошения очереди ~",
    "short_refills short_refill_gap_ms": "короткие возобновления ~ / max ~ мс",
    "last_api_pcm_gap_s": "с последнего PCM API ~ с",
    "rtt_p50_ms rtt_p95_ms rtt_max_ms ping_samples": "WebSocket RTT p50 ~ / p95 ~ / max ~ мс (~ проб)",
    "ping_failures": "ping ошибок/таймаутов ~",
    "capture_gap_p95_ms capture_gap_max_ms capture_excess_p95_ms": "интервал захвата p95 ~ мс / max ~ мс (избыток p95 ~ мс)",
    "voiced_s quiet_s": "энергия речи ~ с / тишины ~ с",
    "clip_percent": "клиппинг ~%",
    "rms": "RMS ~",
    "peak": "пик ~",
    "handshake_s": "подключение ~ с",
}
LEGACY_PATTERNS = [(keys.split(), re.compile(re.escape(label).replace(r"\~", NUMBER)))
                   for keys, label in LEGACY_METRICS.items()]


def legacy_report(path):
    with path.open("rb") as handle:
        content = handle.read(MAX_LINE).decode("utf-8", errors="replace")
    result = {"id": path.stem, "source": "legacy_snapshot", "path": str(path),
              "routes": {}, "maxima": {}, "events": []}
    for line in content.splitlines():
        for prefix, lane in (("Вход: ", "incoming"), ("Выход: ", "outgoing")):
            if not line.startswith(prefix):
                continue
            tail = line[len(prefix):]
            if tail.startswith("отправлено "):
                sampled = {}
                for keys, pattern in LEGACY_PATTERNS:
                    match = pattern.search(tail)
                    if match:
                        sampled.update(zip(keys, (float(v.replace(",", ".")) for v in match.groups())))
                reason = re.search(r"причина сбоя ([\w.-]+)", tail)
                if reason:
                    result["events"].append({"type": "failure_snapshot", "direction": lane, "reason": reason[1]})
                result["maxima"][lane] = sampled
            else:
                result["routes"][lane] = tail
        if line.startswith("Сбой:"):
            match = re.search(r"класс восстановления ([\w.-]+)", line)
            if match:
                result["recovery"] = match[1]
    return result


MONITOR_NAME = re.compile(r"session-(\d{8}T\d{9}Z)-([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})(\.1)?\.jsonl")
CONTEXT = {"direction", "engine", "phase", "fastRoute", "failure", "recovery", "outMode", "inMode"}
CODES = {"outPhase", "inPhase", "fastRoute", "outEngine", "inEngine", "outMode", "inMode",
         "faultCode", "recoveryCode", "wireGeneration", "osError", "isHeld", "isMuted",
         "hasRoute", "isWaitingForSpeech", "renderedVoice", "subtitles"}
METRICS = set("""
fifoSeconds fifoPeakSeconds outputQueueSeconds inputQueueMs sendMs rttMs pingFailures drops
sentSeconds receivedSeconds voicedSeconds providerGapSeconds firstVoiceSeconds firstRenderSeconds
playbackGapSeconds pendingSendMs sendPeakMs inputQueuePeakMs rttSamples warmMs
capturedVoiceSeconds capturedQuietSeconds captureGapP95Ms inputLevel outputLevel retryDelaySeconds
""".split())


def finite_number(value):
    return type(value) in (int, float) and -1e308 <= value <= 1e308


def short_token(value):
    return isinstance(value, str) and len(value) <= 100 and re.fullmatch(r"[\w.+:-]+", value)


def read_events(path, warnings):
    with path.open("rb") as handle:
        size = handle.seek(0, 2)
        handle.seek(0)
        if size > MAX_FILE:
            # The writer rotates journals. Limit reads even for a damaged oversized file.
            handle.seek(size - MAX_FILE)
            handle.readline(MAX_LINE)
            warnings["truncated_file"] += 1
        while handle.tell() < size:
            line = handle.readline(min(size - handle.tell(), MAX_LINE + 1))
            if not line:
                break
            if len(line) > MAX_LINE:
                while line and not line.endswith(b"\n") and handle.tell() < size:
                    line = handle.readline(min(size - handle.tell(), MAX_LINE + 1))
                warnings["oversized_row"] += 1
                continue
            if not line.endswith(b"\n"):
                warnings["incomplete_row"] += 1
                break
            try:
                event = json.loads(line)
            except (ValueError, UnicodeError, RecursionError):
                event = None
            if not isinstance(event, dict):
                warnings["invalid_row"] += 1
                continue
            yield event


def monitor_report(item):
    stamp, session_id, parts = item
    stages = deque(maxlen=MAX_EVENTS)
    counts, warnings = Counter(), Counter()
    maxima, peak_at, latest = {}, {}, {}
    first_time = last_time = version = None
    for path in parts:
        try:
            for row in read_events(path, warnings):
                kind = row.get("event")
                if (not short_token(kind) or not isinstance(row.get("session"), str)
                        or row["session"].casefold() != session_id.casefold()):
                    warnings["invalid_identity"] += 1
                    continue
                elapsed, time = row.get("elapsed"), row.get("time")
                if not finite_number(elapsed) or not short_token(time):
                    warnings["invalid_clock"] += 1
                    continue
                counts[kind] += 1
                dropped = row.get("monitorDropped", 0)
                if type(dropped) is int and 0 < dropped <= sys.maxsize:
                    warnings["writer_dropped_events"] += dropped
                first_time = first_time or time
                last_time = time
                if short_token(row.get("version")):
                    version = row["version"]
                raw_context = row.get("context")
                ctx = {k: v for k, v in raw_context.items() if k in CONTEXT and short_token(v)} if isinstance(raw_context, dict) else {}
                raw_values = row.get("values")
                vals = {k: v for k, v in raw_values.items() if k in CODES | METRICS and finite_number(v)} if isinstance(raw_values, dict) else {}
                lane = ctx.get("direction", "session")
                high = maxima.setdefault(lane, {})
                positions = peak_at.setdefault(lane, {})
                for key, val in vals.items():
                    if key in METRICS and (key not in high or val > high[key]):
                        high[key] = val
                        positions[key] = elapsed
                point = {"time": time, "elapsed": elapsed, "type": kind, "context": ctx, "values": vals}
                if kind == "sample":
                    latest[lane] = point
                else:
                    stages.append(point)
        except OSError:
            warnings["unreadable_part"] += 1
    if sum(counts.values()) and not counts["start"]:
        warnings["missing_start_marker"] += 1
    return {"id": session_id, "source": "monitor", "started_file_utc": stamp, "first_available_time": first_time,
            "last_time": last_time, "version": version, "parts": [str(p) for p in parts], "counts": dict(counts),
            "maxima": maxima, "peak_elapsed_s": peak_at, "last_samples": latest, "events": list(stages),
            "older_events_omitted": sum(counts.values()) - counts["sample"] - len(stages), "warnings": dict(warnings)}


def monitor_sessions(root):
    sessions = defaultdict(dict)
    for path in (root / "Monitor").glob("session-*.jsonl"):
        m = MONITOR_NAME.fullmatch(path.name)
        if m and path.is_file() and not path.is_symlink():
            sessions[(m[1], m[2])][bool(m[3])] = path
    return [(stamp, key, [parts[r] for r in (True, False) if r in parts])
            for (stamp, key), parts in sorted(sessions.items(), reverse=True)]


def display(reports):
    for report in reports:
        print(f"\n{report['id']}  [{report['source']}]")
        if report["source"] == "monitor":
            print(f"  {report['first_available_time']} — {report['last_time']} · VoiceLab {report['version']}")
            print("  События:", "  ".join(f"{k}={v}" for k, v in report["counts"].items()))
            if report["older_events_omitted"]:
                print(f"  Ранних переходов вне списка: {report['older_events_omitted']}")
            if report["warnings"]:
                print("  Чтение:", report["warnings"])
        else:
            print("  Снимок состояния. ID идентифицирует один отчёт.")
            for key, value in report["routes"].items():
                print(f"  {key}: {value}")
            if "recovery" in report:
                print("  recovery:", report["recovery"])
        for lane, metrics in report["maxima"].items():
            print(f"  {lane}:", "  ".join(f"{k}={v:g}" for k, v in metrics.items()))
        for event in report["events"]:
            prefix = f"{event['elapsed']:.2f}s" if 'elapsed' in event else ''
            details = event.get("context", {}) | event.get("values", {})
            if "reason" in event:
                details.update(direction=event["direction"], reason=event["reason"])
            print(f"  {prefix} {event['type']}", " ".join(f"{k}={v}" for k, v in details.items()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--last", type=int, metavar="N", help="review the latest N sessions (default 1)")
    group.add_argument("--session", metavar="ID", help="exact session UUID or legacy snapshot ID")
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT, help="LiveCallTranslator data directory")
    parser.add_argument("--json", action="store_true", help="emit a JSON array")
    args = parser.parse_args()
    limit = args.last if args.last is not None else 1
    if limit < 1:
        parser.error("--last must be positive")
    selection = monitor_sessions(args.root)
    if args.session:
        selection = [s for s in selection if s[1].casefold() == args.session.casefold()]
    if selection:
        reports = [monitor_report(s) for s in selection[:limit]]
    else:
        legacy = sorted((p for p in (args.root / "QualityDiagnostics").glob("*.txt")
                         if p.is_file() and not p.is_symlink() and (not args.session or p.stem == args.session)), reverse=True)
        reports = [legacy_report(p) for p in legacy[:limit]]
    if args.json:
        print(json.dumps(reports, indent=2, ensure_ascii=False, allow_nan=False))
    else:
        display(reports)
    if not reports:
        print("Подходящих сеансов или старых отчётов не найдено.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
