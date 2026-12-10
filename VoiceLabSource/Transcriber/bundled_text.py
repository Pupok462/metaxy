"""On-demand private llama.cpp server for the installed, offline text model.

The server belongs to one file job. It never connects to an existing Ollama,
listens only on loopback, and is terminated on success, failure or cancellation.
"""
from contextlib import contextmanager
from contextlib import suppress
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request


PROVIDER = "metaxy-bundled"
MODEL = "metaxy-qwen3-4b"


def runtime_root():
    return Path(os.environ.get("VOICE_LAB_ASR_RUNTIME", Path(__file__).resolve().parent.parent / "TranscriberRuntime"))


def available():
    root = runtime_root() / "text"
    return os.access(root / "llama-server", os.X_OK) and (root / "Qwen3-4B-Q4_K_M.gguf").is_file()


def backend():
    return {"type": "local", "provider": PROVIDER, "model": MODEL, "protocol": "openai",
            "base_url": "http://127.0.0.1", "timeout_seconds": 600, "context_tokens": 8192}


@contextmanager
def serve(timeout=180):
    """Yield a normal BackendConfig dict plus job-scoped credentials."""
    if not available():
        raise RuntimeError("В установке отсутствует локальная модель перевода. Повтори install.sh.")
    root = runtime_root() / "text"
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    token = secrets.token_urlsafe(32)
    config = {**backend(), "provider": "llama.cpp", "base_url": f"http://127.0.0.1:{port}/v1",
              "credential_env": "METAXY_BUNDLED_TEXT_KEY"}
    process = None
    main_thread = threading.current_thread() is threading.main_thread()
    previous = signal.getsignal(signal.SIGTERM) if main_thread else None

    def cancelled(signum, frame):
        # SystemExit unwinds the context and terminates the child before exiting.
        raise SystemExit(128 + signum)

    if main_thread:
        signal.signal(signal.SIGTERM, cancelled)
    try:
        with tempfile.TemporaryDirectory(prefix="metaxy-text-") as temporary:
            key = Path(temporary) / "key"
            key.write_text(token + "\n")
            key.chmod(0o600)
            process = subprocess.Popen([
                str(root / "llama-server"), "--model", str(root / "Qwen3-4B-Q4_K_M.gguf"),
                "--host", "127.0.0.1", "--port", str(port), "--alias", MODEL,
                "--ctx-size", "8192", "--parallel", "1", "--api-key-file", str(key),
                "--chat-template-kwargs", '{"enable_thinking":false}', "--no-webui", "--log-disable",
            ], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True, env={**os.environ, "HF_HUB_OFFLINE": "1"})
            request = urllib.request.Request(f"http://127.0.0.1:{port}/health",
                                             headers={"Authorization": "Bearer " + token})
            deadline = time.monotonic() + timeout
            while True:
                if process.poll() is not None:
                    raise RuntimeError("Локальная модель перевода не запустилась.")
                try:
                    with urllib.request.urlopen(request, timeout=1) as response:
                        ready = json.loads(response.read()).get("status") == "ok"
                    if ready:
                        break
                except (OSError, ValueError):
                    pass
                if time.monotonic() >= deadline:
                    raise RuntimeError("Локальная модель перевода не успела загрузиться.")
                time.sleep(0.2)
            yield config, {"METAXY_BUNDLED_TEXT_KEY": token}
    finally:
        if process is not None and process.poll() is None:
            with suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                with suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGKILL)
                process.wait()
        if main_thread:
            signal.signal(signal.SIGTERM, previous)
