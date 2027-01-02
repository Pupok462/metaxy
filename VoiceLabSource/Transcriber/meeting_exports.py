"""Readable, current meeting artifacts alongside immutable audio and raw ASR."""
import hashlib
import json
import os
from pathlib import Path
import uuid

from meeting_context import read_context
import utterances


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


def _archive_call_summary(materials):
    """Preserve only the previous, hash-verified generated summary as history."""
    index = materials / ".exports.json"
    old = materials / "Итоги и речь.md"
    if index.is_symlink() or old.is_symlink() or not index.is_file() or not old.is_file():
        return
    try:
        previous = json.loads(index.read_bytes())
        files = previous.get("files") if isinstance(previous, dict) else None
        if not isinstance(files, dict):
            return
        data = old.read_bytes()
        digest = _sha(data)
        if files.get(old.name) != digest:
            return
    except (ValueError, OSError):
        return
    archive = materials / "Архив"
    if archive.is_symlink():
        return
    archive.mkdir(exist_ok=True, mode=0o700)
    target = archive / ("Итоги и речь-" + digest + ".md")
    if target.is_symlink():
        return
    if target.exists():
        if target.read_bytes() != data:
            return
    else:
        _write(target, data)
    if not old.is_symlink() and old.read_bytes() == data:
        old.unlink()


def publish(session, results, *, captions_only=False, call=False):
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
    reconciled = None if call else verified("reconcile", "reconcile.json")
    clean = None if call else verified("clean", "clean.json")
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
    uncertain = (unresolved | {identifier for identifier, value in attribution.items()
                              if value.get("method") == "ambiguous"}) & {s["id"] for s in source["segments"]}
    lines = ["# Транскрипт", "", ("Текст отредактирован LLM. Исходное распознавание сохранено отдельно." if clean else
             "Основной транскрипт.")]
    if reconciled and reconciled["llm"]["status"] == "complete":
        lines.append(f'Спорные места сверены LLM по тексту: правок {len(reconciled["edits"])}, не решено {len(unresolved)}.')
    elif by_id.get("reconcile") is not None and by_id["reconcile"].status == "error":
        lines.append("Сверка спорных мест не завершена.")
    if captions_only:
        lines = ["# Транскрипт", "", "Исходное распознавание для субтитров. Таймкоды отсчитываются от начала файла."]
    if uncertain:
        lines.append("«(?)» — фрагмент требует проверки по аудио.")
    lines.append("")
    quality = transcript.get("quality", {})
    if quality.get("speaker_scope") == "capture_tracks":
        lines.append("Разделение по дорожкам: «Я» и входящий звук. На входе могут говорить несколько людей.")
    lines.extend([*["- " + issue for issue in quality.get("issues", [])], ""])
    lines.extend(["Время округлено до секунд. Пересечения речи сохранены.", ""])
    # Rebuild from the selected verified text, never reuse raw turns after LLM edits.
    turns = utterances.group_turns(source["segments"], separate_ids=uncertain)
    for turn in turns:
        lines.extend([utterances.format_turn(turn, names,
                      uncertain=bool(uncertain.intersection(turn["segment_ids"]))), ""])
    context, context_revision = read_context(root, transcript["session_id"])
    learning = verified("learning", "learning.json") if call else None
    if learning is not None:
        status = json.loads((by_id["learning"].run_dir / "status.json").read_bytes())
        if status.get("meeting_context_sha256") != context_revision:
            learning = None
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
        received = group[0].get("received_at_ms")
        receipt = f' · получено через {received / 1000:.1f} с' if isinstance(received, (int, float)) else ''
        translations.append(f'{direction}' + receipt + (f' · {ids}' if ids else '') + f': {text}')
    if not groups and not tracks:
        translations.append("Переводы для этой записи не создавались.")
    materials = root / "Материалы"
    if materials.is_symlink():
        raise ValueError("linked materials directory")
    materials.mkdir(exist_ok=True, mode=0o700)
    files = {"Транскрипт.md": "\n".join(lines) + "\n",
             "Итоги и речь.md": (review["markdown"] if review else "# Итоги и речь\n\nРазбор текущего транскрипта не завершён. Повтори обработку в настройках приложения.") + "\n",
             "Переводы.md": "\n".join(translations) + "\n"}
    learning_status = "unavailable"
    if call:
        translated = any(row["kind"] == "translation" and row["text"].strip() for row in context["live_text"])
        if not translated:
            learning_status = "no_translations"
            note = "Сохранённого текста переводов нет. Учебный разбор пропущен; LLM не запускалась."
        elif os.environ.get("METAXY_CALL_LEARNING", "1") == "0":
            learning_status = "disabled"
            note = "Учебный разбор пропущен: нет разрешения на выбранный внешний обработчик. Транскрипт готов."
        elif learning is not None:
            learning_status = "complete"
            note = learning["markdown"]
        else:
            note = "Учебный разбор пока недоступен. Проверь модель обработки текста и повтори обработку. Транскрипт готов."
        files.pop("Итоги и речь.md")
        files["Разбор переводов.md"] = "# Разбор переводов\n\n" + note + "\n"
    if captions_only:
        files = {"Транскрипт.md": files["Транскрипт.md"]}
    if call:
        try:
            _archive_call_summary(materials)
        except OSError:
            pass  # Archiving history must not block the current transcript.
    hashes = {}
    for name, text in files.items():
        data = text.encode("utf-8")
        _write(materials / name, data)
        hashes[name] = _sha(data)
    _write(materials / ".exports.json", json.dumps({"schema_version": 1, "session_id": transcript["session_id"],
        "transcript_sha256": _sha(raw), "meeting_context_sha256": context_revision,
        "reconcile": reconciled is not None, "clean": clean is not None, "review": review is not None,
        "pipeline": "call-v1" if call else "file-v1", "context_artifacts": context["artifacts"],
        "learning": learning is not None, "learning_status": learning_status, "files": hashes}, ensure_ascii=False, sort_keys=True).encode())
