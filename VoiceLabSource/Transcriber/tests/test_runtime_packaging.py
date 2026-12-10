"""The default rebuild must retain the locally validated diarization model set."""
import importlib.util
from pathlib import Path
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
        self.local = self.base / "local"
        self.resources = self.base / "OpenWhispr/Contents/Resources"

    def files(self, supplied=None):
        return packaging.runtime_files(supplied, self.local, self.resources)

    def test_default_rebuild_preserves_local_titanet(self):
        model = self.local / TITANET
        model.parent.mkdir(parents=True)
        model.write_bytes(b"locally validated model fixture")
        files = self.files()
        self.assertEqual(files[TITANET], model)
        self.assertEqual(files["ffmpeg"], self.local / "ffmpeg")
        self.assertTrue(all(p.is_relative_to(self.local) for p in files.values()))

    def test_explicit_runtime_remains_authoritative(self):
        (self.local / TITANET).parent.mkdir(parents=True)
        (self.local / TITANET).touch()
        supplied = self.base / "supplied"
        files = self.files(str(supplied))
        self.assertNotIn(TITANET, files)
        self.assertTrue(all(p.is_relative_to(supplied) for p in files.values()))

    def test_without_local_runtime_reuses_existing_installation(self):
        files = self.files()
        self.assertEqual(files["whisper-server-darwin-arm64"],
                         self.resources / "bin/whisper-server-darwin-arm64")
        self.assertEqual(files["ffmpeg"],
                         self.resources / "app.asar.unpacked/node_modules/ffmpeg-static/ffmpeg")

    def test_incomplete_local_runtime_does_not_fall_back(self):
        self.local.mkdir()
        files = self.files()
        self.assertEqual(files["whisper-server-darwin-arm64"],
                         self.local / "whisper-server-darwin-arm64")
        self.assertFalse(files["whisper-server-darwin-arm64"].is_file())


if __name__ == "__main__":
    unittest.main()
