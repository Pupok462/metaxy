"""Machine-local personalization remains optional and outside Git."""
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import pipeline


class PersonalizationTests(unittest.TestCase):
    def test_explicit_optional_path(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'personalization.json'
            expected = {'pipeline_terms': ['ExampleTerm'], 'name_aliases': []}
            path.write_text(json.dumps(expected))
            with patch.dict(os.environ, {'MT_PERSONALIZATION': str(path)}):
                self.assertEqual(pipeline.load_personalization(), expected)
            path.write_text('broken')
            with patch.dict(os.environ, {'MT_PERSONALIZATION': str(path)}):
                self.assertEqual(pipeline.load_personalization(), {})

    def test_missing_and_wrong_shape_are_optional(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'absent.json'
            with patch.dict(os.environ, {'MT_PERSONALIZATION': str(path)}):
                self.assertEqual(pipeline.load_personalization(), {})
                path.write_text('[]')
                self.assertEqual(pipeline.load_personalization(), {})


if __name__ == '__main__':
    unittest.main()
