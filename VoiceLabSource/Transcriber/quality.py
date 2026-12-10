#!/usr/bin/env python3
"""Скорер и механический нормализатор транскриптов meeting-transcribe.

Ядро — чистые функции без I/O. CLI: inventory / score / normalize.
Слова реплик не переписываются: только шапка, имена, склейка блоков, мусор ASR.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
from collections import Counter
from pathlib import Path
from pipeline import PERSONALIZATION


FIX_DATE = "2026-08-31"
SIDECAR_SUFFIX = ".orig"

HALLUCINATIONS = [
    "продолжение следует",
    "спасибо за просмотр",
    "субтитры",
    "редактор субтитров",
    "корректор",
    "спасибо за внимание",
    "подписывайтесь на канал",
    "субтитры сделал dimatorzok",
    "субтитры делал dimatorzok",
    "dimatorzok",
]

ME = ("владимир", "vladimir", "новиков", "novikov")
NOT_A_NAME = {
    "google", "chrome", "helper", "meet", "meeting", "impromptu", "zoom",
    "teams", "webex", "whereby", "jitsi", "telemost", "sync", "call", "room",
    "weekly", "daily", "standup", "видео", "звонок", "созвон", "встреча",
    "телемост", "конференция", "запись", "новая", "workplace",
    "claude", "monet", "клод", "моне",
}
ZOOM_ROOM_NAMES = {
    "claude monet",
    "клод моне",
    "claude",
    "monet",
}

SPEAKER_HEADER_RE = re.compile(r"^\*\*(.+?)\*\*\s*$")
STAMP_RE = re.compile(r"^\[(\d{1,2}:\d{2}(?::\d{2})?)\]\s*(.*)$")
FOLDER_DATE_RE = re.compile(r"^(20\d{2}-\d{2}-\d{2})")
GENERIC_SPEAKER_RE = re.compile(
    r"^(claude monet|клод моне|собеседник(?:\s+\d+)?|говорящий\s+\d+|гость|speaker\s+\d+)$",
    re.I,
)
HEADER_SPLIT_RE = re.compile(r"\n---\s*\n", re.M)

# Явные поля полной шапки. Дата в имени файла не считается.
HEADER_FIELDS = {
    "date": re.compile(r"(?im)^\s*[-*]\s*дата\s*:"),
    "duration": re.compile(r"(?im)^\s*[-*]\s*длительность\s*:"),
    "source": re.compile(r"(?im)^\s*[-*]\s*источник\s*:"),
    "attribution": re.compile(r"(?im)^\s*[-*]\s*(атрибуция|говорящие)\s*:"),
    "errors": re.compile(r"(?im)^\s*[-*]\s*(известные ошибки|ошибки распознавания)\s*:"),
}

FOLDER_NAME_HINTS = [(re.compile(pattern, re.I), name)
                     for pattern, name in PERSONALIZATION.get("folder_name_hints", [])]


def _norm_words(text: str) -> list[str]:
    return re.sub(r"[^\w\s]", " ", text.lower().replace("ё", "е")).split()


def _norm_name(name: str) -> str:
    return re.sub(r"\s+", " ", (name or "").strip().lower().replace("ё", "е"))


def is_zoom_room_name(name: str) -> bool:
    n = _norm_name(name)
    return n in ZOOM_ROOM_NAMES or n.startswith("claude monet")


def is_generic_speaker(name: str) -> bool:
    if not name:
        return True
    if is_zoom_room_name(name):
        return True
    return bool(GENERIC_SPEAKER_RE.match(_norm_name(name)))


def is_hallucination(text: str) -> bool:
    t = text.strip().lower().strip(".!… ")
    t = t.replace("ё", "е")
    if not t:
        return False
    for h in HALLUCINATIONS:
        if t == h or (t.startswith(h) and len(t) < len(h) + 12):
            return True
        if h in t and len(t) <= len(h) + 24 and "dimatorzok" in h:
            return True
    if "dimatorzok" in t:
        return True
    if t.startswith("продолжение следует"):
        return True
    return False


def remote_name(title: str | None) -> str | None:
    """Имя собеседника из названия встречи. Zoom-титул комнаты не имя."""
    if not title:
        return None
    found = []
    for chunk in re.split(r"[()\[\],;/|]|\band\b|\bи\b", title):
        m = re.search(r"\b([A-ZА-ЯЁ][a-zа-яё]+)\s+([A-ZА-ЯЁ][a-zа-яё]+)\b", chunk)
        if not m:
            continue
        name = f"{m.group(1)} {m.group(2)}"
        if is_zoom_room_name(name):
            continue
        low = name.lower().split()
        if any(w in name.lower() for w in ME) or any(w in NOT_A_NAME for w in low):
            continue
        if name not in found:
            found.append(name)
    return found[0] if len(found) == 1 else None


def collapse_loops(lines: list, limit: int = 2, max_period: int = 4):
    """Схлопывает цикл из 1–4 реплик, оставляя `limit` копий.

    `lines` — последовательность объектов с полем-текстом по индексу 3
    либо dict с ключом text. Возвращает (kept, n_dropped).
    """
    def text_of(row):
        if isinstance(row, dict):
            return row.get("text") or ""
        return row[3]

    keys = [" ".join(_norm_words(text_of(r))) for r in lines]
    n = len(lines)
    drop = [False] * n
    i = 0
    while i < n:
        found = None
        for period in range(1, max_period + 1):
            if i + 2 * period > n:
                continue
            cycle = keys[i:i + period]
            if not all(cycle) or keys[i + period:i + 2 * period] != cycle:
                continue
            j = i + period
            while j + period <= n and keys[j:j + period] == cycle:
                j += period
            if found is None or j - i > found[1] - found[0]:
                found = (i, j, period)
        if found:
            s0, e0, period = found
            for k in range(s0 + period * limit, e0):
                drop[k] = True
            i = e0
        else:
            i += 1
    kept = [r for r, d in zip(lines, drop) if not d]
    return kept, sum(drop)


def parse_transcript(text: str) -> dict:
    """Разобрать markdown инструмента на шапку и реплики."""
    if not text:
        return {
            "title": "",
            "header": "",
            "body": "",
            "utterances": [],
            "speaker_headers": [],
            "health": "",
        }
    parts = HEADER_SPLIT_RE.split(text, maxsplit=1)
    header = parts[0]
    body = parts[1] if len(parts) > 1 else ""
    title = ""
    m = re.search(r"^#\s+(.+)$", header, re.M)
    if m:
        title = m.group(1).strip()
    health = ""
    hm = re.search(r"\*\*Сохранность записи\.\*\*.*", header)
    if hm:
        health = hm.group(0).strip()

    utterances = []
    speaker_headers = []
    who = None
    for raw in body.splitlines():
        sm = SPEAKER_HEADER_RE.match(raw)
        if sm:
            who = sm.group(1).strip()
            speaker_headers.append(who)
            continue
        tm = STAMP_RE.match(raw)
        if tm:
            utterances.append({
                "ts": tm.group(1),
                "who": who or "",
                "text": tm.group(2),
            })
            continue
        if raw.strip() and who is not None and utterances and utterances[-1]["who"] == who:
            # продолжение строки без таймкода — часть предыдущей реплики
            utterances[-1]["text"] = utterances[-1]["text"] + "\n" + raw

    return {
        "title": title,
        "header": header,
        "body": body,
        "utterances": utterances,
        "speaker_headers": speaker_headers,
        "health": health,
    }


def header_flags(header: str) -> dict:
    return {key: bool(rx.search(header or "")) for key, rx in HEADER_FIELDS.items()}


def has_full_header(header: str) -> bool:
    flags = header_flags(header)
    return all(flags.values())


def unmerged_same_speaker_count(speaker_headers: list[str]) -> int:
    """Сколько раз шапка говорящего повторяется подряд без смены лица."""
    extra = 0
    prev = None
    for name in speaker_headers:
        if prev is not None and name == prev:
            extra += 1
        prev = name
    return extra


def score_transcript(text: str, *, path: str = "") -> dict:
    parsed = parse_transcript(text)
    utt = parsed["utterances"]
    n_lines = len(utt)
    headers = parsed["speaker_headers"]
    n_generic = sum(1 for u in utt if is_generic_speaker(u["who"]))
    n_hallu = sum(1 for u in utt if is_hallucination(u["text"]))
    _, n_loop = collapse_loops(
        [(None, None, u["who"], u["text"]) for u in utt]
    )
    # junk = галлюцинации или лишние витки петли; строка может быть обоим
    hallu_idx = {i for i, u in enumerate(utt) if is_hallucination(u["text"])}
    loop_drop = [False] * n_lines
    if n_lines:
        tuples = [(None, None, u["who"], u["text"]) for u in utt]
        keys = [" ".join(_norm_words(r[3])) for r in tuples]
        i = 0
        while i < n_lines:
            found = None
            for period in range(1, 5):
                if i + 2 * period > n_lines:
                    continue
                cycle = keys[i:i + period]
                if not all(cycle) or keys[i + period:i + 2 * period] != cycle:
                    continue
                j = i + period
                while j + period <= n_lines and keys[j:j + period] == cycle:
                    j += period
                if found is None or j - i > found[1] - found[0]:
                    found = (i, j, period)
            if found:
                s0, e0, period = found
                for k in range(s0 + period * 2, e0):
                    loop_drop[k] = True
                i = e0
            else:
                i += 1
    junk_idx = set(hallu_idx) | {i for i, d in enumerate(loop_drop) if d}
    n_junk = len(junk_idx)
    n_unmerged = unmerged_same_speaker_count(headers)
    speakers = []
    for u in utt:
        if u["who"] and u["who"] not in speakers:
            speakers.append(u["who"])
    flags = header_flags(parsed["header"])
    return {
        "path": path,
        "n_lines": n_lines,
        "n_blocks": len(headers),
        "n_generic_labels": n_generic,
        "n_hallucination_lines": n_hallu,
        "n_loop_extras": sum(loop_drop),
        "n_junk_lines": n_junk,
        "n_unmerged_blocks": n_unmerged,
        "has_unmerged": n_unmerged > 0,
        "full_header": all(flags.values()),
        "header_flags": flags,
        "speakers": speakers,
        "share_generic_labels": (n_generic / n_lines) if n_lines else 0.0,
        "share_junk_lines": (n_junk / n_lines) if n_lines else 0.0,
    }


def _empty_agg() -> dict:
    return {
        "n_files": 0,
        "n_lines": 0,
        "n_generic_labels": 0,
        "n_junk_lines": 0,
        "n_files_full_header": 0,
        "n_files_unmerged": 0,
        "share_full_header": 0.0,
        "share_generic_labels": 0.0,
        "share_junk_lines": 0.0,
        "share_files_unmerged": 0.0,
    }


def _finalize_agg(agg: dict) -> dict:
    n = agg["n_files"]
    lines = agg["n_lines"]
    agg["share_full_header"] = (agg["n_files_full_header"] / n) if n else 0.0
    agg["share_generic_labels"] = (agg["n_generic_labels"] / lines) if lines else 0.0
    agg["share_junk_lines"] = (agg["n_junk_lines"] / lines) if lines else 0.0
    agg["share_files_unmerged"] = (agg["n_files_unmerged"] / n) if n else 0.0
    return agg


def add_to_agg(agg: dict, file_score: dict) -> None:
    agg["n_files"] += 1
    agg["n_lines"] += file_score["n_lines"]
    agg["n_generic_labels"] += file_score["n_generic_labels"]
    agg["n_junk_lines"] += file_score["n_junk_lines"]
    agg["n_files_full_header"] += int(file_score["full_header"])
    agg["n_files_unmerged"] += int(file_score["has_unmerged"])


def session_date_from_path(path: str | Path) -> str | None:
    p = Path(path)
    for part in p.parts:
        m = FOLDER_DATE_RE.match(part)
        if m:
            return m.group(1)
    m = FOLDER_DATE_RE.search(p.name)
    return m.group(1) if m else None


def is_instrument_transcript(path: Path) -> bool:
    if not path.name.endswith(".transcript.md"):
        return False
    if "WRONG" in path.name:
        return False
    if "_v3turbo" in path.parts:
        return False
    return True


def is_instrument_razbor(path: Path) -> bool:
    if "РАЗБОР" not in path.name:
        return False
    if "WRONG" in path.name:
        return False
    if "_v3turbo" in path.parts:
        return False
    return True


def discover_transcripts(root: Path) -> list[Path]:
    files = [p for p in sorted(root.rglob("*.transcript.md")) if is_instrument_transcript(p)]
    return files


def score_corpus(files: list[Path], *, era_cut: str = FIX_DATE) -> dict:
    total = _empty_agg()
    before = _empty_agg()
    after = _empty_agg()
    file_rows = []
    for p in files:
        text = p.read_text(encoding="utf-8", errors="replace")
        rel = str(p)
        sc = score_transcript(text, path=rel)
        add_to_agg(total, sc)
        dt = session_date_from_path(p)
        if dt and dt < era_cut:
            add_to_agg(before, sc)
            era = "before"
        else:
            add_to_agg(after, sc)
            era = "from"
        sc = dict(sc)
        sc["era"] = era
        sc["session_date"] = dt
        file_rows.append(sc)
    result = _finalize_agg(total)
    result["era_cut"] = era_cut
    result["era"] = {
        f"before_{era_cut}": _finalize_agg(before),
        f"from_{era_cut}": _finalize_agg(after),
    }
    result["files"] = file_rows
    return result


def load_attribution(path: Path | None) -> dict:
    if path is None:
        cand = Path(__file__).with_name("attribution.json")
        path = cand if cand.exists() else None
    if path is None or not Path(path).exists():
        return {"by_folder": {}}
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    data.setdefault("by_folder", {})
    return data


def resolve_speakers(folder: str, title: str = "", attribution: dict | None = None) -> dict:
    """Кого как называть. Не выдумывает имён; Zoom-титул → Собеседник."""
    attribution = attribution or {}
    by_folder = attribution.get("by_folder") or {}
    mapping = {}
    source = ""
    entry = by_folder.get(folder) or {}
    if entry.get("map"):
        mapping.update(entry["map"])
        source = entry.get("source") or "attribution.json"
    for rx, name in FOLDER_NAME_HINTS:
        if rx.search(folder):
            mapping.setdefault("Собеседник", name)
            mapping.setdefault("Claude Monet", name)
            source = source or f"имя папки ({name})"
            break
    guessed = remote_name(title)
    if guessed:
        mapping.setdefault("Собеседник", guessed)
        source = source or f"session.json title → {guessed}"
    # Zoom-титул никогда не остаётся именем человека
    mapping["Claude Monet"] = mapping.get("Claude Monet") or mapping.get("Клод Моне") or "Собеседник"
    mapping["Клод Моне"] = mapping["Claude Monet"]
    if mapping.get("Claude Monet") == "Claude Monet":
        mapping["Claude Monet"] = "Собеседник"
        mapping["Клод Моне"] = "Собеседник"
    return {"map": mapping, "source": source, "title": title}


def apply_speaker_map(name: str, mapping: dict) -> str:
    if not name:
        return name
    if name in mapping:
        return mapping[name]
    if is_zoom_room_name(name):
        return mapping.get("Claude Monet") or "Собеседник"
    return name


def extract_header_bullet(header: str, key: str) -> str | None:
    rx = re.compile(rf"(?im)^\s*[-*]\s*{re.escape(key)}\s*:\s*(.*)$")
    m = rx.search(header or "")
    return m.group(1).strip() if m else None


def build_header(
    parsed: dict,
    *,
    date: str,
    duration: str,
    source: str,
    attribution: str,
    errors: str,
    extra_notes: list[str] | None = None,
) -> str:
    title = parsed["title"] or "Расшифровка"
    if not title.lower().startswith("расшифровка"):
        title_line = f"# Расшифровка: {title}"
    else:
        title_line = f"# {title}"
    model = extract_header_bullet(parsed["header"], "Модель")
    lines = [
        title_line,
        "",
        f"- Дата: {date}",
        f"- Длительность: {duration}",
        f"- Источник: {source}",
    ]
    if model:
        lines.append(f"- Модель: {model}")
    lines.append(f"- Атрибуция: {attribution}")
    lines.append(f"- Известные ошибки: {errors}")
    lines.append("- Текст расшифровки: слова реплик не переписывались; формат и метки говорящих нормализованы.")
    if extra_notes:
        for note in extra_notes:
            lines.append(f"- {note}")
    if parsed.get("health"):
        health = parsed["health"]
        # переименовать Zoom-титул в строке сохранности, если уже знаем настоящее имя
        lines.append("")
        lines.append(health)
    return "\n".join(lines) + "\n"


def render_body(utterances: list[dict]) -> str:
    if not utterances:
        return ""
    parts = []
    last = None
    for u in utterances:
        who = u["who"] or "Собеседник"
        if who != last:
            if last is not None:
                parts.append("")
            parts.append(f"**{who}**")
            last = who
        text = u["text"]
        ts = u.get("ts")
        if ts:
            parts.append(f"[{ts}] {text}")
        else:
            parts.append(text)
    return "\n".join(parts) + "\n"


def normalize_transcript(text: str, ctx: dict) -> tuple[str, dict]:
    """Вернуть (новый текст, отчёт о правках). Слова не-мусорных реплик те же."""
    parsed = parse_transcript(text)
    mapping = ctx.get("map") or {}
    actions = []
    renamed = {}
    kept = []
    n_hallu_drop = 0
    for u in parsed["utterances"]:
        new_who = apply_speaker_map(u["who"], mapping)
        if new_who != u["who"]:
            renamed[u["who"]] = new_who
        if is_hallucination(u["text"]):
            n_hallu_drop += 1
            continue
        kept.append({"ts": u["ts"], "who": new_who, "text": u["text"]})
    if renamed:
        actions.append("rename")
    if n_hallu_drop:
        actions.append("junk_hallucination")
    collapsed, n_loop = collapse_loops(
        [(u["ts"], None, u["who"], u["text"]) for u in kept]
    )
    if n_loop:
        actions.append("junk_loop")
        kept = [{"ts": r[0], "who": r[2], "text": r[3]} for r in collapsed]
    n_unmerged = unmerged_same_speaker_count(parsed["speaker_headers"])
    if n_unmerged:
        actions.append("glue")
    # после переименования склейка одинаковых соседей делается render_body
    date = ctx.get("date") or "не установлена"
    duration = ctx.get("duration") or extract_header_bullet(parsed["header"], "Длительность") or "не указана"
    source = ctx.get("source") or extract_header_bullet(parsed["header"], "Источник") or ""
    attr_method = extract_header_bullet(parsed["header"], "Говорящие") or extract_header_bullet(parsed["header"], "Атрибуция") or ""
    name_src = ctx.get("name_source") or ""
    who_remote = None
    for src_name, dst in mapping.items():
        if dst and not is_generic_speaker(dst) and dst not in ("Владимир",):
            who_remote = dst
            break
    attr_parts = []
    if attr_method:
        attr_parts.append(attr_method.rstrip("."))
    if who_remote and name_src:
        attr_parts.append(f"удалённый говорящий «{who_remote}» — {name_src}")
    elif who_remote:
        attr_parts.append(f"удалённый говорящий «{who_remote}»")
    else:
        attr_parts.append("имя удалённого не установлено, оставлен нейтральный «Собеседник»")
    if any(is_zoom_room_name(k) for k in renamed):
        attr_parts.append("Zoom-титул «Claude Monet» — имя комнаты, не человек")
    attribution = "; ".join(attr_parts) + "."
    error_bits = []
    if n_hallu_drop:
        error_bits.append(f"снято {n_hallu_drop} строк-галлюцинаций ASR (субтитры/«Продолжение следует»)")
    if n_loop:
        error_bits.append(f"схлопнуто {n_loop} витков петли ASR")
    if any(is_zoom_room_name(k) for k in renamed):
        error_bits.append("метка «Claude Monet» заменена")
    if ctx.get("known_errors"):
        error_bits.append(ctx["known_errors"])
    if not error_bits:
        error_bits.append("механический мусор ASR в этом файле не найден; термины и оговорки ASR в репликах не правились")
    errors = "; ".join(error_bits) + "."
    extra = []
    if ctx.get("sidecar_name"):
        extra.append(f"Оригинал до нормализации: `{ctx['sidecar_name']}`")
    # Zoom-титул в строке сохранности — не в slug папки и не в пути источника.
    # Применять map всегда: студийная копия могла уже переименовать **шапки**,
    # а строка сохранности всё ещё держит старое имя.
    health = parsed.get("health") or ""
    if health:
        health_map = dict(mapping)
        health_map.update(renamed)
        new_health = health
        for old, new in health_map.items():
            if old and new and old != new:
                new_health = new_health.replace(old, new)
        if new_health != health:
            parsed = dict(parsed)
            parsed["health"] = new_health
            actions.append("header_health_names")
    header = build_header(
        parsed,
        date=date,
        duration=duration,
        source=source,
        attribution=attribution,
        errors=errors,
        extra_notes=extra,
    )
    actions.append("header")
    body = render_body(kept)
    new_text = header + "\n---\n\n" + body
    if not new_text.endswith("\n"):
        new_text += "\n"
    report = {
        "actions": sorted(set(actions)),
        "renames": renamed,
        "hallucinations_dropped": n_hallu_drop,
        "loop_dropped": n_loop,
        "n_lines_before": len(parsed["utterances"]),
        "n_lines_after": len(kept),
        "changed": new_text != text,
    }
    return new_text, report


RAZBOR_CASES = [
    (re.compile(r"Клодом Моне", re.I), "{ins}"),
    (re.compile(r"Клоду Моне", re.I), "{dat}"),
    (re.compile(r"Клода Моне", re.I), "{gen}"),
    (re.compile(r"Клод Моне", re.I), "{nom}"),
    (re.compile(r"Claude Monet", re.I), "{nom}"),
]


def inflect_ru_name(name: str) -> dict:
    """Грубые падежи для двух известных замен; иначе везде номинатив."""
    table = PERSONALIZATION.get("name_inflections", {})
    if name in table:
        return table[name]
    return {"nom": name, "gen": name, "dat": name, "ins": name}


def normalize_razbor(text: str, target_name: str) -> tuple[str, dict]:
    """Zoom-титул комнаты не выдавать за человека. Договорённости не переписывать."""
    if not text:
        return text, {"changed": False, "replacements": 0}
    if not target_name:
        target_name = "Собеседник"
    forms = inflect_ru_name(target_name)
    new = text
    n = 0
    for rx, tmpl in RAZBOR_CASES:
        repl = tmpl.format(**forms)
        new, k = rx.subn(repl, new)
        n += k
    changed = new != text
    return new, {"changed": changed, "replacements": n, "target": target_name}


def iter_session_dirs(meetings: Path) -> list[Path]:
    return sorted(
        p for p in meetings.iterdir()
        if p.is_dir() and FOLDER_DATE_RE.match(p.name)
    )


def inventory_meetings(meetings: Path) -> dict:
    sessions = []
    skipped_wrong = []
    skipped_v3 = []
    for s in iter_session_dirs(meetings):
        inst = [p.relative_to(s).as_posix() for p in s.rglob("*.transcript.md") if is_instrument_transcript(p)]
        wrong = [p.relative_to(s).as_posix() for p in s.rglob("*") if p.is_file() and "WRONG" in p.name]
        v3 = []
        v3dir = s / "_v3turbo"
        if v3dir.exists():
            v3 = [p.relative_to(s).as_posix() for p in v3dir.rglob("*") if p.is_file()]
        if wrong:
            skipped_wrong.append({"folder": s.name, "files": wrong})
        if v3:
            skipped_v3.append({"folder": s.name, "files": v3})
        title = ""
        meta_path = s / "session.json"
        if meta_path.exists():
            try:
                meta = json.loads(meta_path.read_text(encoding="utf-8"))
                title = meta.get("title") or meta.get("calendar_title") or ""
            except Exception:
                title = ""
        razbor = [p.name for p in s.glob("*РАЗБОР.md") if is_instrument_razbor(p)]
        sessions.append({
            "folder": s.name,
            "date": session_date_from_path(s.name),
            "title": title,
            "transcripts": inst,
            "razbor": razbor,
            "has_transcript": bool(inst),
            "has_session_json": meta_path.exists(),
            "skipped_wrong": wrong,
            "skipped_v3turbo": v3,
        })
    with_tr = [s for s in sessions if s["has_transcript"]]
    without = [s["folder"] for s in sessions if not s["has_transcript"]]
    return {
        "meetings": str(meetings),
        "session_count": len(sessions),
        "with_transcript": len(with_tr),
        "without_transcript": without,
        "without_transcript_count": len(without),
        "skipped_wrong": skipped_wrong,
        "skipped_v3turbo": skipped_v3,
        "sessions": sessions,
    }


def _sidecar_path(path: Path) -> Path:
    return path.with_name(path.name + SIDECAR_SUFFIX)


def write_with_sidecar(path: Path, original: str, new: str) -> bool:
    """Записать new, сохранив original рядом. Не затирать существующий sidecar."""
    if new == original:
        return False
    side = _sidecar_path(path)
    if not side.exists():
        side.write_text(original, encoding="utf-8")
    path.write_text(new, encoding="utf-8")
    return True


def session_context(folder: Path, attribution: dict) -> dict:
    title = ""
    meta_path = folder / "session.json"
    if meta_path.exists():
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
            title = meta.get("title") or meta.get("calendar_title") or ""
        except Exception:
            title = ""
    resolved = resolve_speakers(folder.name, title, attribution)
    date = session_date_from_path(folder.name) or ""
    return {
        "folder": folder.name,
        "date": date,
        "title": title,
        "map": resolved["map"],
        "name_source": resolved["source"],
    }


def normalize_session(folder: Path, attribution: dict) -> list[dict]:
    ctx_base = session_context(folder, attribution)
    changelog = []
    target_remote = None
    for dst in ctx_base["map"].values():
        if dst and not is_generic_speaker(dst) and dst != "Владимир":
            target_remote = dst
            break
    if not target_remote:
        # даже без имени Zoom-титул уходит в Собеседник
        target_remote = "Собеседник"

    for tr in sorted(folder.rglob("*.transcript.md")):
        if not is_instrument_transcript(tr):
            continue
        original = tr.read_text(encoding="utf-8", errors="replace")
        parsed = parse_transcript(original)
        duration = extract_header_bullet(parsed["header"], "Длительность") or ""
        source = extract_header_bullet(parsed["header"], "Источник") or f"`{folder}`"
        ctx = dict(ctx_base)
        ctx["duration"] = duration
        ctx["source"] = source
        ctx["sidecar_name"] = tr.name + SIDECAR_SUFFIX
        new, report = normalize_transcript(original, ctx)
        wrote = write_with_sidecar(tr, original, new)
        changelog.append({
            "path": str(tr),
            "kind": "transcript",
            "wrote": wrote,
            **report,
        })

    for rz in sorted(folder.rglob("*РАЗБОР.md")):
        if not is_instrument_razbor(rz):
            continue
        original = rz.read_text(encoding="utf-8", errors="replace")
        new, report = normalize_razbor(original, target_remote)
        wrote = write_with_sidecar(rz, original, new) if report["changed"] else False
        changelog.append({
            "path": str(rz),
            "kind": "razbor",
            "wrote": wrote,
            "target": target_remote,
            **report,
        })
    return changelog


def normalize_meetings(meetings: Path, attribution: dict) -> list[dict]:
    log = []
    for folder in iter_session_dirs(meetings):
        log.extend(normalize_session(folder, attribution))
    return log


def studio_pairs(studio: Path, meetings: Path) -> list[dict]:
    """Копии инструмента в studio/calls, связанные путём к папке сессии."""
    pairs = []
    rx = re.compile(re.escape(str(meetings.resolve())) + r"/([^/`\s]+)")
    for p in sorted(studio.glob("*.transcript.md")):
        text = p.read_text(encoding="utf-8", errors="replace")
        m = rx.search(text)
        if not m:
            continue
        folder = meetings / m.group(1)
        if folder.is_dir():
            pairs.append({"studio": p, "folder": folder, "folder_name": m.group(1)})
    return pairs


def normalize_studio(studio: Path, meetings: Path, attribution: dict) -> list[dict]:
    log = []
    for pair in studio_pairs(studio, meetings):
        ctx = session_context(pair["folder"], attribution)
        original = pair["studio"].read_text(encoding="utf-8", errors="replace")
        new = original
        renamed = {}
        for old, dst in (ctx.get("map") or {}).items():
            if old and dst and old != dst:
                pattern = re.compile(r"\*\*" + re.escape(old) + r"\*\*")
                new, n = pattern.subn(f"**{dst}**", new)
                if n:
                    renamed[old] = dst
                # Zoom-титул в шапке студии: не утверждать, что это человек
                if is_zoom_room_name(old):
                    new = new.replace(f"«{old}» = ", f"«{old}» (титул комнаты) = ")
        # полный проход нормализатора только по встроенному блоку инструмента
        parts = HEADER_SPLIT_RE.split(new, maxsplit=1)
        if len(parts) == 2 and "# Расшифровка:" in new:
            # нормализуем файл целиком тем же движком, но преамбулу студии оставляем
            preamble_end = new.find("# Расшифровка:")
            if preamble_end >= 0:
                preamble = new[:preamble_end]
                instrument = new[preamble_end:]
                parsed = parse_transcript(instrument)
                duration = extract_header_bullet(parsed["header"], "Длительность") or ""
                source = extract_header_bullet(parsed["header"], "Источник") or ""
                nctx = dict(ctx)
                nctx["duration"] = duration
                nctx["source"] = source
                nctx["sidecar_name"] = pair["studio"].name + SIDECAR_SUFFIX
                normed, report = normalize_transcript(instrument, nctx)
                new = preamble + normed
            else:
                report = {"actions": ["rename"] if renamed else []}
        else:
            report = {"actions": ["rename"] if renamed else []}
        wrote = write_with_sidecar(pair["studio"], original, new)
        log.append({
            "path": str(pair["studio"]),
            "kind": "studio",
            "folder": pair["folder_name"],
            "wrote": wrote,
            "renames": renamed,
            **{k: v for k, v in report.items() if k != "renames"},
        })
    return log


def dump_json(obj, path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def cmd_inventory(args) -> int:
    data = inventory_meetings(Path(args.meetings))
    dump_json(data, Path(args.out))
    print(f"sessions={data['session_count']} with_transcript={data['with_transcript']} without={data['without_transcript_count']}")
    return 0


def cmd_score(args) -> int:
    root = Path(args.root)
    files = discover_transcripts(root)
    data = score_corpus(files, era_cut=args.era_cut)
    dump_json(data, Path(args.out))
    print(
        f"files={data['n_files']} full_header={data['share_full_header']:.4f} "
        f"generic={data['share_generic_labels']:.4f} junk={data['share_junk_lines']:.4f} "
        f"unmerged={data['share_files_unmerged']:.4f}"
    )
    return 0


def cmd_normalize(args) -> int:
    meetings = Path(args.meetings)
    attr = load_attribution(Path(args.attribution) if args.attribution else None)
    log = normalize_meetings(meetings, attr)
    if args.studio:
        log.extend(normalize_studio(Path(args.studio), meetings, attr))
    if args.changelog:
        dump_json(log, Path(args.changelog))
    n_wrote = sum(1 for x in log if x.get("wrote"))
    print(f"changed={n_wrote} scanned={len(log)}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="quality.py")
    sub = p.add_subparsers(dest="cmd", required=True)

    inv = sub.add_parser("inventory")
    inv.add_argument("--meetings", required=True)
    inv.add_argument("--out", required=True)
    inv.set_defaults(func=cmd_inventory)

    sc = sub.add_parser("score")
    sc.add_argument("--root", required=True)
    sc.add_argument("--out", required=True)
    sc.add_argument("--era-cut", default=FIX_DATE)
    sc.set_defaults(func=cmd_score)

    nm = sub.add_parser("normalize")
    nm.add_argument("--meetings", required=True)
    nm.add_argument("--attribution", default="")
    nm.add_argument("--studio", default="")
    nm.add_argument("--changelog", default="")
    nm.set_defaults(func=cmd_normalize)
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
