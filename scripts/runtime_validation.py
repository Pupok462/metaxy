"""Structural and SHA-256 validation of the complete, self-contained runtime."""
import json
from pathlib import Path

from assemble_runtime import sha, version_tuple

REQUIRED = ('python/bin/python3', 'ffmpeg', 'ffprobe', 'whisper-server-darwin-arm64',
            'sherpa-onnx-diarize-darwin-arm64', 'models/ggml-large-v3-turbo.bin',
            'whisper-vad/ggml-silero-v5.1.2.bin', 'text/llama-server', 'text/Qwen3-4B-Q4_K_M.gguf',
            'diarization-models/sherpa-onnx-pyannote-segmentation-3-0/model.onnx',
            'diarization-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx', 'runtime-lock.json')


def validate_runtime(root):
    root = Path(root).resolve()
    manifest = json.loads((root / 'full-runtime.json').read_text())
    files = manifest.get('files', {})
    version_tuple(manifest.get('minimum_macos', ''))
    if (manifest.get('schema_version') != 1 or manifest.get('profile') != 'complete-macos-arm64'
            or manifest.get('available') is not True or not isinstance(files, dict)
            or not set(REQUIRED).issubset(files)):
        raise ValueError('Incomplete runtime manifest: application, driver and all baseline models are required')
    for name, expected in files.items():
        path = (root / name).resolve()
        if root not in path.parents or not path.is_file():
            raise ValueError('Unsafe or missing runtime input: ' + name)
        if sha(path) != expected:
            raise ValueError('Runtime input changed: ' + name)
    actual = {p.relative_to(root).as_posix() for p in root.rglob('*') if p.is_file()}
    if actual - set(files) - {'full-runtime.json', 'runtime.json'}:
        raise ValueError('Unrecorded runtime files')
    return manifest
