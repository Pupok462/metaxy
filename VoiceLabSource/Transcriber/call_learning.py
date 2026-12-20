"""Optional language practice from actual translator use; never edits call ASR."""
import json
import os
from pathlib import Path

from builtin_processors import validate_review
from meeting_context import read_context
from meeting_exports import publish
from llm_backends import BackendClient
from processor_runner import ProcessorError, ProcessorRunner, ProcessorSpec, RunResult


def has_translations(context):
    return any(row["kind"] == "translation" and row["text"].strip() for row in context["live_text"])


async def learning_handler(*, spec, envelope, backend, backend_error, credentials):
    if backend_error is not None:
        raise backend_error
    if backend is None:
        raise ProcessorError("backend_not_configured")
    # Learning needs the translator's saved text, not the entire call transcript.
    # The runner still binds the result to the raw ASR and context revisions.
    payload = {"session_id": envelope["session_id"], "meeting_context": envelope["meeting_context"]}
    response = await BackendClient(backend, credentials).generate(
        spec.prompt_text + "\n\nINPUT_JSON:\n" + json.dumps(payload, ensure_ascii=False, sort_keys=True),
        json_output=True, validate=lambda text: validate_review(json.loads(text), envelope["transcript"]))
    return {"learning.json": response.text}, response.attempts, {}


async def run(session, *, config_path=None, emit=lambda event: None, session_id, run_id):
    results = []
    try:
        context, _ = read_context(session, session_id)
        if has_translations(context) and os.environ.get("METAXY_CALL_LEARNING", "1") != "0":
            spec = ProcessorSpec.load(Path(__file__).parent / "processors/learning/processor.json")
            options = {"validators": {"learning": validate_review}, "handlers": {"learning": learning_handler}}
            runner = (ProcessorRunner.from_config(config_path, additional_specs=[spec],
                       include_configured_processors=False, **options) if config_path else
                      ProcessorRunner([spec], {}, **options))
            runner.progress = lambda event: emit({"event": "voicelab_progress", "session_id": session_id,
                "run_id": run_id, "stage": "processor:learning", "progress": .8, "status": "running",
                "processor_status": event["status"]})
            results = await runner.run_auto(session)
        publish(session, results, call=True)
    except Exception as exc:
        # Optional context/model/export failures cannot turn usable original ASR
        # into a failed call. Never echo provider output or private input.
        results = list(results) + [RunResult("learning", run_id, "error", Path(session), {},
                                            error={"code": type(exc).__name__})]
    emit({"event": "voicelab_progress", "session_id": session_id, "run_id": run_id,
          "stage": "complete", "progress": 1, "status": "complete"})
    return results
