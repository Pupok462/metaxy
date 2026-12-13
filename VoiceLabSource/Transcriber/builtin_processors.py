"""Mandatory, versioned VoiceLab processors: reconcile, clean and review.

`reconcile` reviews disputed speakers and words; `clean` reads its validated
derived version (or the raw transcript when reconcile is unavailable) and may
change text only; `review` reads `clean`.
"""
from __future__ import annotations

import asyncio
import copy
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import re
import sys

import reconcile
from processor_runner import ProcessorError, ProcessorRunner, ProcessorSpec

ROOT = Path(__file__).resolve().parent
BUILTINS = ("reconcile", "clean", "review")


def reconcile_enabled(environment=os.environ):
    """Owner setting from the app; the LLM pass is on unless explicitly disabled."""
    return environment.get("METAXY_RECONCILE", "1") != "0"


def validate_clean(value, transcript):
    """The model owns text only; attribution and timing come from its input version."""
    if not isinstance(value, dict) or set(value) != {"segments"} or not isinstance(value["segments"], list):
        raise ValueError("clean requires segments")
    originals = transcript["segments"]
    if any(not isinstance(s, dict) or not isinstance(s.get("id"), str) for s in originals):
        raise ValueError("invalid source segments")
    source_ids = [s["id"] for s in originals]
    if len(set(source_ids)) != len(source_ids) or len(value["segments"]) != len(originals):
        raise ValueError("segment coverage changed")
    texts = {}
    for item in value["segments"]:
        if not isinstance(item, dict) or set(item) != {"id", "text"}:
            raise ValueError("model may change text only")
        identifier, text = item["id"], item["text"]
        if not isinstance(identifier, str) or identifier not in source_ids or identifier in texts or not isinstance(text, str):
            raise ValueError("invalid or duplicate segment")
        if not text.strip():
            raise ValueError("empty replacement would remove a segment")
        texts[identifier] = text
    segments = copy.deepcopy(originals)
    for segment in segments:
        segment["text"] = texts[segment["id"]]
    return {"schema_version": 1, "session_id": transcript["session_id"],
            "segments": segments, "speakers": copy.deepcopy(transcript.get("speakers", []))}


def validate_review(value, transcript):
    if not isinstance(value, dict) or set(value) != {"markdown"} or not isinstance(value["markdown"], str) or not value["markdown"].strip():
        raise ValueError("review requires nonempty markdown")
    # Some local models express Markdown line breaks as HTML. Normalize these
    # before checking section content and publishing the Markdown artifact.
    markdown = re.sub(r"<br\s*/?>", "\n", value["markdown"], flags=re.IGNORECASE)
    if not re.sub(r"(?m)^\s*#{1,6}\s+.*$", "", markdown).strip():
        raise ValueError("review requires content beyond section headings")
    return {"schema_version": 1, "session_id": transcript["session_id"], "markdown": markdown}


def clean_schema(transcript):
    ids = [segment["id"] for segment in transcript["segments"]]
    return {"type": "object", "properties": {"segments": {
        "type": "array", "minItems": len(ids), "maxItems": len(ids),
        "items": {"type": "object", "properties": {
            "id": {"type": "string", **({"enum": ids} if ids else {})}, "text": {"type": "string", "minLength": 1}},
            "required": ["id", "text"], "additionalProperties": False}}},
        "required": ["segments"], "additionalProperties": False}


