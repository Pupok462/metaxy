"""Small, non-interactive LLM adapters. Credentials never enter durable config.

HTTP supports OpenAI-compatible Chat Completions and Ollama chat. Subscription
commands are data, not shell scripts. This module never selects a paid default.
"""
from __future__ import annotations

import asyncio
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import tempfile
import time
from typing import Any, Callable, Mapping
from urllib import error, parse, request

MAX_OUTPUT_BYTES = 16 * 1024 * 1024
_MESSAGES = {
    "invalid_config": "Invalid backend configuration",
    "disabled": "Backend is disabled",
    "missing_credential": "Provider key is not available",
    "unavailable": "Backend is not available",
    "timeout": "Backend exceeded its timeout",
    "http_error": "Provider returned an HTTP error",
    "process_error": "CLI exited unsuccessfully",
    "invalid_output": "Backend response is missing or invalid",
    "output_limit": "Backend response exceeded the size limit",
}


class BackendError(Exception):
    def __init__(self, code: str, *, attempts: int = 0):
        self.code = code
        self.attempts = attempts
        super().__init__(_MESSAGES.get(code, "Backend failed"))

    def as_dict(self) -> dict:
        return {"code": self.code, "message": str(self), "attempts": self.attempts}


def _number(value: Any, low: float, high: float) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise BackendError("invalid_config")
    if not math.isfinite(value) or not low <= value <= high:
        raise BackendError("invalid_config")
    return float(value)


def validate_argv(value: Any) -> tuple[str, ...]:
    if not isinstance(value, list) or not value or any(
        not isinstance(arg, str) or "\0" in arg for arg in value
    ) or not value[0]:
        raise BackendError("invalid_config")
    return tuple(value)


@dataclass(frozen=True)
class BackendConfig:
    type: str
    provider: str
    model: str
    enabled: bool = True
    timeout_seconds: float = 120
    protocol: str = "openai"
    base_url: str = ""
    credential_env: str = ""
    command: tuple[str, ...] = ()
    output: str = "stdout"
    context_tokens: int = 16384

    @classmethod
    def from_dict(cls, data: Mapping[str, Any]) -> "BackendConfig":
        allowed = {"type", "provider", "model", "enabled", "timeout_seconds",
                   "protocol", "base_url", "credential_env", "command", "output", "context_tokens"}
        if not isinstance(data, dict) or set(data) - allowed:
            raise BackendError("invalid_config")
        kind, provider, model = (data.get(k) for k in ("type", "provider", "model"))
        if kind not in ("api", "local", "subscription") or not all(
            isinstance(v, str) and v.strip() and len(v) <= 200 and "\n" not in v
            for v in (provider, model)
        ):
            raise BackendError("invalid_config")
        enabled = data.get("enabled", True)
        if not isinstance(enabled, bool):
            raise BackendError("invalid_config")
        timeout = _number(data.get("timeout_seconds", 120), 0.01, 3600)
        context_tokens = data.get("context_tokens", 16384)
        if isinstance(context_tokens, bool) or not isinstance(context_tokens, int) or not 2048 <= context_tokens <= 131072:
            raise BackendError("invalid_config")
        protocol = data.get("protocol", "openai")
        if protocol not in ("openai", "ollama"):
            raise BackendError("invalid_config")
        credential_env = data.get("credential_env", "")
        if not isinstance(credential_env, str) or (credential_env and not re.fullmatch(
            r"[A-Z_][A-Z0-9_]{0,127}", credential_env
        )):
            raise BackendError("invalid_config")
        base = data.get("base_url", "")
        if not isinstance(base, str):
            raise BackendError("invalid_config")
        command: tuple[str, ...] = ()
        output = data.get("output", "stdout")
        if output not in ("stdout", "file"):
            raise BackendError("invalid_config")
        if kind == "subscription":
            command = validate_argv(data.get("command"))
            if output == "file" and not any("{output_file}" in a for a in command):
                raise BackendError("invalid_config")
            # This isolation is required even for a renamed backend entry.
            if provider == "claude" or Path(command[0]).name == "claude":
                required = {"--setting-sources": "", "--mcp-config": '{"mcpServers":{}}'}
                if "--strict-mcp-config" not in command:
                    raise BackendError("invalid_config")
                for flag, value in required.items():
                    if command.count(flag) != 1:
                        raise BackendError("invalid_config")
                    i = command.index(flag)
                    if i + 1 == len(command) or command[i + 1] != value:
                        raise BackendError("invalid_config")
            if credential_env or base:
                raise BackendError("invalid_config")
        else:
            try:
                url = parse.urlsplit(base)
                loopback = url.hostname in ("127.0.0.1", "localhost", "::1")
                valid = url.scheme == "https" or (url.scheme == "http" and (kind == "local" or loopback))
                if not valid or not url.hostname or url.username or url.password or url.query or url.fragment:
                    raise ValueError()
                _ = url.port
            except ValueError:
                raise BackendError("invalid_config") from None
            if kind == "api" and not credential_env:
                raise BackendError("invalid_config")
        return cls(kind, provider, model, enabled, timeout, protocol, base.rstrip("/"),
                   credential_env, command, output, context_tokens)

    def public_provenance(self) -> dict:
        return {"backend_type": self.type, "provider": self.provider, "model": self.model}

    def fingerprint(self) -> dict:
        """Only configuration, never credential values; hash before persisting."""
        return {**{key: getattr(self, key) for key in self.__dataclass_fields__}, "adapter_version": 5}


