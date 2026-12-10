#!/usr/bin/env python3
"""Имена спикеров: комната Zoom не человек, Лисин остаётся Лисиным."""
import os
import sys
import unittest
from unittest.mock import patch
import re

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)

import transcribe  # noqa: E402 — shipped entry


class NamingTests(unittest.TestCase):
    def test_zoom_room_title_is_not_a_speaker(self):
        title = "Конференция Zoom Владимир Новиков/ Claude Monet"
        self.assertTrue(transcribe.is_generic_meeting_title(title))
        self.assertIsNone(transcribe.remote_name(title))
        self.assertIsNone(transcribe.counterpart_name(title))
        self.assertTrue(transcribe.is_banned_speaker("Claude Monet"))
        self.assertNotEqual(transcribe.sanitize_speaker("Claude Monet"), "Claude Monet")

    def test_impromptu_zoom_meeting_rejected(self):
        title = "Impromptu Zoom Meeting"
        self.assertTrue(transcribe.is_generic_meeting_title(title))
        self.assertIsNone(transcribe.remote_name(title))
        self.assertIsNone(transcribe.counterpart_name(title, attendees=None))
        self.assertTrue(transcribe.is_banned_speaker("Impromptu"))
        self.assertTrue(transcribe.is_banned_speaker("Impromptu Zoom Meeting"))

    def test_lisin_two_person_calendar_title(self):
        title = "18:00 Vladimir Novikov and Valeriy Lisin"
        self.assertFalse(transcribe.is_generic_meeting_title(title))
        self.assertEqual(transcribe.remote_name(title), "Valeriy Lisin")
        self.assertEqual(transcribe.counterpart_name(title), "Valeriy Lisin")

    def test_hannah_paren_form(self):
        title = "Sync (Hanna Krasouskaya) (Владимир Новиков)"
        self.assertEqual(transcribe.remote_name(title), "Hanna Krasouskaya")

    def test_petrov_from_attendees(self):
        title = "Конференция Zoom Владимир Новиков/ Claude Monet"
        attendees = [
            {"displayName": "Andrey Petrov", "email": "person@example.invalid"},
            {"displayName": "Владимир Новиков", "self": True},
        ]
        got = transcribe.counterpart_name(title, attendees=attendees)
        self.assertIsNotNone(got)
        self.assertNotIn("Claude Monet", got)
        self.assertNotEqual(got, "Собеседник")
        self.assertRegex(got, r"(Andrey|Андрей|Petrov|Петров|Петров)")

    def test_petrov_from_transcript_not_sobesednik(self):
        title = "Конференция Zoom Владимир Новиков/ Claude Monet"
        text = (
            "Собеседник: давай по арт-модулю. "
            "Андрей Петров уточняет слоты мастермайнда."
        )
        with patch("pipeline.NAME_ALIASES", [(re.compile(r"Андрей Петров", re.I), "Андрей Петров")]):
            got = transcribe.counterpart_name(title, attendees=None, transcript_text=text)
        self.assertIsNotNone(got)
        self.assertNotEqual(got, "Собеседник")
        self.assertNotEqual(got, "Claude Monet")
        self.assertRegex(got, r"(Андрей|Andrey).*(Петров|Petrov)|Петров")

    def test_vladimir_stays_vladimir(self):
        self.assertEqual(transcribe.sanitize_speaker("Владимир"), "Владимир")
        self.assertTrue(transcribe.is_local_speaker("Владимир"))


if __name__ == "__main__":
    unittest.main()
