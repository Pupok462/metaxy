"""Versioned processor.json jobs over an immutable VoiceLab transcript.

Only trusted, owner-configured commands are supported (this is not an OS
sandbox). Commands see a private input copy, never the real transcript path.
"""
from __future__ import annotations

import argparse
import asyncio
from contextlib import contextmanager
from dataclasses import dataclass
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile
from typing import Any, Callable, Mapping

from llm_backends import BackendClient, BackendConfig, BackendError, MAX_OUTPUT_BYTES, _replace, run_command, validate_argv
from meeting_context import read_context


class ProcessorError(Exception):
    def __init__(self, code: str):
        self.code = code
        super().__init__(code.replace("_", " "))


def _json(value: Any) -> bytes:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False).encode("utf-8")


def _digest(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def _identifier(value: Any) -> str:
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,79}", value):
        raise ProcessorError("invalid_identifier")
    return value


def _filename(value: Any) -> str:
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,119}", value) or value in ("status.json", ".", ".."):
        raise ProcessorError("invalid_output_path")
    return value


def _read_json(path: Path) -> Any:
    if path.is_symlink() or not path.is_file() or path.stat().st_size > MAX_OUTPUT_BYTES:
        raise ProcessorError("invalid_file")
    try:
        return json.loads(path.read_bytes())
    except (ValueError, UnicodeError):
        raise ProcessorError("invalid_json") from None


def _read_status(path: Path) -> dict:
    try:
        status = _read_json(path)
    except ProcessorError as exc:
        if exc.code == "invalid_json":
            raise ProcessorError("invalid_status") from None
        raise
    if not isinstance(status, dict) or status.get("schema_version") != 1:
        raise ProcessorError("invalid_status")
    if status.get("status") not in ("running", "complete", "error", "blocked") or not all(
        isinstance(status.get(field), str)
        for field in ("processor_id", "run_id", "session_id", "transcript_version", "processor_config_sha256")
    ):
        raise ProcessorError("invalid_status")
    hashes = status.get("output_sha256")
    if not isinstance(hashes, dict) or any(
        not isinstance(name, str) or not isinstance(value, str) for name, value in hashes.items()
    ):
        raise ProcessorError("invalid_status")
    return status


def _relative(root: Path, value: Any) -> Path:
    if not isinstance(value, str) or not value or Path(value).is_absolute() or ".." in Path(value).parts:
        raise ProcessorError("invalid_config_path")
    path = root / value
    current = root
    for part in Path(value).parts:
        current = current / part
        if current.is_symlink():
            raise ProcessorError("symlink_not_allowed")
    if not path.resolve().is_relative_to(root.resolve()):
        raise ProcessorError("invalid_config_path")
    return path


def _directory(parent: Path, name: str) -> Path:
    result = parent / name
    if result.is_symlink():
        raise ProcessorError("symlink_not_allowed")
    result.mkdir(mode=0o700, exist_ok=True)
    if not result.is_dir():
        raise ProcessorError("invalid_directory")
    return result