@dataclass(frozen=True)
class BackendResult:
    text: str
    attempts: int
    provenance: dict


def safe_subprocess_environment() -> dict[str, str]:
    # Keep OAuth/keychain homes intact, but do not switch a subscription to an
    # API bill because a parent happens to have provider keys in its environment.
    names = ("PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE",
             "TMPDIR", "SYSTEMROOT", "USERPROFILE", "CODEX_HOME")
    environment = {name: os.environ[name] for name in names if name in os.environ}
    environment['PYTHONDONTWRITEBYTECODE'] = '1'
    return environment


async def run_command(argv: tuple[str, ...], stdin: str, cwd: Path, timeout: float) -> str:
    """No shell, no stderr persistence, bounded output, kill the process group."""
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL, cwd=cwd,
            env=safe_subprocess_environment(), start_new_session=True,
        )
    except (OSError, ValueError):
        raise BackendError("unavailable") from None

    async def communicate() -> bytes:
        async def write() -> None:
            try:
                proc.stdin.write(stdin.encode("utf-8"))
                await proc.stdin.drain()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                proc.stdin.close()

        async def read() -> bytes:
            chunks, length = [], 0
            while True:
                chunk = await proc.stdout.read(65536)
                if not chunk:
                    return b"".join(chunks)
                length += len(chunk)
                if length > MAX_OUTPUT_BYTES:
                    raise BackendError("output_limit")
                chunks.append(chunk)

        values = await asyncio.gather(write(), read(), proc.wait())
        return values[1]

    try:
        raw = await asyncio.wait_for(communicate(), timeout=timeout)
        if proc.returncode != 0:
            raise BackendError("process_error")
        try:
            return raw.decode("utf-8")
        except UnicodeError:
            raise BackendError("invalid_output") from None
    except asyncio.TimeoutError:
        raise BackendError("timeout") from None
    finally:
        # A child may keep stdout open after its parent exits. Reap the entire
        # group we created, including that timeout case.
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        if proc.returncode is None:
            await proc.wait()


class _NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # Never forward a bearer token or transcript to a redirected origin.
        return None


