"""API-only installs need no media engine; optional audio conversion uses macOS."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import wave

import transcribe


class OptionalToolsTests(unittest.TestCase):
    def test_missing_ffmpeg_explains_optional_install(self):
        with tempfile.TemporaryDirectory() as root, patch.object(transcribe, 'BIN', root), \
                patch.dict(os.environ, PATH=''):
            with self.assertRaisesRegex(FileNotFoundError, 'FFmpeg.*отдельно.*PATH'):
                transcribe.ffmpeg()

    def test_user_ffmpeg_on_path_runs_without_bundled_models(self):
        with tempfile.TemporaryDirectory() as root:
            tool = Path(root) / 'ffmpeg'
            tool.write_text('#!/bin/sh\nprintf "user-managed-tool\\n"\n')
            tool.chmod(0o700)
            with patch.object(transcribe, 'BIN', str(Path(root) / 'no-runtime')), patch.dict(os.environ, PATH=root):
                result = subprocess.check_output([transcribe.ffmpeg(), '-version'], text=True)
            self.assertEqual(result, 'user-managed-tool\n')

    @unittest.skipUnless(Path('/usr/bin/afconvert').is_file(), 'macOS system audio converter')
    def test_system_audio_normalization_without_ffmpeg_keeps_original(self):
        with tempfile.TemporaryDirectory() as root, patch.object(transcribe, 'BIN', root), \
                patch.dict(os.environ, PATH='/usr/bin:/bin'):
            original, normalized = Path(root) / 'original.wav', Path(root) / 'normalized.wav'
            with wave.open(str(original), 'wb') as stream:
                stream.setparams((1, 2, 24000, 0, 'NONE', 'not compressed'))
                stream.writeframes(b'\x01\x00' * 24000)
            before = hashlib.sha256(original.read_bytes()).hexdigest()
            transcribe.to_wav(str(original), str(normalized))
            with wave.open(str(normalized), 'rb') as stream:
                self.assertEqual((stream.getframerate(), stream.getnchannels(), stream.getsampwidth()), (16000, 1, 2))
                self.assertAlmostEqual(stream.getnframes() / 16000, 1, places=2)
            self.assertEqual(hashlib.sha256(original.read_bytes()).hexdigest(), before)