def _atomic(path: Path, data: bytes) -> None:
    if path.is_symlink():
        raise ProcessorError("symlink_not_allowed")
    fd, temp = tempfile.mkstemp(prefix=".atomic-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as file:
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


@dataclass(frozen=True)
class OutputSpec:
    file: str
    format: str


@dataclass(frozen=True)
class ProcessorSpec:
    id: str
    name: str
    trigger: str
    after: tuple[str, ...]
    backend: Any
    prompt_text: str | None
    prompt_version: str
    command: tuple[str, ...]
    timeout_seconds: float
    outputs: tuple[OutputSpec, ...]
    fingerprint: dict
    # Optional derived transcript this processor reads instead of the raw one:
    # (processor id, output file). Falls back to raw when that output is not
    # complete; the choice is part of the job id and recorded in status.json.
    base: tuple[str, str] | None = None

    @classmethod
    def load(cls, path: Path) -> "ProcessorSpec":
        data = _read_json(path)
        allowed = {"id", "name", "trigger", "after", "backend", "prompt", "command", "outputs", "timeout_seconds", "version", "base"}
        if not isinstance(data, dict) or set(data) - allowed:
            raise ProcessorError("invalid_processor")
        identifier = _identifier(data.get("id"))
        name, trigger = data.get("name"), data.get("trigger")
        if not isinstance(name, str) or not name.strip() or trigger not in ("auto", "manual"):
            raise ProcessorError("invalid_processor")
        after = data.get("after") or []
        if isinstance(after, str):
            after = [after]
        if not isinstance(after, list) or any(not isinstance(item, str) for item in after) or len(set(after)) != len(after):
            raise ProcessorError("invalid_dependencies")
        dependencies = tuple(_identifier(i) for i in after)
        if ("prompt" in data) == ("command" in data):
            raise ProcessorError("prompt_or_command_required")
        prompt_text, command = None, ()
        version = str(data.get("version", "1"))
        if "prompt" in data:
            prompt = data["prompt"]
            if not isinstance(prompt, dict) or set(prompt) != {"file", "version"} or not isinstance(prompt["version"], str) or not prompt["version"]:
                raise ProcessorError("invalid_prompt")
            prompt_path = _relative(path.parent, prompt["file"])
            if not prompt_path.is_file() or prompt_path.stat().st_size > MAX_OUTPUT_BYTES:
                raise ProcessorError("invalid_prompt")
            prompt_text = prompt_path.read_text(encoding="utf-8")
            version = prompt["version"]
        else:
            command = validate_argv(data["command"])
        timeout = data.get("timeout_seconds", 120)
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not 0.01 <= timeout <= 3600:
            raise ProcessorError("invalid_timeout")
        raw_outputs = data.get("outputs")
        if not isinstance(raw_outputs, list) or not raw_outputs:
            raise ProcessorError("invalid_outputs")
        outputs = []
        for item in raw_outputs:
            if isinstance(item, str):
                item = {"file": item, "format": "json" if item.endswith(".json") else "text"}
            if not isinstance(item, dict) or set(item) != {"file", "format"} or item["format"] not in ("json", "text"):
                raise ProcessorError("invalid_outputs")
            outputs.append(OutputSpec(_filename(item["file"]), item["format"]))
        if len({item.file for item in outputs}) != len(outputs) or (prompt_text is not None and len(outputs) != 1):
            raise ProcessorError("invalid_outputs")
        backend = data.get("backend", "default")
        if not isinstance(backend, (str, dict)):
            raise ProcessorError("invalid_backend")
        base = data.get("base")
        if base is not None:
            if not isinstance(base, dict) or set(base) != {"processor", "file"}:
                raise ProcessorError("invalid_base")
            base = (_identifier(base["processor"]), _filename(base["file"]))
            if base[0] == identifier:
                raise ProcessorError("dependency_cycle")
        fingerprint = dict(data)
        fingerprint["prompt_sha256"] = _digest(prompt_text.encode()) if prompt_text is not None else None
        return cls(identifier, name, trigger, dependencies, backend, prompt_text, version,
                   command, float(timeout), tuple(outputs), fingerprint, base)


@dataclass(frozen=True)
class RunResult:
    processor_id: str
    run_id: str
    status: str
    run_dir: Path
    outputs: dict[str, Path]
    cached: bool = False
    error: dict | None = None

    def as_dict(self) -> dict:
        return {"processor_id": self.processor_id, "run_id": self.run_id, "status": self.status,
                "outputs": {key: str(path) for key, path in self.outputs.items()},
                "cached": self.cached, "error": self.error}


class ProcessorRunner:
    def __init__(self, specs: list[ProcessorSpec], backends: Mapping[str, BackendConfig],
                 default_backend: str | None = None, *, credentials: Mapping[str, str] | None = None,
                 validators: Mapping[str, Callable] | None = None, progress: Callable | None = None,
                 handlers: Mapping[str, Callable] | None = None,
                 schemas: Mapping[str, Callable] | None = None):
        self.specs = {spec.id: spec for spec in specs}
        if len(self.specs) != len(specs):
            raise ProcessorError("duplicate_processor")
        self.backends, self.default_backend = dict(backends), default_backend
        self.credentials, self.validators, self.progress = credentials, dict(validators or {}), progress
        # Built-in code processors: they decide whether and how often to call the
        # backend (for example, only for ambiguous passages).
        self.handlers = dict(handlers or {})
        self.schemas = dict(schemas or {})
        self.order = self._order()

    @classmethod
    def from_config(cls, config_path: str | Path, *, credentials=None, validators=None, progress=None, additional_specs=(), handlers=None, schemas=None, include_configured_processors=True):
        path = Path(config_path)
        data = _read_json(path)
        if not isinstance(data, dict) or set(data) - {"schema_version", "default_backend", "backends", "processors"} or data.get("schema_version") != 1:
            raise ProcessorError("invalid_config")
        entries = data.get("backends", {})
        locations = data.get("processors", [])
        if not isinstance(entries, dict) or not isinstance(locations, list):
            raise ProcessorError("invalid_config")
        backends = {_identifier(name): BackendConfig.from_dict(value) for name, value in entries.items()}
        default = data.get("default_backend")
        if default is not None and (not isinstance(default, str) or default not in backends):
            raise ProcessorError("invalid_default_backend")
        specs = list(additional_specs)
        if include_configured_processors:
            specs += [ProcessorSpec.load(_relative(path.parent, item)) for item in locations]
        return cls(specs, backends, default, credentials=credentials, validators=validators, progress=progress, handlers=handlers, schemas=schemas)

    def _order(self) -> list[str]:
        order, pending, complete = [], set(), set()
        def visit(name):
            if name in pending:
                raise ProcessorError("dependency_cycle")
            if name in complete:
                return
            if name not in self.specs:
                raise ProcessorError("unknown_dependency")
            pending.add(name)
            spec = self.specs[name]
            for parent in spec.after + ((spec.base[0],) if spec.base else ()):
                visit(parent)
            pending.remove(name)
            complete.add(name)
            order.append(name)
        for name in self.specs:
            visit(name)
        return order

    async def probe(self, processor_ids: list[str] | None = None) -> dict[str, dict]:
        """Inventory is explicit; execution probes only its selected processors."""
        configurations = self.backends if processor_ids is None else {}
        if processor_ids is not None:
            for name in processor_ids:
                if name not in self.specs:
                    raise ProcessorError("unknown_processor")
                spec = self.specs[name]
                if spec.command:
                    continue
                try:
                    backend = self._backend(spec)
                except (ProcessorError, BackendError):
                    # _run owns durable error/blocked statuses for unconfigured
                    # or invalid selections. A probe must not bypass that path.
                    continue
                key = ("processor:" + name) if isinstance(spec.backend, dict) else (
                    self.default_backend if spec.backend == "default" else spec.backend)
                configurations[key] = backend
        values = await asyncio.gather(*(BackendClient(config, self.credentials).probe() for config in configurations.values()))
        return dict(zip(configurations, values))

    def _backend(self, spec: ProcessorSpec) -> BackendConfig:
        if isinstance(spec.backend, dict):
            return BackendConfig.from_dict(spec.backend)
        key = self.default_backend if spec.backend == "default" else spec.backend
        if key not in self.backends:
            raise ProcessorError("backend_not_configured")
        return self.backends[key]

    @contextmanager
    def _session(self, session_dir: str | Path, version: str | None):
        session = Path(session_dir)
        if session.is_symlink() or not session.is_dir():
            raise ProcessorError("invalid_session")
        session = session.absolute()
        transcript_path = session / "transcript.json"
        processors = _directory(session, "processors")
        lockpath = processors / ".runner.lock"
        if lockpath.is_symlink():
            raise ProcessorError("symlink_not_allowed")
        fd = os.open(lockpath, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise ProcessorError("session_locked") from None
            if transcript_path.is_symlink() or not transcript_path.is_file() or transcript_path.stat().st_size > MAX_OUTPUT_BYTES:
                raise ProcessorError("invalid_transcript")
            raw = transcript_path.read_bytes()
            try:
                transcript = json.loads(raw)
            except ValueError:
                raise ProcessorError("invalid_transcript") from None
            if not isinstance(transcript, dict) or transcript.get("schema_version") != 1 or not isinstance(transcript.get("session_id"), str) or not isinstance(transcript.get("segments"), list):
                raise ProcessorError("invalid_transcript")
            actual = _digest(raw)
            if version is not None and version != actual:
                raise ProcessorError("transcript_version_mismatch")
            try:
                meeting, revision = read_context(session, transcript["session_id"])
            except (ValueError, OSError, TypeError, KeyError):
                raise ProcessorError("invalid_meeting_context") from None
            yield session, processors, transcript, raw, actual, meeting, revision
        finally:
            os.close(fd)

    async def run_auto(self, session_dir: str | Path, transcript_version: str | None = None) -> list[RunResult]:
        with self._session(session_dir, transcript_version) as context:
            return [await self._run(self.specs[name], context) for name in self.order if self.specs[name].trigger == "auto"]

    async def run(self, processor_id: str, session_dir: str | Path, transcript_version: str | None = None) -> RunResult:
        if processor_id not in self.specs:
            raise ProcessorError("unknown_processor")
        with self._session(session_dir, transcript_version) as context:
            return await self._run(self.specs[processor_id], context)

    def _verified(self, dependency: str, processors: Path, version: str, revision: str) -> tuple[dict, dict]:
        """Outputs of a completed processor that match the current configuration."""
        parent = processors / dependency
        if parent.is_symlink():
            raise ProcessorError("symlink_not_allowed")
        status = _read_status(parent / "status.json")
        if status.get("status") != "complete" or status.get("transcript_version") != version:
            raise ProcessorError("dependency_not_complete")
        if status.get("processor_config_sha256") != self._config_digest(self.specs[dependency]):
            raise ProcessorError("dependency_not_complete")
        _, upstream = self._dependencies(self.specs[dependency], processors, version, revision)
        _, base = self._base(self.specs[dependency], processors, version, revision)
        dependency_backend = self._backend_or_none(self.specs[dependency])
        expected = self._job_id(self.specs[dependency], version, upstream, dependency_backend, revision, base)
        if status.get("run_id") != expected:
            raise ProcessorError("dependency_not_complete")
        run_id = _identifier(status["run_id"])
        run = parent / run_id
        if run.is_symlink():
            raise ProcessorError("symlink_not_allowed")
        values, hashes = {}, {}
        for output in self.specs[dependency].outputs:
            path = run / output.file
            if path.is_symlink() or not path.is_file():
                raise ProcessorError("dependency_not_complete")
            contents = path.read_bytes()
            if len(contents) > MAX_OUTPUT_BYTES or _digest(contents) != status.get("output_sha256", {}).get(output.file):
                raise ProcessorError("dependency_not_complete")
            values[output.file] = json.loads(contents) if output.format == "json" else contents.decode("utf-8")
            hashes[output.file] = _digest(contents)
        return values, {"run_id": run_id, "outputs": hashes}

    def _base(self, spec: ProcessorSpec, processors: Path, version: str, revision: str) -> tuple[Any, dict | None]:
        """The derived transcript a processor reads, or None with the fallback reason."""
        if not spec.base:
            return None, None
        name, file = spec.base
        try:
            if name not in self.specs or file not in {o.file for o in self.specs[name].outputs}:
                raise ProcessorError("unknown_dependency")
            values, revisions = self._verified(name, processors, version, revision)
            value = values[file]
            if not isinstance(value, dict) or value.get("schema_version") != 1 or not isinstance(value.get("segments"), list):
                raise ProcessorError("invalid_base")
            return value, {"processor": name, "file": file, "run_id": revisions["run_id"], "sha256": revisions["outputs"][file]}
        except ProcessorError as exc:
            return None, {"processor": name, "file": file, "status": "unavailable",
                          "fallback": "transcript", "code": exc.code}
        except (OSError, ValueError, KeyError, TypeError):
            return None, {"processor": name, "file": file, "status": "unavailable",
                          "fallback": "transcript", "code": "dependency_not_complete"}

    def _backend_or_none(self, spec: ProcessorSpec) -> BackendConfig | None:
        if spec.command:
            return None
        if spec.id in self.handlers:
            # A code processor may not need its backend at all; an unconfigured
            # backend is part of its job identity instead of an error here.
            try:
                return self._backend(spec)
            except (ProcessorError, BackendError):
                return None
        return self._backend(spec)

    def _dependencies(self, spec: ProcessorSpec, processors: Path, version: str, revision: str) -> tuple[dict, dict]:
        data, revisions = {}, {}
        for dependency in spec.after:
            try:
                values, revisions[dependency] = self._verified(dependency, processors, version, revision)
                data[dependency] = values
            except ProcessorError as exc:
                code = "dependency_invalid_status" if exc.code in ("invalid_status", "dependency_invalid_status") else "dependency_not_complete"
                raise ProcessorError(code) from None
            except (OSError, ValueError, KeyError, TypeError):
                raise ProcessorError("dependency_not_complete") from None
        return data, revisions

    def _config_digest(self, spec: ProcessorSpec) -> str:
        backend = self._backend_or_none(spec)
        return _digest(_json({"processor": spec.fingerprint, "backend": backend.fingerprint() if backend else None}))

    def _job_id(self, spec: ProcessorSpec, version: str, dependencies: dict, backend: BackendConfig | None, revision: str,
                base: dict | None = None) -> str:
        fingerprint = {"runner_version": 1, "transcript": version, "processor": spec.fingerprint,
                       "backend": backend.fingerprint() if backend else None, "dependencies": dependencies,
                       "meeting_context": revision}
        if spec.base:
            # Only base-reading processors change identity; existing job ids stay stable.
            fingerprint["base"] = base
        return _digest(_json(fingerprint))[:32]

    def _notify(self, spec: ProcessorSpec, run_id: str, status: str, fraction: float) -> None:
        if self.progress:
            try:
                self.progress({"processor_id": spec.id, "run_id": run_id, "status": status, "fraction": fraction})
            except Exception:
                # A UI observer must not corrupt a completed durable job.
                pass

    async def _run(self, spec: ProcessorSpec, context: tuple) -> RunResult:
        session, processors, transcript, raw, version, meeting, revision = context
        dependency_data, dependency_revisions, pre_error, backend, backend_error = {}, {}, None, None, None
        base_value, base_revision = self._base(spec, processors, version, revision)
        try:
            dependency_data, dependency_revisions = self._dependencies(spec, processors, version, revision)
            if not spec.command:
                try:
                    backend = self._backend(spec)
                except (ProcessorError, BackendError) as exc:
                    if spec.id not in self.handlers:
                        raise
                    backend_error = exc
        except (ProcessorError, BackendError) as exc:
            pre_error = exc
        run_id = self._job_id(spec, version, dependency_revisions, backend, revision, base_revision)
        parent = _directory(processors, spec.id)
        run = _directory(parent, run_id)
        output_paths = {item.file: run / item.file for item in spec.outputs}
        status_path = run / "status.json"
        cache_rebuild_reason = None
        if status_path.exists() and not status_path.is_symlink():
            try:
                old = _read_status(status_path)
                if old.get("status") == "complete" and all(
                    path.is_file() and not path.is_symlink() and _digest(path.read_bytes()) == old.get("output_sha256", {}).get(name)
                    for name, path in output_paths.items()
                ):
                    _atomic(parent / "status.json", _json(old))
                    self._notify(spec, run_id, "complete", 1)
                    return RunResult(spec.id, run_id, "complete", run, output_paths, True)
                if old.get("status") == "complete":
                    cache_rebuild_reason = "cached_output_invalid"
            except ProcessorError as exc:
                cache_rebuild_reason = exc.code
            except OSError:
                cache_rebuild_reason = "cache_unreadable"
        provenance = backend.public_provenance() if backend else {
            "backend_type": "command" if spec.command else "unconfigured", "provider": Path(spec.command[0]).name if spec.command else "none", "model": "none"}
        provenance["prompt_version"] = spec.prompt_version
        status = {"schema_version": 1, "processor_id": spec.id, "run_id": run_id,
                  "session_id": transcript["session_id"], "transcript_version": version,
                  "meeting_context_sha256": revision,
                  "status": "running", "provenance": provenance, "output_sha256": {}}
        if spec.base:
            status["base"] = base_revision
        if cache_rebuild_reason:
            status["cache_rebuild_reason"] = cache_rebuild_reason
        status["processor_config_sha256"] = _digest(_json({"processor": spec.fingerprint,
                                                          "backend": backend.fingerprint() if backend else None}))
        def save():
            _atomic(status_path, _json(status))
            _atomic(parent / "status.json", _json(status))
        save()
        self._notify(spec, run_id, "running", 0)
        try:
            if pre_error:
                raise pre_error
            working = base_value if base_value is not None else transcript
            envelope = {"session_id": transcript["session_id"], "transcript_version": version,
                        "transcript": working, "dependency_outputs": dependency_data, "meeting_context": meeting}
            if spec.base:
                # Derived versions keep source ids; the raw version stays addressable.
                envelope["transcript_base"] = base_revision
            if spec.id in self.handlers:
                contents, attempts, extra = await self.handlers[spec.id](
                    spec=spec, envelope=envelope, backend=backend, backend_error=backend_error, credentials=self.credentials)
                status.update(extra or {})
            elif spec.command:
                contents, attempts = await self._command(spec, envelope, run, _json(working) if base_value is not None else raw)
            else:
                client = BackendClient(backend, self.credentials)
                output = spec.outputs[0]
                def validate_response(text):
                    value = json.loads(text) if output.format == "json" else text
                    validator = self.validators.get(spec.id)
                    if validator:
                        validator(value, working)
                response = await client.generate(spec.prompt_text + "\n\nINPUT_JSON:\n" + _json(envelope).decode(),
                                                 json_output=output.format == "json", validate=validate_response,
                                                 json_schema=self.schemas[spec.id](working) if spec.id in self.schemas else None)
                contents, attempts = {spec.outputs[0].file: response.text}, response.attempts
            parsed = {item.file: json.loads(contents[item.file]) if item.format == "json" else contents[item.file] for item in spec.outputs}
            validator = self.validators.get(spec.id)
            if validator:
                single = len(spec.outputs) == 1
                value = parsed[spec.outputs[0].file] if single else parsed
                validated = validator(value, working)
                if single:
                    parsed[spec.outputs[0].file] = validated
                else:
                    if not isinstance(validated, dict) or set(validated) != set(parsed):
                        raise ValueError("invalid validator result")
                    parsed = validated
            if (session / "transcript.json").is_symlink() or (session / "transcript.json").read_bytes() != raw:
                raise ProcessorError("transcript_changed")
            if read_context(session, transcript["session_id"])[1] != revision:
                raise ProcessorError("meeting_context_changed")
            output_data = {}
            for item in spec.outputs:
                value = parsed[item.file]
                data = _json(value) if item.format == "json" else value.encode("utf-8")
                if len(data) > MAX_OUTPUT_BYTES:
                    raise ProcessorError("output_limit")
                output_data[item.file] = data
            for name, data in output_data.items():
                _atomic(output_paths[name], data)
            status.update(status="complete", attempts=attempts,
                          output_sha256={name: _digest(data) for name, data in output_data.items()})
        except (BackendError, ProcessorError) as exc:
            status["status"] = "blocked" if exc.code in ("dependency_not_complete", "dependency_invalid_status") else "error"
            status["error"] = exc.as_dict() if isinstance(exc, BackendError) else {"code": exc.code, "message": str(exc)}
        except (ValueError, KeyError, TypeError, UnicodeError, OSError):
            status.update(status="error", error={"code": "invalid_output", "message": "Processor output is invalid"})
        save()
        self._notify(spec, run_id, status["status"], 1)
        return RunResult(spec.id, run_id, status["status"], run,
                         output_paths if status["status"] == "complete" else {}, False, status.get("error"))

    async def _command(self, spec: ProcessorSpec, envelope: dict, run: Path, raw: bytes) -> tuple[dict[str, str], int]:
        for attempt in (1, 2):
            try:
                with tempfile.TemporaryDirectory(prefix=".workspace-", dir=run) as temp:
                    root = Path(temp)
                    inputs, outputs = _directory(root, "input"), _directory(root, "output")
                    _atomic(inputs / "transcript.json", raw)
                    _atomic(inputs / "dependencies.json", _json(envelope["dependency_outputs"]))
                    _atomic(inputs / "meeting-context.json", _json(envelope["meeting_context"]))
                    argv = tuple(_replace(arg, {"{session}": str(inputs), "{output_dir}": str(outputs),
                                               "{transcript_version}": envelope["transcript_version"]}) for arg in spec.command)
                    stdout = await run_command(argv, _json(envelope).decode(), root, spec.timeout_seconds)
                    contents = {}
                    for item in spec.outputs:
                        path = outputs / item.file
                        if path.is_symlink():
                            raise BackendError("invalid_output")
                        if path.is_file() and path.stat().st_size <= MAX_OUTPUT_BYTES:
                            contents[item.file] = path.read_text(encoding="utf-8")
                        elif len(spec.outputs) == 1 and not path.exists() and stdout.strip():
                            contents[item.file] = stdout
                        else:
                            raise BackendError("invalid_output")
                    return contents, attempt
            except BackendError as exc:
                exc.attempts = attempt
                if attempt == 2:
                    raise
        raise AssertionError("unreachable")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--session")
    parser.add_argument("--processor")
    parser.add_argument("--transcript-version")
    parser.add_argument("--probe", action="store_true")
    args = parser.parse_args()
    async def execute():
        runner = ProcessorRunner.from_config(args.config)
        if args.probe:
            probes = await runner.probe()
            print(json.dumps({"backends": probes}, ensure_ascii=False))
            return 0
        if not args.session:
            raise ProcessorError("session_required")
        selected = [args.processor] if args.processor else [name for name in runner.order if runner.specs[name].trigger == "auto"]
        await runner.probe(selected)
        results = [await runner.run(args.processor, args.session, args.transcript_version)] if args.processor else await runner.run_auto(args.session, args.transcript_version)
        print(json.dumps({"results": [result.as_dict() for result in results]}, ensure_ascii=False))
        return 0 if all(result.status == "complete" for result in results) else 2
    try:
        return asyncio.run(execute())
    except (ProcessorError, BackendError):
        print(json.dumps({"status": "error", "error": "invalid_configuration_or_session"}))
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
