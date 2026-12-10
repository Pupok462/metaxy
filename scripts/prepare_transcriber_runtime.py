#!/usr/bin/env python3
"""Copy an explicitly supplied application or optional ASR runtime. No downloads."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys


def runtime_files(supplied):
    # Models may be copied only from an explicit developer-supplied runtime.
    source = Path(supplied)
    names = ["whisper-server-darwin-arm64", "sherpa-onnx-diarize-darwin-arm64",
             "libonnxruntime.1.27.0.dylib", "whisper-vad/ggml-silero-v5.1.2.bin",
             "diarization-models/sherpa-onnx-pyannote-segmentation-3-0/model.onnx",
             "diarization-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx"]
    files = {name: source / name for name in names}
    # TitaNet is preferred by the pipeline when present. Preserve compatibility
    # with existing, locally supplied CAMPPlus-only runtimes; never download here.
    titanet = "diarization-models/nemo_en_titanet_small.onnx"
    if (source / titanet).is_file():
        files[titanet] = source / titanet
    files.update({name: source / name for name in ("ffmpeg", "ffmpeg.LICENSE")})
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    supplied = os.environ.get("VOICE_LAB_ASR_RUNTIME")
    if supplied and (Path(supplied) / 'app-runtime.json').is_file():
        source = Path(supplied).resolve()
        from runtime_validation import validate_runtime
        manifest = validate_runtime(source)
        from assemble_runtime import clone
        shutil.copytree(source, args.destination, symlinks=True, copy_function=clone)
        (args.destination / 'runtime.json').write_text(json.dumps({
            'schema_version': 1, 'available': False, 'python_available': True, 'models_included': False, 'profile': manifest['profile'],
            'minimum_macos': manifest['minimum_macos'],
            'files': manifest['files']}, indent=2) + '\n')
        return
    if not supplied:
        args.destination.mkdir(parents=True, exist_ok=True)
        (args.destination / 'runtime.json').write_text(json.dumps({
            'schema_version': 1, 'available': False, 'models_included': False, 'files': {}}) + '\n')
        print('Model-free build: connect a local or remote provider; no implicit runtime discovery.', file=sys.stderr)
        return
    files = runtime_files(supplied)
    missing = [name for name, path in files.items() if not path.is_file()]
    if missing:
        raise SystemExit("ASR runtime missing: " + ", ".join(missing) + ". Set VOICE_LAB_ASR_RUNTIME to the locally supplied runtime directory.")
    args.destination.mkdir(parents=True, exist_ok=True)
    manifest = {}
    for name, path in files.items():
        target = args.destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, target)
        manifest[name] = hashlib.sha256(target.read_bytes()).hexdigest()
        if target.suffix == ".dylib" or name in ("ffmpeg", "whisper-server-darwin-arm64", "sherpa-onnx-diarize-darwin-arm64"):
            subprocess.run(["codesign", "--force", "--sign", "-", str(target)], check=True, capture_output=True)
            manifest[name] = hashlib.sha256(target.read_bytes()).hexdigest()
    (args.destination / "runtime.json").write_text(json.dumps({"schema_version": 1, "available": True, "files": manifest}, indent=2))


if __name__ == "__main__":
    main()