class BackendClient:
    def __init__(self, config: BackendConfig, credentials: Mapping[str, str] | None = None):
        self.config = config
        self._credentials = credentials

    def _key(self) -> str:
        name = self.config.credential_env
        if not name:
            return ""
        source = self._credentials if self._credentials is not None else os.environ
        value = source.get(name, "")
        if not isinstance(value, str) or "\r" in value or "\n" in value:
            raise BackendError("missing_credential")
        return value.strip()

    def redact(self, text: str) -> str:
        key = self._key()
        return text.replace(key, "[REDACTED]") if key else text

    def _http(self, *, probe: bool, payload: dict | None = None) -> dict:
        cfg = self.config
        key = self._key()
        if cfg.type == "api" and not key:
            raise BackendError("missing_credential")
        suffix = ("/api/tags" if cfg.protocol == "ollama" else "/models") if probe else (
            "/api/chat" if cfg.protocol == "ollama" else "/chat/completions")
        headers = {"Accept": "application/json", "Content-Type": "application/json"}
        if key:
            headers["Authorization"] = "Bearer " + key
        data = None if probe else json.dumps(payload, ensure_ascii=False).encode("utf-8")
        req = request.Request(cfg.base_url + suffix, data=data, headers=headers)
        started = time.monotonic()
        try:
            opener = request.build_opener(_NoRedirect())
            with opener.open(req, timeout=min(cfg.timeout_seconds, 5) if probe else cfg.timeout_seconds) as response:
                chunks, size = [], 0
                while True:
                    if time.monotonic() - started >= cfg.timeout_seconds:
                        raise BackendError("timeout")
                    chunk = response.read1(65536)
                    if not chunk:
                        break
                    size += len(chunk)
                    if size > MAX_OUTPUT_BYTES:
                        raise BackendError("output_limit")
                    chunks.append(chunk)
            value = json.loads(b"".join(chunks))
            if not isinstance(value, dict):
                raise BackendError("invalid_output")
            return value
        except error.HTTPError as exc:
            exc.close()
            raise BackendError("http_error") from None
        except (TimeoutError,):
            raise BackendError("timeout") from None
        except error.URLError as exc:
            raise BackendError("timeout" if isinstance(exc.reason, TimeoutError) else "unavailable") from None
        except (OSError, ValueError, UnicodeError):
            raise BackendError("invalid_output") from None

    async def probe(self) -> dict:
        cfg = self.config
        result = {**cfg.public_provenance(), "available": False, "authentication": "unverified"}
        if not cfg.enabled:
            return {**result, "reason": "disabled"}
        if cfg.type == "subscription":
            exists = shutil.which(cfg.command[0]) is not None
            return {**result, "available": exists, "reason": "executable_found" if exists else "unavailable"}
        try:
            payload = await asyncio.to_thread(self._http, probe=True)
            collection, field = ("models", "name") if cfg.protocol == "ollama" else ("data", "id")
            models = payload.get(collection)
            if not isinstance(models, list):
                raise BackendError("invalid_output")
            names = set()
            for model in models:
                if not isinstance(model, dict):
                    raise BackendError("invalid_output")
                name = model.get(field)
                if not isinstance(name, str) or not name.strip():
                    raise BackendError("invalid_output")
                names.add(name)
            found = cfg.model in names
            return {**result, "available": found, "authentication": "verified" if cfg.type == "api" else "not_required",
                    "reason": "model_found" if found else "model_unavailable"}
        except BackendError as exc:
            return {**result, "reason": exc.code}

    async def generate(self, prompt: str, *, json_output: bool = False,
                       validate: Callable[[str], Any] | None = None,
                       json_schema: dict | None = None) -> BackendResult:
        cfg = self.config
        if not isinstance(prompt, str) or not prompt.strip():
            raise BackendError("invalid_output")
        if not cfg.enabled:
            raise BackendError("disabled")
        if cfg.type == "api" and not self._key():
            raise BackendError("missing_credential")
        request_prompt = prompt
        for attempt in (1, 2):
            try:
                text = await self._generate_once(request_prompt, json_output=json_output, json_schema=json_schema)
                if not isinstance(text, str) or not text.strip():
                    raise BackendError("invalid_output")
                text = self.redact(text)
                if validate is not None:
                    try:
                        validate(text)
                    except (ValueError, KeyError, TypeError, IndexError) as exc:
                        # Retry the original task, not an untrusted model answer.
                        reason = self.redact(str(exc))[:300]
                        request_prompt = ("Your previous response failed output validation: " + reason
                                          + ". Return a complete corrected response following the original contract.\n\n" + prompt)
                        raise BackendError("invalid_output") from None
                return BackendResult(text, attempt, cfg.public_provenance())
            except BackendError as exc:
                exc.attempts = attempt
                if attempt == 2:
                    raise
        raise AssertionError("unreachable")

    async def _generate_once(self, prompt: str, *, json_output: bool = False, json_schema: dict | None = None) -> str:
        cfg = self.config
        if cfg.type != "subscription":
            body = {"model": cfg.model, "messages": [{"role": "user", "content": prompt}], "stream": False}
            if cfg.protocol == "ollama":
                # Ollama's small server default can silently discard the task
                # instructions once the meeting envelope is added.
                body["options"] = {"num_ctx": cfg.context_tokens}
            if cfg.protocol == "ollama" and json_output:
                body.update(format=json_schema if json_schema is not None else "json", think=False)
                body["options"]["temperature"] = 0
                if json_schema is not None:
                    # Some local engines expose /api/chat but do not enforce
                    # every JSON Schema combinator. Ground the model in the
                    # same contract as well; validation remains authoritative.
                    body["messages"].insert(0, {"role": "system", "content":
                        "Return only JSON matching this output schema. Optional fields must be omitted "
                        "when the selected action forbids them.\nOUTPUT_JSON_SCHEMA:\n"
                        + json.dumps(json_schema, ensure_ascii=False, sort_keys=True)})
            payload = await asyncio.to_thread(self._http, probe=False, payload=body)
            try:
                return payload["message"]["content"] if cfg.protocol == "ollama" else payload["choices"][0]["message"]["content"]
            except (KeyError, IndexError, TypeError):
                raise BackendError("invalid_output") from None
        with tempfile.TemporaryDirectory(prefix="voicelab-llm-") as temp:
            root = Path(temp)
            input_file, output_file = root / "input.txt", root / "answer.txt"
            input_file.write_text(prompt, encoding="utf-8")
            input_file.chmod(0o600)
            replacements = {"{model}": cfg.model, "{input_file}": str(input_file), "{output_file}": str(output_file)}
            argv = tuple(_replace(arg, replacements) for arg in cfg.command)
            text = await run_command(argv, prompt, root, cfg.timeout_seconds)
            if cfg.output == "file":
                if output_file.is_symlink() or not output_file.is_file():
                    raise BackendError("invalid_output")
                if output_file.stat().st_size > MAX_OUTPUT_BYTES:
                    raise BackendError("output_limit")
                try:
                    text = output_file.read_text(encoding="utf-8")
                except (OSError, UnicodeError):
                    raise BackendError("invalid_output") from None
            return text


def _replace(value: str, replacements: Mapping[str, str]) -> str:
    for token, replacement in replacements.items():
        value = value.replace(token, replacement)
    return value
