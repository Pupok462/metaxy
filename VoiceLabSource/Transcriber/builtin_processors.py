"""Optional, versioned VoiceLab processors: reconcile, clean and review.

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
                    session_id, run_id, file_aligner=None, call=False):
    """One global progress terminal, after every automatic processor completes."""
    if call:
        from call_learning import run
        return await run(session, config_path=config_path, emit=emit, session_id=session_id, run_id=run_id)
    import file_modes
    from meeting_exports import publish
    file_job = (Path(session) / "file-job.json").is_file()
    processor_share = .05 if file_job else .4
    results = []
    current = .6
    try:
        job = file_modes.read_job(session)
        if file_job and job is None:
            raise file_modes.FileModeError("Задание обработки файла повреждено.")
        # Subtitles use ASR timestamps directly. Never send a two-hour transcript
        # to a meeting model, or probe it for a source-only subtitle job.
        captions_only = bool(job and "subtitles" in job["modes"] and "dub" not in job["modes"])
        if not captions_only:
            results = await run_meeting(session, config_path, dictionary, review_prompt, session_id, run_id,
                                        emit, processor_share)
            current += processor_share * sum(r.status == "complete" for r in results) / max(1, len(results))
        publish(session, results, captions_only=captions_only)
        if job and not job["modes"] and not any(r.processor_id == "clean" and r.status == "complete" for r in results):
            raise file_modes.FileModeError("Обработка текста не завершена. Проверь подключение для обработки текста и повтори.")

        ranges = {"file:cues": (.65, .65), "file:translate": (.65, .85),
                  "file:subtitles": (.85, .90), "file:dub": (.90, .99)}
        if job:
            modes = job["modes"]
            translates = "translate" in modes or "dub" in modes or (
                "subtitles" in modes and job["subtitles"]["language"] != "source")
            begin = .60 if captions_only else .65
            end = .82 if "dub" in modes or "subtitles" in modes else .99
            ranges["file:cues"] = (begin, begin)
            ranges["file:translate"] = (begin, end)
            ranges["file:subtitles"] = (end if translates else begin, .84 if "dub" in modes else .99)
            ranges["file:dub"] = (.84 if "subtitles" in modes else end, .99)
        def file_progress(stage, fraction):
            nonlocal current
            start, end = ranges[stage]
            current = max(current, start + (end - start) * fraction)
            emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id, "stage": stage,
                  "progress": current, "stage_fraction": fraction, "status": "running"})
        # Own thread: file_modes drives its own event loop for the translation backend.
        produced = await asyncio.to_thread(file_modes.run, session, processor_config=config_path, emit=file_progress,
                                          aligner=file_aligner)
    except Exception as exc:
        if not file_job and not isinstance(exc, file_modes.FileModeError):
            emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
                  "stage": "complete", "progress": 1, "status": "complete",
                  "detail": "Транскрипт готов; дополнительные материалы не созданы: " + type(exc).__name__})
            from processor_runner import RunResult
            return list(results) + [RunResult("postprocessing", run_id, "error", Path(session), {},
                                             error={"detail": type(exc).__name__})]
        detail = str(exc) if isinstance(exc, file_modes.FileModeError) else "Обработка файла не выполнена (" + type(exc).__name__ + ")."
        print("Metaxy file modes failed: " + detail, file=sys.stderr, flush=True)
        emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
              "stage": "file-failed", "progress": current, "status": "error", "detail": detail})
        from processor_runner import RunResult
        return list(results) + [RunResult("file-modes", run_id, "error", Path(session), {}, error={"detail": detail})]
    successful = not file_job or all(r.status == "complete" for r in results)
    if file_job or produced:
        # The requested file outputs are independent of optional review.
        emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
              "stage": "file-complete", "progress": .99, "status": "running"})
    emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
          "stage": "complete" if successful else "processors-failed",
          "progress": 1 if successful else .99 if file_job else min(.99, current),
          "status": "complete" if successful else "error"})
    return results


async def run_meeting(session, config_path, dictionary, review_prompt, session_id, run_id, emit, processor_share):
    completed = set()
    runner = build_runner(config_path, dictionary=dictionary, review_prompt=review_prompt)
    total = sum(spec.trigger == "auto" for spec in runner.specs.values())
    def progress(event):
        if event["status"] == "complete":
            completed.add(event["processor_id"])
        # Even the last child reports running: only the final aggregate owns 1.
        fraction = min(.99, .6 + processor_share * len(completed) / total)
        emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
              "stage": "processor:" + event["processor_id"], "progress": fraction,
              "status": "running", "processor_status": event["status"]})
    runner.progress = progress
    probes = await runner.probe([name for name in runner.order if runner.specs[name].trigger == "auto"])
    emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
          "stage": "backend-probe", "progress": .6, "status": "running", "backends": probes})
    return await runner.run_auto(session)
