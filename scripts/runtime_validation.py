"""Structural and SHA-256 validation of the model-free application runtime."""
import json
from pathlib import Path

from assemble_runtime import sha, version_tuple

REQUIRED = ('python/bin/python3', 'python/lib/python3.12/LICENSE.txt', 'runtime-lock.json')


def validate_runtime(root):
    root = Path(root).resolve()
    manifest = json.loads((root / 'app-runtime.json').read_text())
    files = manifest.get('files', {})
    version_tuple(manifest.get('minimum_macos', ''))
    if (manifest.get('schema_version') != 1 or manifest.get('profile') != 'application-macos-arm64'
            or manifest.get('python_available') is not True or manifest.get('models_included') is not False
            or not isinstance(files, dict) or not set(REQUIRED).issubset(files)):
        raise ValueError('Incomplete application runtime manifest: Python is required; models are excluded')
    for name, expected in files.items():
        path = (root / name).resolve()
        if root not in path.parents or not path.is_file():
            raise ValueError('Unsafe or missing runtime input: ' + name)
        if not (name.startswith('python/') or name == 'runtime-lock.json'):
            raise ValueError('Unexpected runtime component: ' + name)
        if Path(name).suffix.lower() in ('.gguf', '.onnx', '.safetensors', '.pt', '.pth', '.bin'):
            raise ValueError('Model weights are excluded: ' + name)
        if sha(path) != expected:
            raise ValueError('Runtime input changed: ' + name)
    actual = {p.relative_to(root).as_posix() for p in root.rglob('*') if p.is_file()}
    if actual - set(files) - {'app-runtime.json', 'runtime.json'}:
        raise ValueError('Unrecorded runtime files')
    return manifest
