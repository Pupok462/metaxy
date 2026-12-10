"""Models enter a custom build only through an explicit runtime override."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


_script = Path(__file__).resolve().parents[3] / "scripts/prepare_transcriber_runtime.py"
_spec = importlib.util.spec_from_file_location("prepare_transcriber_runtime", _script)
packaging = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(packaging)
TITANET = "diarization-models/nemo_en_titanet_small.onnx"


class RuntimePackagingTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.supplied = self.base / "supplied"

    def files(self):
        return packaging.runtime_files(self.supplied)

    def test_explicit_runtime_preserves_supplied_titanet(self):
        model = self.supplied / TITANET
        model.parent.mkdir(parents=True)
        model.write_bytes(b"locally validated model fixture")
        files = self.files()
        self.assertEqual(files[TITANET], model)
        self.assertEqual(files["ffmpeg"], self.supplied / "ffmpeg")
        self.assertTrue(all(p.is_relative_to(self.supplied) for p in files.values()))

    def test_explicit_runtime_remains_authoritative(self):
        files = self.files()
        self.assertNotIn(TITANET, files)
        self.assertTrue(all(p.is_relative_to(self.supplied) for p in files.values()))

    def test_default_build_contains_only_unavailable_runtime_manifest(self):
        destination = self.base / "runtime"
        subprocess.run([sys.executable, str(_script), str(destination)],
                       env={'PATH': '/usr/bin:/bin', 'PYTHONDONTWRITEBYTECODE': '1'}, check=True, capture_output=True)
        manifest = json.loads((destination / 'runtime.json').read_text())
        self.assertFalse(manifest['available'])
        self.assertFalse(manifest['models_included'])
        self.assertEqual(list(destination.iterdir()), [destination / 'runtime.json'])

    def test_incomplete_explicit_runtime_does_not_fall_back(self):
        self.supplied.mkdir()
        files = self.files()
        self.assertEqual(files["whisper-server-darwin-arm64"],
                         self.supplied / "whisper-server-darwin-arm64")
        self.assertFalse(files["whisper-server-darwin-arm64"].is_file())


if __name__ == "__main__":
    unittest.main()
