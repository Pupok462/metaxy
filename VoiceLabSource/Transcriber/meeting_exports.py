"""Readable, current meeting artifacts alongside immutable audio and raw ASR."""
import hashlib
import json
import os
from pathlib import Path
import uuid

from meeting_context import read_context


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _write(path, data):
    if path.is_symlink():
        raise ValueError("linked material output")
    temp = path.with_name("." + path.name + "." + uuid.uuid4().hex)
    try:
        with open(temp, "xb") as stream:
            os.chmod(temp, 0o600)
            stream.write(data)
        os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)


def _translation_groups(rows):
    """Join adjacent deltas without inventing utterance or audio boundaries."""
    group = []
    for row in rows:
        if group and (row["kind"] != "translation" or
                      (row.get("direction"), row.get("flow")) !=
                      (group[0].get("direction"), group[0].get("flow"))):
            yield group
            group = []
        if row["kind"] == "translation":
            group.append(row)
    if group:
        yield group


def publish(session, results):
    root = Path(session)
    raw = (root / "transcript.json").read_bytes()
    transcript = json.loads(raw)
    by_id = {r.processor_id: r for r in results}
    def verified(name, filename):
        result = by_id.get(name)
        if result is None or result.status != "complete":
            return None
        path = result.outputs[filename]
        if path.is_symlink():
            raise ValueError("linked processor output")
        data = path.read_bytes()
        status = json.loads((result.run_dir / "status.json").read_bytes())
        if (status.get("status") != "complete" or status.get("transcript_version") != _sha(raw)
                or status.get("output_sha256", {}).get(filename) != _sha(data)):
            raise ValueError("unverified processor output")
        value = json.loads(data)
        if value.get("session_id") != transcript["session_id"]:
            raise ValueError("foreign processor output")
        return value
    reconciled = verified("reconcile", "reconcile.json")
    clean = verified("clean", "clean.json")
    if clean is not None:
        # clean must be derived from the version published beside it.
        base = json.loads((by_id["clean"].run_dir / "status.json").read_bytes()).get("base") or {}
        expected = _sha(by_id["reconcile"].outputs["reconcile.json"].read_bytes()) if reconciled else None
        if base.get("sha256") != expected:
            clean = None
    review = verified("review", "review.json") if clean is not None else None
    source = clean or reconciled or transcript
    names = {s["id"]: s.get("name") or s.get("label") or s["id"] for s in source.get("speakers", [])}
    attribution = {s["id"]: s.get("speaker_attribution", {}) for s in (reconciled or transcript)["segments"]}
    unresolved = set(reconciled.get("unresolved", [])) if reconciled else {
        s["id"] for s in transcript["segments"] if s.get("speaker_attribution", {}).get("method") == "ambiguous"}
    if reconciled and reconciled["llm"]["status"] == "complete":
        note = f'Спорные места сверены LLM по тексту: правок {len(reconciled["edits"])}, не решено {len(unresolved)}.'
    elif reconciled:
        note = {"not_needed": "Спорных мест для сверки нет.",
                "disabled": "Сверка спорных мест LLM выключена в настройках."}.get(reconciled["llm"]["status"], "")
    else:
        note = "Сверка спорных мест не завершена; показано исходное распознавание."
    lines = ["# Транскрипт", "", ("Очищен LLM; время и говорящие — из версии после сверки." if clean else
             "Черновое распознавание. LLM-очистка ещё не завершена."), note,
             "«(?)» — говорящий не определён однозначно; кандидаты и основания — в processors/.", ""]
    for segment in source["segments"]:
        ms = segment["start_ms"]
        stamp = f"{int(ms // 3600000):02}:{int(ms // 60000) % 60:02}:{ms / 1000 % 60:06.3f}"
        method = attribution.get(segment["id"], segment.get("speaker_attribution", {})).get("method")
        doubt = " (?)" if segment["id"] in unresolved or method == "ambiguous" else ""
        lines.append(f'[{stamp}] **{names.get(segment["speaker_id"], segment["speaker_id"])}{doubt}** · `{segment["id"]}`: {segment["text"]}')
    context, context_revision = read_context(root, transcript["session_id"])
    translations = ["# Переводы", "", "Текст приложения в порядке получения. Последовательные фрагменты одного потока объединены; точная привязка к аудио и фразам не установлена.", ""]
    tracks = [t for t in context.get("tracks", []) if t.get("role") in ("self_translation", "peer_translation")]
    for track in tracks:
        translations.append(f'- Аудио: [{track["file"]}](../{track["file"]})')
    translations.append("")
    groups = list(_translation_groups(context["live_text"]))
    for group in groups:
        direction = {"outgoing": "Моя речь", "incoming": "Собеседник"}.get(group[0].get("direction"), "Направление не указано")
        ids = ", ".join(f'`{row["id"]}`' for row in group if row.get("id"))
        text = "".join(row["text"] for row in group)
        translations.append(f'{direction}' + (f' · {ids}' if ids else '') + f': {text}')
    if not groups and not tracks:
        translations.append("Переводы для этой записи не создавались.")
    materials = root / "Материалы"
    if materials.is_symlink():
        raise ValueError("linked materials directory")
    materials.mkdir(exist_ok=True, mode=0o700)
    files = {"Транскрипт.md": "\n".join(lines) + "\n",
             "Итоги и речь.md": (review["markdown"] if review else "# Итоги и речь\n\nРазбор текущего транскрипта не завершён. Повтори обработку в настройках приложения.") + "\n",
             "Переводы.md": "\n".join(translations) + "\n"}
    hashes = {}
    for name, text in files.items():
        data = text.encode("utf-8")
        _write(materials / name, data)
        hashes[name] = _sha(data)
    _write(materials / ".exports.json", json.dumps({"schema_version": 1, "session_id": transcript["session_id"],
        "transcript_sha256": _sha(raw), "meeting_context_sha256": context_revision,
        "reconcile": reconciled is not None, "clean": clean is not None, "review": review is not None, "files": hashes}, ensure_ascii=False, sort_keys=True).encode())