def build_runner(config_path=None, *, dictionary="", review_prompt="", credentials=None, progress=None, reconcile_llm=None):
    specs = []
    reconcile_llm = reconcile_enabled() if reconcile_llm is None else reconcile_llm
    for name in BUILTINS:
        spec = ProcessorSpec.load(ROOT / "processors" / name / "processor.json")
        context = {"dictionary": dictionary, "structured_contract_version": 2}
        if name == "review":
            context.update(review_prompt=review_prompt, review_prompt_source="transcribe.note_prompt",
                           review_output_format="validated_json_markdown")
        if name == "reconcile":
            # The setting and the decision contract are part of the job identity.
            context.update(llm=reconcile_llm, contract=reconcile.VERSION,
                           code_sha256=hashlib.sha256(Path(reconcile.__file__).read_bytes()).hexdigest())
        encoded = json.dumps(context, ensure_ascii=False, sort_keys=True)
        prompt = spec.prompt_text + "\n\nTRUSTED_PROCESSOR_CONTEXT:\n" + encoded
        revision = hashlib.sha256(encoded.encode()).hexdigest()
        fingerprint = dict(spec.fingerprint, prompt_sha256=hashlib.sha256(prompt.encode()).hexdigest(),
                           context_sha256=revision, context_source="local_dictionary_and_legacy_review_prompt")
        specs.append(replace(spec, prompt_text=prompt, fingerprint=fingerprint,
                             prompt_version=spec.prompt_version + "+" + revision[:16]))
    options = dict(credentials=credentials, progress=progress,
                   validators={"reconcile": reconcile.validate_output, "clean": validate_clean, "review": validate_review},
                   handlers={"reconcile": reconcile.handler(reconcile_llm)},
                   # Ollama's schema grammar can flatten escaped Markdown
                   # newlines. JSON mode preserves them; validate_review still
                   # enforces the complete output contract before publishing.
                   schemas={"clean": clean_schema})
    if config_path:
        return ProcessorRunner.from_config(config_path, additional_specs=specs, **options)
    return ProcessorRunner(specs, {}, **options)


async def run_chain(session, *, config_path=None, dictionary="", review_prompt="", emit=lambda value: None,
                    session_id, run_id, file_aligner=None):
    """One global progress terminal, after every automatic processor completes."""
    completed = set()
    runner = build_runner(config_path, dictionary=dictionary, review_prompt=review_prompt)
    total = sum(spec.trigger == "auto" for spec in runner.specs.values())
    def progress(event):
        if event["status"] == "complete":
            completed.add(event["processor_id"])
        # Even the last child reports running: only the final aggregate owns 1.
        fraction = min(.99, .6 + .4 * len(completed) / total)
        emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
              "stage": "processor:" + event["processor_id"], "progress": fraction,
              "status": "running", "processor_status": event["status"]})
    runner.progress = progress
    probes = await runner.probe([name for name in runner.order if runner.specs[name].trigger == "auto"])
    emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
          "stage": "backend-probe", "progress": .6, "status": "running", "backends": probes})
    results = await runner.run_auto(session)
    successful = all(result.status == "complete" for result in results)
    from meeting_exports import publish
    publish(session, results)
    # Dropped files: translation, subtitles and dubbing over the finished transcript.
    import file_modes
    def file_progress(stage, fraction):
        emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id, "stage": stage,
              "progress": min(.99, .9 + .09 * fraction), "status": "running"})
    file_job = (Path(session) / "file-job.json").is_file()
    try:
        if file_job and not any(result.processor_id == "clean" and result.status == "complete" for result in results):
            raise file_modes.FileModeError("Обработка текста не завершена. Проверь подключение для обработки текста и повтори.")
        # Own thread: file_modes drives its own event loop for the translation backend.
        produced = await asyncio.to_thread(file_modes.run, session, processor_config=config_path, emit=file_progress,
                                          aligner=file_aligner)
    except Exception as exc:  # the transcript and its materials stay published
        detail = str(exc) if isinstance(exc, file_modes.FileModeError) else "Обработка файла не выполнена (" + type(exc).__name__ + ")."
        print("Metaxy file modes failed: " + detail, file=sys.stderr, flush=True)
        emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
              "stage": "file-failed", "progress": .99, "status": "error", "detail": detail})
        from processor_runner import RunResult
        return list(results) + [RunResult("file-modes", run_id, "error", Path(session), {}, error={"detail": detail})]
    if file_job or produced:
        # Every file includes a verified cleaned transcript. An optional review
        # does not block the file, including a transcript-only job.
        emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
              "stage": "file-complete", "progress": .99, "status": "running"})
    emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
          "stage": "complete" if successful else "processors-failed",
          "progress": 1 if successful else min(.99, .6 + .4 * len(completed) / total),
          "status": "complete" if successful else "error"})
    return results
