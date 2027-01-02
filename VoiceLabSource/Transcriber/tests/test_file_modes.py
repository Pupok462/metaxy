"""Dropped-file modes: cues, subtitles, translation contract, dub placement and mixing."""
import array
import json
import math
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import wave

import file_modes as fm
from llm_backends import BackendClient


def require_ffmpeg(test):
    try:
        fm._ffmpeg()
    except FileNotFoundError:
        test.skipTest("optional FFmpeg is not installed")


def tone(seconds, rate=fm.RATE, value=4000):
    return array.array("h", [value if (i // 40) % 2 else -value for i in range(int(seconds * rate))])


class SpeechHTTPTests(unittest.TestCase):
    def setUp(self):
        self.received = []
        received = self.received

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def do_POST(self):
                received.append((self.path, dict(self.headers)))
                self.rfile.read(int(self.headers.get("Content-Length", "0")))
                if self.path in ("/redirect/302", "/redirect/307"):
                    self.send_response(int(self.path.rsplit("/", 1)[1]))
                    self.send_header("Location", self.server.redirect_url)
                    self.end_headers()
                else:
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(b"synthetic-audio")

            def do_GET(self):
                received.append((self.path, dict(self.headers)))
                self.send_response(200)
                self.end_headers()

        self.servers = [ThreadingHTTPServer(("127.0.0.1", 0), Handler) for _ in range(2)]
        self.servers[0].redirect_url = f"http://127.0.0.1:{self.servers[1].server_port}/destination"
        self.threads = [threading.Thread(target=server.serve_forever, daemon=True) for server in self.servers]
        for thread in self.threads:
            thread.start()
        self.base = f"http://127.0.0.1:{self.servers[0].server_port}"

    def tearDown(self):
        for server in self.servers:
            server.shutdown()
            server.server_close()
        for thread in self.threads:
            thread.join()

    def test_successful_post_returns_audio(self):
        result = fm._post(self.base + "/ok", {"text": "fixture"}, {"Authorization": "Bearer synthetic"})
        self.assertEqual(result, b"synthetic-audio")
        self.assertEqual([path for path, _ in self.received], ["/ok"])

    def test_oversized_speech_response_fails(self):
        with patch.object(fm, "_MAX_TTS_RESPONSE_BYTES", 8):
            with self.assertRaises(fm.FileModeError):
                fm._post(self.base + "/ok", {"text": "fixture"}, {})

    def test_redirect_does_not_forward_credentials(self):
        for status in (302, 307):
            for header in ("Authorization", "xi-api-key"):
              with self.subTest(status=status, header=header):
                self.received.clear()
                with self.assertRaises(fm.FileModeError):
                    fm._post(self.base + f"/redirect/{status}", {"text": "fixture"}, {header: "synthetic-secret"})
                self.assertEqual([path for path, _ in self.received], [f"/redirect/{status}"])


class CueTests(unittest.TestCase):
    def test_join_sentences_uses_spacing_at_the_chunk_boundary(self):
        for first, second, expected in (
            ("今天", "晴天", "今天晴天"),
            ("今日", "は晴れ。", "今日は晴れ。"),
            ("コン", "ピュータ", "コンピュータ"),
            ("姓は𠮷", "田。", "姓は𠮷田。"),
            ("姓は", "𠮷田。", "姓は𠮷田。"),
            ("丽", "字", "丽字"),
            ("Meet", "𠮷田", "Meet 𠮷田"),
            ("👍", "吉田", "👍 吉田"),
            ("Meet", "東京", "Meet 東京"),
            ("東京", "Meet", "東京 Meet"),
            ("내일", "만나요", "내일 만나요"),
        ):
            with self.subTest(first=first, second=second):
                segments = [
                    {"speaker_id": "p1", "start_ms": 100, "end_ms": 1000, "text": first,
                     "spans": [], "words": [{"text": first, "start_ms": 100, "end_ms": 1000}]},
                    {"speaker_id": "p1", "start_ms": 1100, "end_ms": 1800, "text": second,
                     "spans": [], "words": [{"text": second, "start_ms": 1100, "end_ms": 1800}]},
                ]
                joined, = fm.join_sentences(segments)
                self.assertEqual(joined["text"], expected)
                self.assertEqual((joined["start_ms"], joined["end_ms"]), (100, 1800))
                self.assertEqual(joined["spans"], [(100, 1000), (1100, 1800)])
                self.assertEqual(joined["words"], segments[0]["words"] + segments[1]["words"])

    def test_leading_cjk_sentence_stop_does_not_cross_speakers_or_a_long_pause(self):
        first = {"speaker_id": "p1", "start_ms": 100, "end_ms": 1000, "text": "今日は晴れ", "spans": []}
        second = {"speaker_id": "p1", "start_ms": 1000, "end_ms": 3500, "text": "。明日は雨です。", "spans": []}
        for following in (dict(second, speaker_id="p2"), dict(second, start_ms=2501)):
            with self.subTest(following=following):
                self.assertEqual([row["text"] for row in fm.join_sentences([first, following])],
                                 [first["text"], following["text"]])

    def test_unspaced_joins_preserve_file_cue_width(self):
        quote = "日" * (fm.MAX_CUE_CHARS // 2 - len("「はい」")) + "「はい」"
        variant = "日" * (fm.MAX_CUE_CHARS // 2 - len("葛\U000e0100")) + "葛\U000e0100"
        tail = "と" * (fm.MAX_CUE_CHARS - len(quote))
        for first, second, needs_split in (
            ("「はい。」", "と言った。", False),
            (quote, tail, False),
            (quote, tail + "。", True),
            (variant, tail, False),
            (variant, tail + "。", True),
        ):
            with self.subTest(first=first, second=second):
                segments = [
                    {"id": "s1", "speaker_id": "p1", "start_ms": 0, "end_ms": 1000,
                     "text": first, "spans": []},
                    {"id": "s2", "speaker_id": "p1", "start_ms": 1000, "end_ms": 2000,
                     "text": second, "spans": []},
                ]
                joined, = fm.join_sentences(segments)
                self.assertEqual(joined["text"], first + second)
                self.assertEqual(joined["spans"], [(0, 1000), (1000, 2000)])

                cues = fm.make_cues([joined])

                if needs_split:
                    self.assertEqual(joined["cue_text"], first + " " + second)
                    self.assertEqual([cue["text"] for cue in cues], [first, second])
                    self.assertLessEqual(cues[0]["end_ms"], cues[1]["start_ms"])
                else:
                    self.assertNotIn("cue_text", joined)
                    self.assertEqual([cue["text"] for cue in cues], [first + second])
                self.assertTrue(all(len(cue["text"]) <= fm.MAX_CUE_CHARS for cue in cues))
                self.assertEqual((cues[0]["start_ms"], cues[-1]["end_ms"]), (0, 2000))

    def test_join_sentences_unions_only_overlapping_spans(self):
        segments = [
            {"id": "s1", "speaker_id": "p1", "start_ms": 1000, "end_ms": 3000,
             "text": "Check", "spans": [(1000, 3000)],
             "words": [{"text": "Check", "start_ms": 1000, "end_ms": 1300}]},
            {"id": "s2", "speaker_id": "p1", "start_ms": 1500, "end_ms": 1800,
             "text": "the", "spans": [(1500, 1800)],
             "words": [{"text": "the", "start_ms": 1500, "end_ms": 1800}]},
            {"id": "s3", "speaker_id": "p1", "start_ms": 2000, "end_ms": 7000,
             "text": "draft agenda.", "spans": [(2000, 4000), (4000, 5000), (6000, 7000)],
             "words": [{"text": "draft", "start_ms": 4200, "end_ms": 4600},
                       {"text": "agenda.", "start_ms": 6000, "end_ms": 6800}]},
        ]

        joined, = fm.join_sentences(segments)

        self.assertEqual(joined["spans"], [(1000, 4000), (4000, 5000), (6000, 7000)])
        self.assertEqual(segments[0]["spans"], [(1000, 3000)])
        phrases, counts = fm.captioning.make_phrases([joined])
        self.assertEqual(counts["measured_words"], 4)
        word_times = [(w["start_ms"], w["end_ms"]) for p in phrases for w in p["words"]]
        self.assertEqual(word_times, [(1000, 1300), (1500, 1800), (4200, 4600), (6000, 6800)])
        phrases, counts = fm.captioning.make_phrases([dict(joined, words=[])])
        self.assertEqual(counts["estimated_words"], 4)
        word_times = [(w["start_ms"], w["end_ms"]) for p in phrases for w in p["words"]]
        self.assertTrue(all(end <= 5000 or start >= 6000 for start, end in word_times))

    def test_unspaced_joins_keep_long_cues_splittable(self):
        chunk = "今日は晴れていて風が穏やかです"
        for prefix in ("", "Metaxy "):
            with self.subTest(prefix=prefix):
                suffix = " Meet" if prefix else ""
                fragments = [prefix + chunk] + [chunk] * 12 + ([suffix.strip()] if suffix else [])
                segments = [
                    {"id": f"s-{i}", "speaker_id": "p1", "start_ms": i * 1500, "end_ms": (i + 1) * 1500,
                     "text": text, "spans": []}
                    for i, text in enumerate(fragments)
                ]
                joined, = fm.join_sentences(segments)
                self.assertEqual(joined["spans"], [(s["start_ms"], s["end_ms"]) for s in segments])
                source, _ = fm.captioning.make_phrases([joined])
                self.assertEqual("".join(phrase["text"] for phrase in source), prefix + chunk * 13 + suffix)
                cues = fm.make_cues([joined])
                self.assertEqual([cue["text"] for cue in cues], [prefix + chunk * 5, chunk * 5, chunk * 3 + suffix])
                self.assertTrue(all(len(cue["text"]) <= fm.MAX_CUE_CHARS for cue in cues))
                self.assertEqual((cues[0]["start_ms"], cues[-1]["end_ms"]), (0, len(fragments) * 1500))
                self.assertTrue(all(a["end_ms"] <= b["start_ms"] for a, b in zip(cues, cues[1:])))

    def test_unspaced_join_measures_only_the_boundary_tokens(self):
        for prefix in ("", "Metaxy "):
            for extra in (0, 1):
                with self.subTest(prefix=prefix, extra=extra):
                    first = prefix + "日" * 42
                    second = "本" * (42 + extra)
                    segments = [
                        {"speaker_id": "p1", "start_ms": 0, "end_ms": 1000, "text": first, "spans": []},
                        {"speaker_id": "p1", "start_ms": 1000, "end_ms": 2000, "text": second, "spans": []},
                    ]
                    joined, = fm.join_sentences(segments)
                    self.assertEqual(joined["text"], first + second)
                    if extra:
                        self.assertEqual(joined["cue_text"], first + " " + second)
                    else:
                        self.assertNotIn("cue_text", joined)

    def test_unspaced_cjk_sentences_split_into_timed_groups(self):
        for terminal in ("。", "｡", "！", "？"):
            with self.subTest(terminal=terminal):
                first = ("今日は駅前の図書館で新しい本を三冊借りました！"
                         "帰る前に明日使う資料を忘れずに確認しました") + terminal
                second = ("明日の朝は近所の公園を散歩してみませんか。"
                          "夕方には友達と駅の近くで一緒に晩ご飯を食べよう！")
                segment = {"id": "s1", "speaker_id": "p1", "start_ms": 100, "end_ms": 12100,
                           "text": first + second, "spans": [(100, 4100), (8100, 12100)]}

                cues = fm.make_cues([segment])

                self.assertTrue(all(len(cue["text"]) <= fm.MAX_CUE_CHARS for cue in cues))
                self.assertEqual([cue["text"] for cue in cues], [first, second])
                self.assertEqual([(cue["start_ms"], cue["end_ms"]) for cue in cues], segment["spans"])

    def test_internal_cjk_sentence_boundary_keeps_recognizer_fragments_unspaced(self):
        sentence = "今日は晴れていました。"
        for character in ("吉", "𠮷"):
            name = character + "日" * 60
            prefix = "本" * 20
            for first, second, expected in (
                (sentence + name, prefix, [sentence, name + prefix]),
                (prefix, sentence + name, [prefix + sentence, name]),
            ):
                with self.subTest(character=character, boundary_in="left" if first.startswith(sentence) else "right"):
                    segments = [
                        {"id": "s1", "speaker_id": "p1", "start_ms": 0, "end_ms": 4000,
                         "text": first, "spans": []},
                        {"id": "s2", "speaker_id": "p1", "start_ms": 4000, "end_ms": 6000,
                         "text": second, "spans": []},
                    ]

                    joined, = fm.join_sentences(segments)
                    cues = fm.make_cues([joined])

                    self.assertEqual(joined["text"], first + second)
                    self.assertNotIn("cue_text", joined)
                    self.assertEqual([cue["text"] for cue in cues], expected)

    def test_fragment_joins_respect_sentence_boundaries_before_corner_quotes(self):
        sentence = "今日は駅前の図書館で借りた本を読みました。"
        quote_start = "𠮷" + "本" * 42
        quote_end = "日" * 38 + "。"
        quote = quote_start + quote_end
        short_quote = quote_start + quote_end[2:]
        for label, fragments, expected, hint in (
            ("single", (sentence + "「", quote + "」"), sentence + "「" + quote + "」", None),
            ("double", (sentence + "『", quote + "』"), sentence + "『" + quote + "』", None),
            ("nested", (sentence + "「", "『" + short_quote + "』」"), sentence + "「『" + short_quote + "』」", None),
            ("left", (sentence + "「" + quote_start, "日" * 10 + "。」"),
             sentence + "「" + quote_start + "日" * 10 + "。」", None),
            ("right", ("本" * 20, sentence + "「" + quote + "」"),
             "本" * 20 + sentence + "「" + quote + "」", None),
            ("long", (sentence + "「", quote_start, "日" + quote_end + "」"),
             sentence + "「" + quote_start + "日" + quote_end + "」",
             sentence + "「" + quote_start + " " + "日" + quote_end + "」"),
            ("mid_sentence", ("彼は「", "明日は晴れと答えた」"), "彼は「 明日は晴れと答えた」", None),
            ("latin", (sentence + "「", "OpenAI」と読みました。"), sentence + "「 OpenAI」と読みました。", None),
        ):
            with self.subTest(case=label):
                segments = [
                    {"id": f"s{i}", "speaker_id": "p1", "start_ms": i * 4000,
                     "end_ms": (i + 1) * 4000, "text": text, "spans": []}
                    for i, text in enumerate(fragments)
                ]

                joined, = fm.join_sentences(segments)

                self.assertEqual(joined["text"], expected)
                self.assertEqual(joined.get("cue_text"), hint)
                cues = fm.make_cues([joined])
                self.assertTrue(all(len(cue["text"]) <= fm.MAX_CUE_CHARS for cue in cues))
                if label in ("single", "double", "nested", "left", "right", "long"):
                    source_end = expected.index("。") + 1
                    self.assertEqual(cues[0]["text"], expected[:source_end])
                    self.assertIn(cues[1]["text"][0], "「『")
                    self.assertEqual("".join(cue["text"] for cue in cues), expected)

    def test_short_quoted_cjk_sentence_boundary_keeps_unspaced_text(self):
        text = "田中さんは答えた。「明日は晴れます。」"
        segment = {"id": "s1", "speaker_id": "p1", "start_ms": 1000, "end_ms": 5000,
                   "text": text, "spans": [(1000, 5000)]}

        cue, = fm.make_cues([segment])

        self.assertEqual(cue["text"], text)
        self.assertEqual((cue["start_ms"], cue["end_ms"]), (1000, 5000))

    def test_cjk_sentence_boundary_keeps_existing_spaces(self):
        for separator in (" ", "\u3000"):
            with self.subTest(separator=separator):
                text = "Metaxy を開きました。" + separator + "設定を確認しました。これで準備できました。"
                segment = {"id": "s1", "speaker_id": "p1", "start_ms": 0, "end_ms": 3000,
                           "text": text, "spans": [(0, 3000)]}

                cue, = fm.make_cues([segment])

                self.assertEqual(cue["text"], text)

    def test_long_segment_splits_by_voiced_spans(self):
        text = "Первое предложение довольно короткое. " + "Второе предложение заметно длиннее и содержит много слов подряд, " * 3 + "конец."
        segment = {"id": "s-1", "start_ms": 0, "end_ms": 60000, "speaker_id": "a", "text": text,
                   "spans": [(0, 4000), (50000, 60000)]}
        cues = fm.make_cues([segment])
        self.assertGreater(len(cues), 2)
        self.assertTrue(all(len(c["text"]) <= fm.MAX_CUE_CHARS for c in cues))
        # Silence between 4 s and 50 s carries no text.
        self.assertFalse(any(5000 < c["start_ms"] < 49000 for c in cues))
        self.assertEqual(" ".join(c["text"] for c in cues).split(), text.split())
        self.assertTrue(all(a["end_ms"] <= b["start_ms"] for a, b in zip(cues, cues[1:])))

    def test_cue_start_skips_pause_at_span_boundary(self):
        equal_text = ("Synthetic sentence ending with the first marker A. "
                      "Synthetic sentence ending with the first marker B.")
        unequal_text = ("This first sentence marks the first cue. "
                        "The second sentence starts after a pause in the recording.")
        cases = [
            ("gap", equal_text, [(100, 1100), (2600, 3600)]),
            ("contiguous", equal_text, [(100, 1100), (1100, 2100)]),
            # The first piece weighs 41/100; multiplying by 2400 rounds below 984.
            ("fractional boundary", unequal_text, [(100, 1084), (1800, 1800), (2600, 4016)]),
        ]
        for label, text, spans in cases:
            with self.subTest(label=label):
                first, second = spans[0], spans[-1]
                segment = {"id": "s-1", "start_ms": first[0], "end_ms": second[1], "speaker_id": "a",
                           "text": text, "spans": spans}
                cues = fm.make_cues([segment])
                self.assertEqual([(cue["start_ms"], cue["end_ms"]) for cue in cues], [first, second])
                clips = {cue["id"]: tone(0.25) for cue in cues}
                _, placement = fm.place(cues, clips, second[1])
                self.assertEqual([clip["start_ms"] for clip in placement], [first[0], second[0]])

    def test_srt_and_vtt_format(self):
        cues = [{"id": "x", "start_ms": 3723004, "end_ms": 3724500, "speaker_id": "a", "text": "hi"}]
        self.assertEqual(fm.srt(cues, {"x": "Привет"}), "1\n01:02:03,004 --> 01:02:04,500\nПривет\n")
        self.assertTrue(fm.vtt(cues, {"x": "Привет"}).startswith("WEBVTT\n\n01:02:03.004 --> 01:02:04.500\nПривет"))

    def test_caption_exports_skip_only_cues_that_collapse_at_output_precision(self):
        segments = [
            {"start_ms": 0, "end_ms": 2501, "speaker_id": "p1", "text": "Go. Now"},
            {"start_ms": 1000, "end_ms": 1800, "speaker_id": "p2", "text": "Yes"},
            {"start_ms": 2600, "end_ms": 2601, "speaker_id": "p3", "text": "OK"},
        ]
        for offset, middle, resume in (
                (0, [], "00:00:01.000"),
                (0.25, [("00:00:01.000", "00:00:01.001", "Yes")], "00:00:01.001")):
            with self.subTest(offset=offset), tempfile.TemporaryDirectory() as directory:
                materials = Path(directory)
                fm.write_captions(materials, segments, "en", (1080, 1920), False, [], offset_ms=offset)
                expected = [
                    ("00:00:00.000", "00:00:01.000", "Go."),
                    *middle,
                    (resume, "00:00:02.501", "Now"),
                    ("00:00:02.600", "00:00:02.601", "OK"),
                ]
                blocks = [f"{start} --> {end}\n{caption}\n" for start, end, caption in expected]
                self.assertEqual((materials / "Субтитры.en.vtt").read_text(encoding="utf-8"),
                                 "WEBVTT\n\n" + "\n".join(blocks))
                blocks = [f"{index}\n{start.replace('.', ',')} --> {end.replace('.', ',')}\n{caption}\n"
                          for index, (start, end, caption) in enumerate(expected, 1)]
                self.assertEqual((materials / "Субтитры.en.srt").read_text(encoding="utf-8"), "\n".join(blocks))

    def test_webvtt_escapes_literal_caption_text(self):
        cues = [{"id": "x", "start_ms": 0, "end_ms": 1200}]
        text = '<i>word</i> &amp; & -->\n«Привет», "мир"'
        texts = {"x": text}
        self.assertEqual(
            fm.vtt(cues, texts),
            "WEBVTT\n\n00:00:00.000 --> 00:00:01.200\n"
            '&lt;i&gt;word&lt;/i&gt; &amp;amp; &amp; --&gt;\n«Привет», "мир"\n',
        )
        self.assertEqual(texts, {"x": text})
        self.assertEqual(fm.srt(cues, texts), f"1\n00:00:00,000 --> 00:00:01,200\n{text}\n")

    def test_translated_captions_preserve_source_gaps_but_dub_uses_placed_clock(self):
        import captioning
        segment = {"id": "s-1", "start_ms": 0, "end_ms": 6000, "speaker_id": "a", "text": "Один два три четыре пять шесть",
                   "spans": [(0, 1000), (5000, 6000)]}
        cues = fm.make_cues([segment])
        texts = {c['id']: c['text'] for c in cues}
        rows = fm.caption_segments(cues, texts)
        phrases, _ = captioning.make_phrases(rows)
        self.assertTrue(all(p['end_ms'] <= 1000 or p['start_ms'] >= 5000 for p in phrases))
        timing = [dict(c, start_ms=2000, end_ms=3000) for c in cues]
        placed = fm.caption_segments(cues, texts, timing)
        phrases, _ = captioning.make_phrases(placed)
        self.assertTrue(all(2000 <= p['start_ms'] < p['end_ms'] <= 3000 for p in phrases))

    def test_job_validation(self):
        self.assertIsNone(fm.read_job(Path(tempfile.gettempdir()) / "missing-session"))
        with self.assertRaises(fm.FileModeError):
            fm.validate_job({"schema_version": 1, "modes": ["dub"]})
        with self.assertRaises(fm.FileModeError):
            fm.validate_job({"schema_version": 1, "modes": ["explode"]})
        job = fm.validate_job({"schema_version": 1, "modes": ["subtitles", "translate"], "target_language": "en",
                               "subtitles": {"language": "source"}})
        self.assertEqual(job["modes"], ["translate", "subtitles"])
        self.assertEqual(job["voice"]["provider"], "auto")
        # Source-language subtitles need no target language.
        fm.validate_job({"schema_version": 1, "modes": ["subtitles"], "subtitles": {"language": "source"}})

    def test_malformed_nested_options_report_a_job_error(self):
        for field in ("subtitles", "mix", "translation", "voice"):
            with self.subTest(field=field), self.assertRaises(fm.FileModeError):
                fm.validate_job({"schema_version": 1, "modes": ["subtitles"], field: ["invalid"]})

    def test_place_never_overlaps_and_speeds_up(self):
        require_ffmpeg(self)
        cues = [{"id": "a", "start_ms": 0}, {"id": "b", "start_ms": 1000}]
        source_frames = 3 * fm.RATE + 1
        total_ms = source_frames * 1000 / fm.RATE
        track, report = fm.place(cues, {"a": tone(2.0), "b": tone(0.5)}, total_ms)
        self.assertGreater(report[0]["speedup"], 1.5)
        self.assertGreaterEqual(report[1]["late_ms"], 0)
        self.assertEqual(len(track), source_frames)
        self.assertEqual(report[0]["start_ms"], 0)
        self.assertLessEqual(report[0]["end_ms"], report[1]["start_ms"])
        self.assertAlmostEqual(report[1]["end_ms"] - report[1]["start_ms"], 500)

    def test_place_keeps_speech_past_the_source_end(self):
        clip = tone(0.25)
        track, report = fm.place([{"id": "a", "start_ms": 900}], {"a": clip}, 1000)
        start_frame = 900 * fm.RATE // 1000
        self.assertEqual(len(track), start_frame + len(clip))
        self.assertEqual(track[start_frame:], clip)
        self.assertEqual(report[0]["end_ms"], 1150)


class MixTests(unittest.TestCase):
    def test_trim_silence_keeps_padding_around_detectable_audio(self):
        speech = tone(0.5)
        padded = tone(0.2, value=0) + speech + tone(0.2, value=0)

        self.assertEqual(fm.trim_silence(padded), tone(0.02, value=0) + speech + tone(0.05, value=0))

    def test_mix_preserves_the_audible_tail_of_either_input(self):
        require_ffmpeg(self)
        with tempfile.TemporaryDirectory() as folder:
            short = Path(folder) / "short.wav"
            long = Path(folder) / "long.wav"
            target = Path(folder) / "mixed.m4a"
            fm.write_wav(short, tone(2.0))
            fm.write_wav(long, tone(3.5, value=0) + tone(0.5))
            for original, voice in ((long, short), (short, long)):
                with self.subTest(longer_input="original" if original == long else "voice"):
                    fm.mix_dub(original, voice, target, 0.5, video=False)
                    samples = fm.to_pcm(target)
                    self.assertAlmostEqual(len(samples) / fm.RATE, 4.0, delta=0.05)
                    tail = samples[int(3.6 * fm.RATE):int(3.9 * fm.RATE)]
                    self.assertGreater(max(map(abs, tail)), 1000)


class TranslationContractTests(unittest.TestCase):
    source = "Проверка диктовки. Завтра обсудим план."

    def test_resume_after_interrupted_translation(self):
        import asyncio
        cues = [{"id": str(i)} for i in range(35)]
        batches = []
        async def translate(batch, *args):
            batches.append(batch[0]["id"])
            if len(batches) == 2:
                raise fm.FileModeError("interrupted")
            return {cue["id"]: "done" for cue in batch}
        with tempfile.TemporaryDirectory() as folder:
            args = (cues, {}, {}, None, lambda *_: None, translate, Path(folder) / "cache.json")
            with self.assertRaises(fm.FileModeError):
                asyncio.run(fm.translate_in_order(*args))
            self.assertEqual(len(asyncio.run(fm.translate_in_order(*args))), 35)
            self.assertEqual(batches, ["0", "16", "16", "32"])

    def test_preserves_opening_and_remaining_translation(self):
        answer = {"parts": [{"source": "Проверка диктовки.", "translation": "Dictation check."},
                             {"source": "Завтра обсудим план.", "translation": "Tomorrow we'll discuss the plan."}]}
        self.assertEqual(fm.translation_text(json.dumps(answer), self.source),
                         "Dictation check. Tomorrow we'll discuss the plan.")

    def test_translation_keeps_mixed_script_and_internal_spaces(self):
        parts = [{"source": "First", "translation": "読み方 A B は、"},
                 {"source": " and second.", "translation": "Metaxy"}]
        answer = json.dumps({"parts": parts})
        self.assertEqual(fm.translation_text(answer, "First and second.", target_language="ja"),
                         "読み方 A B は、 Metaxy")
        with self.assertRaises(ValueError):
            fm.translation_text(answer, "First and third.", target_language="ja")

    def test_translation_joins_decomposed_kana_and_supplementary_han(self):
        for language, first, second in (("ja", "カ\u3099", "ラス"), ("ja", "ｶﾞ", "ﾗｽ"), ("zh", "𠮷", "地")):
            with self.subTest(language=language, first=first):
                answer = json.dumps({"parts": [{"source": "First", "translation": first},
                                                {"source": " and second.", "translation": second}]})
                self.assertEqual(fm.translation_text(answer, "First and second.", target_language=language),
                                 first + second)

    def test_translation_classifies_the_base_before_a_variation_selector(self):
        for language, first, second, separator in (
            ("ja", "葛\ufe00", "飾。", ""),
            ("ja", "葛\U000e0100", "飾。", ""),
            ("zh-Hans", "𠮷\U000e0100", "田。", ""),
            ("ja", "☕\ufe0f", "です。", " "),
            ("ja", "葛\U000e0100", "Metaxy", " "),
            ("ja", "A\ufe00", "です。", " "),
            ("ja", "。\ufe00", "次。", " "),
            ("ja", "\ufe00", "次。", " "),
            ("en", "葛\U000e0100", "飾。", " "),
        ):
            with self.subTest(language=language, first=first, second=second):
                answer = json.dumps({"parts": [{"source": "First", "translation": first},
                                                {"source": " and second.", "translation": second}]})
                self.assertEqual(fm.translation_text(answer, "First and second.", target_language=language),
                                 first + separator + second)

    def test_rejects_missing_reordered_or_changed_source(self):
        for source in ("Завтра обсудим план.", "Завтра обсудим план. Проверка диктовки.",
                       "Проверка. Завтра обсудим план."):
            with self.subTest(source=source), self.assertRaises(ValueError):
                fm.translation_text(json.dumps({"parts": [{"source": source, "translation": "Translation."}]}), self.source)

    def test_rejects_missing_and_empty_parts(self):
        for value in ({}, {"parts": []}, {"parts": [None]},
                      {"parts": [{"source": self.source, "translation": ""}]}):
            with self.subTest(value=value), self.assertRaises(ValueError):
                fm.translation_text(json.dumps(value), self.source)


class RunTests(unittest.TestCase):
    def setUp(self):
        require_ffmpeg(self)
        self.temp = tempfile.TemporaryDirectory(prefix="file-modes-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        fm.write_wav(self.root / "incoming-original.wav", tone(4.0))
        subprocess.run([fm._ffmpeg(), "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=320x180:r=10",
                        "-i", str(self.root / "incoming-original.wav"), "-shortest", "-c:v", "libx264",
                        "-pix_fmt", "yuv420p", "-c:a", "aac", str(self.root / "original.mp4")], check=True)
        (self.root / "manifest.json").write_text(json.dumps({
            "schema_version": 1, "session_id": "s", "duration_ms": 4000, "incoming_language": "ru",
            "original_import": {"file": "original.mp4", "name": "Клип.mp4"},
            "tracks": [{"id": "incoming-original", "file": "incoming-original.wav"}]}))
        (self.root / "transcript.json").write_text(json.dumps({
            "schema_version": 1, "session_id": "s",
            "speakers": [{"id": "p1", "label": "Собеседник 1"}, {"id": "p2", "label": "Собеседник 2"}],
            "segments": [{"id": "incoming-original-1", "start_ms": 100, "end_ms": 1800, "speaker_id": "p1", "text": "Привет. Как дела?"},
                         {"id": "incoming-original-2", "start_ms": 2200, "end_ms": 3900, "speaker_id": "p2", "text": "Хорошо!"}]},
            ensure_ascii=False))
        self.calls = []

    async def translate(self, cues, job, backend, credentials=None, emit=None):
        self.calls.append(backend["provider"])
        return {c["id"]: "EN " + c["text"] for c in cues}

    def synthesizer(self, job, speakers, references, credentials):
        test = self
        class Fake:
            def __init__(self):
                test.speakers = speakers
            def describe(self):
                return {"provider": "fake"}
            def __call__(self, text, speaker, work):
                return tone(0.6 if speaker == "p1" else 0.4)
        return Fake()

    def job(self, **job):
        (self.root / "file-job.json").write_text(json.dumps(dict({"schema_version": 1}, **job)))

    def _backend_config(self):
        backend = {"type": "local", "provider": "fake", "model": "m", "protocol": "ollama", "base_url": "http://127.0.0.1:1"}
        path = self.root / "processors.json"
        path.write_text(json.dumps({"schema_version": 1, "default_backend": "x", "backends": {"x": backend}}))
        return path

    def run_job(self, aligner=None):
        return fm.run(self.root, translate=self.translate, synthesizer=self.synthesizer,
                      processor_config=self._backend_config(), aligner=aligner)

    def test_no_job_is_a_noop(self):
        self.assertIsNone(fm.run(self.root))
        self.assertFalse((self.root / "Материалы").exists())

    def test_translation_splits_long_cjk_sentences_at_commas(self):
        japanese = (
            "市役所は来月から駅前広場の改修工事を始める予定で、",
            "工事の間も駅を利用する人や周辺の店に来る人が安全に通れるよう、",
            "歩道の一部を時間帯によって閉鎖しながら臨時の通路を設け、",
            "分かりやすい案内板を設置して交通整理の担当者も配置すると発表しました。",
        )
        chinese = (
            "市政府计划从下个月开始改造火车站前的广场，负责施工的工作人员将在白天分阶段关闭部分人行道，"
            "并在施工地点附近设置临时通道和指示标志，",
            "让乘坐火车的旅客和来周边店铺购买日用品的居民都能安全通行。",
        )
        japanese_comma = "工事の間も駅を利用する人や周辺のお店に来る人が安全に通れるように通路の位置と工事の日程を調整し、"
        japanese_tail = "田さんは現場の担当者と一緒に案内板を設置して初めて駅に来る人にも分かりやすく説明する予定です。"
        chinese_comma = "为了让施工期间每天从车站经过的居民和外地旅客都能安全通行工作人员已经反复讨论了临时通道的安排，"
        chinese_tail = "先生还会和现场工作人员一起在车站入口附近设置清晰的指示牌并安排专人向每位有需要的旅客解释新的路线。"
        numbers = "春" * 82 + "二、三日"
        supplementary_numbers = "𠮷" + numbers[1:]
        supplementary_emoji = japanese_comma + "😀" + japanese_tail.replace("人", "𠮷", 1)
        transcript = self.root / "transcript.json"
        received = []

        async def translate(cues, *_):
            received.extend(cues)
            return {cue["id"]: f"Clause {index}" for index, cue in enumerate(cues, 1)}

        self.job(modes=["translate"], target_language="en")
        for label, expected in (
            ("japanese", ("".join(japanese[:3]), japanese[3])),
            ("chinese", chinese),
            ("mixed", ("Metaxy " + "".join(japanese[:2]), "".join(japanese[2:]))),
            ("short", ("駅に着いたら、電話してください。",)),
            ("numbers", (numbers,)),
            ("japanese_bmp_han", (japanese_comma, "吉" + japanese_tail)),
            ("japanese_supplementary_han", (japanese_comma, "𠮷" + japanese_tail)),
            ("chinese_bmp_han", (chinese_comma, "吉" + chinese_tail)),
            ("chinese_supplementary_han", (chinese_comma, "𠮷" + chinese_tail)),
            ("supplementary_numbers", (supplementary_numbers,)),
            ("supplementary_emoji", (supplementary_emoji,)),
        ):
            with self.subTest(case=label):
                received.clear()
                source = "".join(expected)
                transcript.write_text(json.dumps({"session_id": "s", "segments": [
                    {"id": "incoming-original-1", "speaker_id": "p1",
                     "text": source, "start_ms": 1000, "end_ms": 17000}
                ]}), encoding="utf-8")
                produced = fm.run(self.root, translate=translate, processor_config=self._backend_config())
                self.assertEqual(produced, ["Перевод.en.md"])
                self.assertEqual(tuple(cue["text"] for cue in received), expected)
                if label not in ("numbers", "supplementary_numbers", "supplementary_emoji"):
                    self.assertTrue(all(len(cue["text"]) <= fm.MAX_CUE_CHARS for cue in received))
                self.assertEqual((received[0]["start_ms"], received[-1]["end_ms"]), (1000, 17000))
                for left, right in zip(received, received[1:]):
                    self.assertLess(left["start_ms"], left["end_ms"])
                    self.assertEqual(left["end_ms"], right["start_ms"])
                markdown = (self.root / "Материалы" / produced[0]).read_text(encoding="utf-8")
                rows = [line for line in markdown.splitlines() if line.startswith("[")]
                self.assertEqual(len(rows), len(expected))
                self.assertTrue(rows[0].startswith("[00:00:01] "))
                self.assertTrue(rows[-1].endswith(f"Clause {len(expected)}"))

    def test_translation_keeps_sentence_break_before_supplementary_han(self):
        first = ("昨日は駅前の図書館で新しい資料を借りてから、"
                 "会議の準備に必要な書類を担当の先生と一緒に確認しました。")
        clause = "田さんは明日の朝から駅近くの会場に向かい、"
        last = "初めて訪れる参加者のために入り口で案内を担当する予定です。"
        self.job(modes=["translate"], target_language="en", source_language="ja")
        for character in ("吉", "𠮷", "😀"):
            with self.subTest(character=character):
                source = first + character + clause + last
                transcript = {"session_id": "s", "segments": [
                    {"id": "incoming-original-1", "speaker_id": "p1",
                     "text": source, "start_ms": 1000, "end_ms": 17000},
                ]}
                (self.root / "transcript.json").write_text(json.dumps(transcript, ensure_ascii=False), encoding="utf-8")
                received = []

                async def translate(cues, *_):
                    received.extend(cues)
                    return {cue["id"]: f"Clause {index}" for index, cue in enumerate(cues, 1)}

                produced = fm.run(self.root, translate=translate, processor_config=self._backend_config())
                self.assertEqual(produced, ["Перевод.en.md"])
                if character == "😀":
                    expected_text = [first + character + clause, last]
                    boundary, timecode = 12340, "00:00:12"
                else:
                    expected_text = [first, character + clause + last]
                    boundary, timecode = 8922, "00:00:08"
                self.assertEqual([cue["text"] for cue in received], expected_text)
                self.assertEqual([(cue["start_ms"], cue["end_ms"]) for cue in received],
                                 [(1000, boundary), (boundary, 17000)])
                markdown = (self.root / "Материалы" / produced[0]).read_text(encoding="utf-8")
                self.assertIn(f"[{timecode}] **p1:** Clause 2\n", markdown)

    def test_translation_preserves_sentence_boundary_before_corner_quotes(self):
        first = ("昨日は駅前の図書館で新しい資料を借りてから、"
                 "会議の準備に必要な書類を担当の先生と一緒に確認しました。")
        quote = ("𠮷田さんには明日の朝から駅近くの会場に向かっていただき、"
                 "初めて訪れる参加者のために入り口で案内を担当してほしいです。")
        self.job(modes=["translate"], target_language="en", source_language="ja")
        for opening, closing, boundary in (("", "", 8418), ("「", "」", 8286), ("『", "』", 8286)):
            with self.subTest(opening=opening):
                expected = [first, opening + quote + closing]
                transcript = {"session_id": "s", "segments": [
                    {"id": "incoming-original-1", "speaker_id": "p1",
                     "text": "".join(expected), "start_ms": 1000, "end_ms": 17000},
                ]}
                (self.root / "transcript.json").write_text(json.dumps(transcript, ensure_ascii=False), encoding="utf-8")
                received = []

                async def translate(cues, *_):
                    received.extend(cues)
                    return {cue["id"]: f"Sentence {i}" for i, cue in enumerate(cues, 1)}

                produced = fm.run(self.root, translate=translate, processor_config=self._backend_config())

                self.assertEqual(produced, ["Перевод.en.md"])
                self.assertEqual([cue["text"] for cue in received], expected)
                self.assertEqual([(cue["start_ms"], cue["end_ms"]) for cue in received],
                                 [(1000, boundary), (boundary, 17000)])
                markdown = (self.root / "Материалы" / produced[0]).read_text(encoding="utf-8")
                self.assertIn("[00:00:08] **p1:** Sentence 2\n", markdown)

    def test_translation_attaches_leading_cjk_sentence_stop(self):
        long = "今日の議事録を整理します" * 8
        short = "今日の議事録を整理します" * 6
        latin = "PDFの見積書を次回までに確認してください。"
        self.job(modes=["translate"], target_language="en", source_language="ja")
        for first, mark, tail in (
            (long, "。", "その後で確認してください。"),
            (short, "。", latin),
            (short, "。", "2026年の見積書を次回までに確認してください。"),
            (short, "！？", latin),
            ("「" + short, "。」", latin),
            (long, "。", " 次回までに見積書を確認してください。"),
            (long, "。", ""),
        ):
            with self.subTest(mark=mark, tail=tail):
                transcript = {"session_id": "s", "segments": [
                    {"id": "s1", "speaker_id": "p1", "text": first,
                     "start_ms": 1000, "end_ms": 4000},
                    {"id": "s2", "speaker_id": "p1", "text": mark + tail,
                     "start_ms": 4100, "end_ms": 7100},
                ]}
                (self.root / "transcript.json").write_text(json.dumps(transcript, ensure_ascii=False),
                                                          encoding="utf-8")
                received = []

                async def translate(cues, *_):
                    received.extend(cues)
                    return {cue["id"]: f"Sentence {i}" for i, cue in enumerate(cues, 1)}

                self.assertEqual(fm.run(self.root, translate=translate, processor_config=self._backend_config()),
                                 ["Перевод.en.md"])
                expected = [first + mark]
                if tail:
                    expected.append(tail.lstrip())
                self.assertEqual([cue["text"] for cue in received], expected)
                self.assertEqual(received[0]["start_ms"], 1000)
                self.assertEqual(received[-1]["end_ms"], 7100)
                if tail:
                    self.assertLessEqual(received[0]["end_ms"], received[1]["start_ms"])
                _, joined, _ = fm.load_segments(self.root)
                self.assertEqual([row["text"] for row in joined], [first + mark + tail])

    def test_file_translation_keeps_closing_brackets_with_the_preceding_cue(self):
        body = ("駅前の図書館で借りた本を読み終えてから町内会の資料と午後に開かれる会議の"
                "議事録を整理し、参加者全員に明日の集合時間と持ち物を連絡しておきます")
        chinese = "会议资料整理完成后请确认会议参加人员姓名并通知负责人" * 3
        head = "駅で待ち合わせて移動します、"
        near_limit = ("資料を確認して担当者に連絡します" * 5)[:83 - len(head)]
        unbroken = "（" + near_limit + "資料を忘れずに確認しておく"
        tail = "PDFの資料を開いて最後のページを確認してください。"
        spaced_tail = "PDFの議事録を開いて参加者の一覧を確認してください。"
        han_tail = "𠮷田さんに議事録を渡します。"
        cases = [
            ("ja", "（" + body, "。）", han_tail, ["（" + body + "。）", han_tail]),
            ("ja", "「（" + body, "！）」", tail, ["「（" + body + "！）」", tail]),
            ("zh", "【" + chinese, "。】", tail, ["【" + chinese + "。】", tail]),
            ("ja", head + near_limit, "。）", tail, [head, near_limit + "。）", tail]),
            ("ja", head + near_limit, "。）", " " + spaced_tail, [head, near_limit + "。）", spaced_tail]),
            ("ja", unbroken, "。）", tail, [unbroken + "。）", tail]),
            ("ja", "「" + body, "。」", tail, ["「" + body + "。」", tail]),
            ("ja", "別紙参照（外部資料", "。）", "公開済みです。", ["別紙参照（外部資料。）公開済みです。"]),
        ]
        for opening, closing in zip("([｛{［（〈《〔〖〘〚｢", ")]｝}］）〉》〕〗〙〛｣"):
            cases.append(("ja", opening + body, "。" + closing, tail,
                          [opening + body + "。" + closing, tail]))
        for language, first, punctuation, following, expected in cases:
            with self.subTest(language=language, punctuation=punctuation, first_length=len(first),
                              following=following):
                self.job(modes=["translate"], target_language="en", source_language=language)
                transcript = {"session_id": "s", "segments": [
                    {"id": "s1", "speaker_id": "p1", "text": first,
                     "start_ms": 1000, "end_ms": 4000},
                    {"id": "s2", "speaker_id": "p1", "text": punctuation + following,
                     "start_ms": 4100, "end_ms": 7100},
                ]}
                (self.root / "transcript.json").write_text(json.dumps(transcript, ensure_ascii=False),
                                                          encoding="utf-8")
                received = []

                async def translate(cues, *_):
                    received.extend(cues)
                    return {cue["id"]: f"Sentence {i}" for i, cue in enumerate(cues, 1)}

                self.assertEqual(fm.run(self.root, translate=translate, processor_config=self._backend_config()),
                                 ["Перевод.en.md"])
                self.assertEqual([cue["text"] for cue in received], expected)
                self.assertEqual(received[0]["start_ms"], 1000)
                self.assertEqual(received[-1]["end_ms"], 7100)
                self.assertTrue(all(left["end_ms"] <= right["start_ms"]
                                    for left, right in zip(received, received[1:])))
                _, joined, _ = fm.load_segments(self.root)
                self.assertEqual([row["text"] for row in joined], [first + punctuation + following])

    def test_japanese_source_subtitles(self):
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["incoming_language"] = "ja"
        manifest_path.write_text(json.dumps(manifest))
        transcript_path = self.root / "transcript.json"
        transcript = json.loads(transcript_path.read_text())
        self.job(modes=["subtitles"], subtitles={"language": "source"})
        for first, second in (
            ("今日", "は晴れ。"),
            ("葛\U000e0100", "飾です"),
            ("晴れ", "。午後"),
            ("今日は晴れ", "｡"),
            ("葛\U000e0100", "？"),
            ("東京", "！"),
        ):
            with self.subTest(first=ascii(first)):
                transcript["segments"] = [
                    {"id": "incoming-original-1", "start_ms": 100, "end_ms": 1000, "speaker_id": "p1", "text": first},
                    {"id": "incoming-original-2", "start_ms": 1000, "end_ms": 1800, "speaker_id": "p1", "text": second},
                ]
                transcript_path.write_text(json.dumps(transcript, ensure_ascii=False))
                self.run_job()
                materials = self.root / "Материалы"
                for extension, prefix, clocks in (
                    ("srt", "1", "00:00:00,100 --> 00:00:01,800"),
                    ("vtt", "WEBVTT\n", "00:00:00.100 --> 00:00:01.800"),
                ):
                    with self.subTest(format=extension):
                        subtitle = (materials / f"Субтитры.ja.{extension}").read_text()
                        self.assertEqual(subtitle, f"{prefix}\n{clocks}\n{first}{second}\n")

    def test_translated_subtitle_reaches_end_of_nested_overlap(self):
        transcript_path = self.root / "transcript.json"
        transcript = json.loads(transcript_path.read_bytes())
        transcript["segments"] = [
            {"id": "s1", "speaker_id": "p1", "start_ms": 100, "end_ms": 3900, "text": "Check"},
            {"id": "s2", "speaker_id": "p1", "start_ms": 2200, "end_ms": 2700, "text": "the agenda."},
        ]
        transcript_path.write_text(json.dumps(transcript), encoding="utf-8")
        self.job(modes=["subtitles"], subtitles={"language": "target"}, target_language="en")

        self.run_job()

        srt = (self.root / "Материалы" / "Субтитры.en.srt").read_text()
        blocks = [block.splitlines() for block in srt.strip().split("\n\n")]
        self.assertEqual(blocks[0][1].split(" --> ")[0], "00:00:00,100")
        self.assertEqual(blocks[-1][1].split(" --> ")[1], "00:00:03,900")
        self.assertEqual(" ".join(line for block in blocks for line in block[2:]), "EN Check the agenda.")

    def test_translated_subtitles_keep_cjk_sentence_boundaries(self):
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        transcript_path = self.root / "transcript.json"
        transcript = json.loads(transcript_path.read_bytes())
        materials = self.root / "Материалы"
        for language, first, second in (
            ("ja", "今日は晴れ。", "明日も晴れます。"),
            ("ja", "今日は晴れ\uff61", "明日も晴れます\uff61"),
            ("zh", "你好吗？", "我很好。"),
            ("ja", "素晴らしい！", "また会いましょう。"),
            ("en", "Today is sunny.", "Tomorrow is sunny too."),
        ):
            with self.subTest(terminal=first[-1]):
                manifest["incoming_language"] = language
                manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
                transcript["segments"] = [
                    {"id": "s1", "speaker_id": "p1", "start_ms": 100, "end_ms": 1100, "text": first},
                    {"id": "s2", "speaker_id": "p1", "start_ms": 2100, "end_ms": 3100, "text": second},
                ]
                transcript_path.write_text(json.dumps(transcript, ensure_ascii=False), encoding="utf-8")
                self.job(modes=["translate", "subtitles"], source_language=language, target_language="en",
                         subtitles={"language": "target"})

                async def translate(cues, job, backend, credentials, emit):
                    return {cue["id"]: cue["text"].replace(first, "First.").replace(second, "Second.")
                            for cue in cues}

                fm.run(self.root, translate=translate, processor_config=self._backend_config())
                self.assertEqual((materials / "Субтитры.en.srt").read_text(encoding="utf-8"),
                                 "1\n00:00:00,100 --> 00:00:01,100\nFirst.\n\n"
                                 "2\n00:00:02,100 --> 00:00:03,100\nSecond.\n")
                report = json.loads((materials / ".file-modes.json").read_bytes())
                self.assertEqual(report["cues"], 2)

    def test_cjk_translation_exports_join_fragments(self):
        transcript_path = self.root / "transcript.json"
        transcript = json.loads(transcript_path.read_bytes())
        materials = self.root / "Материалы"
        cases = (
            ("ja", "Everyone,", " good morning.", "皆さん、", "おはよう。"),
            ("ja", "He said,", ' "Yes."', "彼は、", "「はい」と言った。"),
            ("ja", 'I read "Kokoro"', " yesterday.", "『こころ』", "を昨日読んだ。"),
            ("ja", "Maybe...", " later.", "たぶん…", "また今度。"),
            ("ja", "Yes", ", I can.", "はい", "、できます。"),
            ("ja", "This is", " the place.", "葛\ufe00", "飾。"),
            ("zh-Hans", "Hello everyone,", " good morning.", "大家好，", "早上好。"),
            ("zh-Hans", "He said:", ' "Yes."', "他说：", "“好的”。"),
            ("zh-Hans", 'I read "Dream of the Red Chamber"', " yesterday.", "我读了《红楼梦》", "就在昨天。"),
            ("zh-Hans", "Maybe...", " later.", "也许……", "下次吧。"),
            ("zh-Hans", "Yes", ", I can.", "好", "，我能。"),
            ("zh-Hans", "This is", " the place.", "𠮷\U000e0100", "田。"),
        )
        for language, source_first, source_second, first, second in cases:
            with self.subTest(language=language, first=first, second=second):
                transcript["segments"] = [{"id": "s1", "speaker_id": "p1", "start_ms": 100, "end_ms": 3100,
                                           "text": source_first + source_second}]
                transcript_path.write_text(json.dumps(transcript), encoding="utf-8")
                self.job(modes=["translate", "subtitles"], target_language=language, subtitles={"language": "target"})
                answer = json.dumps({"parts": [{"source": source_first, "translation": first},
                                                {"source": source_second, "translation": second}]})

                async def generate(_client, _prompt, *, validate, **_):
                    validate(answer)
                    return SimpleNamespace(text=answer)

                with patch.object(BackendClient, "generate", generate):
                    fm.run(self.root, processor_config=self._backend_config())
                with self.subTest(format="markdown"):
                    translation = (materials / f"Перевод.{language}.md").read_text(encoding="utf-8")
                    self.assertIn(first + second, translation)
                for extension in ("srt", "vtt"):
                    with self.subTest(format=extension):
                        captions = (materials / f"Субтитры.{language}.{extension}").read_text(encoding="utf-8")
                        cues = captions.removeprefix("WEBVTT\n\n").strip().split("\n\n")
                        header_lines = 2 if extension == "srt" else 1
                        caption_text = "".join(
                            line for cue in cues for line in cue.splitlines()[header_lines:]
                        )
                        self.assertEqual(caption_text, first + second)

    def test_translation_cache_revises_cjk_joins_only(self):
        _, segments, _ = fm.load_segments(self.root)
        cues = fm.make_cues(segments)
        cache_root = self.root / "processors" / fm.WORK
        cache_root.mkdir(parents=True)
        for language, complete in (("ja", True), ("zh-Hans", False), ("en", True)):
            with self.subTest(language=language):
                self.calls.clear()
                self.job(modes=["translate"], target_language=language)
                backend = fm.translation_backend(fm.read_job(self.root), self._backend_config())
                old_inputs = {"cues": cues, "backend": {k: v for k, v in backend.items() if k != "credential_env"},
                              "target": language, "prompt": fm.PROMPT}
                if language in ("ja", "zh-Hans"):
                    old_inputs["join_revision"] = 1
                old_key = fm._sha(json.dumps(old_inputs, sort_keys=True, ensure_ascii=False).encode())[:24]
                old_cache = cache_root / f"translation-{old_key}.json"
                old_texts = {cue["id"]: "legacy" for cue in cues}
                old_partial = old_cache.with_suffix(".partial")
                old_partial.write_text(json.dumps(old_texts), encoding="utf-8")
                if complete:
                    old_cache.write_text(json.dumps({"target": language, "texts": old_texts}), encoding="utf-8")
                old_files = {file: file.read_bytes() for file in (old_cache, old_partial) if file.exists()}
                existing = set(cache_root.glob("*.json"))
                self.run_job()
                self.assertEqual(self.calls, [] if language == "en" else ["fake"])
                for file, content in old_files.items():
                    self.assertEqual(file.read_bytes(), content)
                translation = self.root / "Материалы" / f"Перевод.{language}.md"
                if language == "en":
                    self.assertIn("legacy", translation.read_text(encoding="utf-8"))
                    continue

                self.assertNotIn("legacy", translation.read_text(encoding="utf-8"))
                current, = set(cache_root.glob("*.json")) - existing
                texts = json.loads(current.read_bytes())["texts"]
                checkpoint = {cues[0]["id"]: "saved with current revision"}
                current.with_suffix(".partial").write_text(json.dumps(checkpoint), encoding="utf-8")
                current.unlink()
                self.run_job()
                self.assertEqual(self.calls, ["fake", "fake"])
                self.assertEqual(json.loads(current.read_bytes())["texts"], texts | checkpoint)

    def test_video_subtitles_and_dub(self):
        self.job(modes=["translate", "subtitles", "dub"], target_language="en", subtitles={"language": "both"})
        produced = self.run_job()
        materials = self.root / "Материалы"
        for name in ("Перевод.en.md", "Субтитры.ru.srt", "Субтитры.en.srt", "Клип · озвучка en.mp4", "Только голос.en.wav"):
            self.assertIn(name, produced)
            self.assertTrue((materials / name).is_file(), name)
        with wave.open(str(materials / "Только голос.en.wav"), "rb") as voice:
            self.assertEqual(voice.getnframes(), 4 * fm.RATE)
        self.assertIn("EN Привет.", (materials / "Субтитры.en.srt").read_text())
        self.assertEqual(self.speakers, ["p1", "p2"])
        # One video only: the subtitles live inside the dubbed file, no separate subtitles mp4.
        self.assertNotIn("Клип · субтитры en.mp4", produced)
        self.assertFalse((materials / "Клип · субтитры en.mp4").exists())
        dubbed = subprocess.run([fm._ffmpeg(), "-hide_banner", "-i", str(materials / "Клип · озвучка en.mp4")],
                                capture_output=True, text=True).stderr
        self.assertIn("Video:", dubbed)
        self.assertIn("Audio:", dubbed)
        self.assertIn("Subtitle: mov_text", dubbed)
        self.assertTrue(json.loads((materials / ".file-modes.json").read_text())["video"])
        # Translation is cached per cues/backend/target: a rerun does not translate again.
        previous = (materials / "Клип · озвучка en.mp4").read_bytes()
        repeated = self.run_job()
        self.assertIn("Клип · озвучка en (2).mp4", repeated)
        self.assertEqual((materials / "Клип · озвучка en.mp4").read_bytes(), previous)
        self.assertEqual(self.calls, ["fake"])
        self.assertTrue((self.root / "original.mp4").is_file())

    def test_video_exports_follow_delayed_first_audio_track(self):
        # A manually imported WAV starts at the first audio frame, while the
        # preserved MP4 has video from zero and also an earlier, default track.
        ffmpeg = fm._ffmpeg()
        original = self.root / "original.mp4"
        subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-y",
                        "-f", "lavfi", "-i", "color=c=black:s=320x180:r=10:d=5",
                        "-itsoffset", "2", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=24000:duration=2",
                        "-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=24000:d=5",
                        "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0", "-c:v", "libx264", "-c:a", "aac",
                        "-disposition:a:0", "0", "-disposition:a:1", "default", str(original)], check=True)
        imported = self.root / "incoming-original.wav"
        subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-y", "-i", str(original), "-map", "0:a:0",
                        "-vn", "-ar", str(fm.RATE), "-ac", "1", "-c:a", "pcm_s16le", str(imported)], check=True)
        self.assertGreater(max(map(abs, fm.read_wav(imported)[:fm.RATE // 10])), 1000)
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        manifest.update(source="manual_import", duration_ms=1000 * len(fm.read_wav(imported)) / fm.RATE)
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        transcript_path = self.root / "transcript.json"
        transcript = json.loads(transcript_path.read_bytes())
        transcript["segments"] = [{"id": "p1-1", "speaker_id": "p1", "text": "Test.", "start_ms": 200, "end_ms": 900,
                                   "words": [{"text": "Test.", "start_ms": 240, "end_ms": 540}]}]
        transcript_path.write_text(json.dumps(transcript), encoding="utf-8")
        materials = self.root / "Материалы"

        def assert_caption_start(text, expected, decimal=","):
            timestamp = text.split(" --> ", 1)[0].splitlines()[-1]
            seconds = float(timestamp.rsplit(":", 1)[-1].replace(decimal, "."))
            self.assertAlmostEqual(seconds, expected, delta=0.07)

        def embedded_captions(video):
            return subprocess.run([ffmpeg, "-v", "error", "-i", str(video), "-map", "0:s:0", "-f", "srt", "-"],
                                  check=True, capture_output=True, text=True).stdout

        self.job(modes=["translate", "subtitles"], source_language="en", target_language="ru",
                 subtitles={"language": "both"})
        self.run_job()
        with self.subTest(export="selectable video subtitles"):
            assert_caption_start((materials / "Субтитры.en.srt").read_text(), 2.197)
            assert_caption_start((materials / "Субтитры.en.vtt").read_text(), 2.197, decimal=".")
            assert_caption_start(embedded_captions(materials / "Клип · субтитры ru.mp4"), 2.157)
            self.assertIn("[00:00:00]", (materials / "Перевод.ru.md").read_text())

        self.job(modes=["subtitles"], source_language="en", subtitles={"language": "source", "burn": True})
        self.run_job()
        with self.subTest(export="burned video subtitles"):
            events = (materials / "Субтитры.en.ass").read_text().split("Dialogue: ", 1)[1]
            self.assertAlmostEqual(float(events.split(",")[1].rsplit(":", 1)[-1]), 2.197, delta=0.07)

        self.job(modes=["translate", "subtitles", "dub"], source_language="en", target_language="ru",
                 subtitles={"language": "both"}, mix={"original_volume": 1})
        self.run_job()
        dubbed = materials / "Клип · озвучка ru.mp4"
        mixed = fm.to_pcm(dubbed)
        with self.subTest(export="dubbed video timing"):
            self.assertLess(max(map(abs, mixed[:fm.RATE])), 100)
            self.assertGreater(max(map(abs, mixed[3 * fm.RATE:4 * fm.RATE])), 1000)
            # Measure the fake voice at 300 Hz separately from the 440 Hz background.
            voice_window = mixed[23 * fm.RATE // 10:24 * fm.RATE // 10]
            cycle = math.tau * 300 / fm.RATE
            in_phase = sum(sample * math.cos(index * cycle) for index, sample in enumerate(voice_window))
            quadrature = sum(sample * math.sin(index * cycle) for index, sample in enumerate(voice_window))
            self.assertGreater(math.hypot(in_phase, quadrature) / len(voice_window), 1000)
            assert_caption_start(embedded_captions(dubbed), 2.157)
            assert_caption_start((materials / "Субтитры.en.srt").read_text(), 2.197)
        with self.subTest(export="standalone voice clock"):
            voice = fm.read_wav(materials / "Только голос.ru.wav")
            self.assertGreater(max(map(abs, voice[fm.RATE // 4:fm.RATE // 2])), 1000)
            self.assertAlmostEqual(len(voice), len(fm.read_wav(imported)), delta=fm.RATE // 100)

    def test_video_exports_skip_attached_cover(self):
        ffmpeg = fm._ffmpeg()
        original = self.root / "original.mp4"
        cover = self.root / "cover.jpg"
        remuxed = self.root / "with-cover.mp4"
        subprocess.run([ffmpeg, "-v", "error", "-f", "lavfi", "-i", "color=red:s=96x96",
                        "-frames:v", "1", "-c:v", "mjpeg", "-update", "1", str(cover)], check=True)
        subprocess.run([ffmpeg, "-v", "error", "-i", str(original), "-i", str(cover),
                        "-map", "0:v", "-map", "0:a", "-map", "1:v", "-c", "copy",
                        "-disposition:v:1", "attached_pic", str(remuxed)], check=True)

        def boxes(data):
            offset = 0
            while offset < len(data):
                size = int.from_bytes(data[offset:offset + 4], "big")
                self.assertGreaterEqual(size, 8)
                end = offset + size
                self.assertLessEqual(end, len(data))
                yield (data[offset + 4:offset + 8], data[offset:end])
                offset = end

        # Register the metadata cover before the regular tracks without changing sample offsets.
        data = remuxed.read_bytes()
        top_level = list(boxes(data))
        movie_index = next(i for i, (kind, _) in enumerate(top_level) if kind == b"moov")
        movie = top_level[movie_index][1]
        children = list(boxes(movie[8:]))
        metadata_index = next(i for i, (kind, _) in enumerate(children) if kind == b"udta")
        metadata = children.pop(metadata_index)
        first_track = next(i for i, (kind, _) in enumerate(children) if kind == b"trak")
        children.insert(first_track, metadata)
        top_level[movie_index] = (b"moov", movie[:8] + b"".join(box for _, box in children))
        reordered = b"".join(box for _, box in top_level)
        self.assertEqual(len(reordered), len(data))
        original.write_bytes(reordered)

        first_video = subprocess.check_output([ffmpeg, "-v", "error", "-i", str(original),
                                               "-map", "0:v:0", "-c:v", "copy", "-frames:v", "1",
                                               "-f", "image2pipe", "-"])
        self.assertEqual(first_video, cover.read_bytes())
        self.assertTrue(fm.has_video(original))
        with self.subTest(mode="subtitle canvas"):
            self.assertEqual(fm.video_size(original), (320, 180))

        for mode, settings in (("subtitles", {"subtitles": {"language": "source"}}),
                               ("dub", {"target_language": "en"})):
            with self.subTest(mode=mode):
                self.job(modes=[mode], **settings)
                exported, = [name for name in self.run_job() if name.endswith(".mp4")]
                video = self.root / "Материалы" / exported
                self.assertTrue(fm.has_video(video), exported)
                self.assertEqual(fm.video_size(video), (320, 180))

    def test_burned_subtitles_keep_first_video_and_optional_first_audio(self):
        ffmpeg = fm._ffmpeg()
        original = self.root / "original.mp4"
        multi = self.root / "multi.mp4"
        subprocess.run([ffmpeg, "-nostdin", "-v", "error",
                        "-f", "lavfi", "-i", "color=blue:s=320x180:r=10:d=4",
                        "-f", "lavfi", "-i", "color=red:s=640x360:r=10:d=4",
                        "-f", "lavfi", "-i", "sine=frequency=440:duration=4",
                        "-f", "lavfi", "-i", "sine=frequency=880:duration=4",
                        "-map", "0:v", "-map", "1:v", "-map", "2:a", "-map", "3:a",
                        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-ac:a:1", "2",
                        "-metadata:s:a:0", "language=rus", "-metadata:s:a:1", "language=deu",
                        "-disposition:v:0", "0", "-disposition:v:1", "default",
                        "-disposition:a:0", "0", "-disposition:a:1", "default", str(multi)], check=True)
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        manifest["source"] = "manual_import"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        self.job(modes=["subtitles"], subtitles={"language": "source", "burn": True})

        for with_audio in (True, False):
            if with_audio:
                original.write_bytes(multi.read_bytes())
            else:
                subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-y", "-i", str(multi),
                                "-map", "0:v", "-c", "copy", str(original)], check=True)
            exported, = [name for name in self.run_job() if name.endswith(".mp4")]
            video = self.root / "Материалы" / exported
            probe = subprocess.run([ffmpeg, "-nostdin", "-hide_banner", "-i", str(video)],
                                   capture_output=True, text=True)
            audio_streams = [line.strip() for line in probe.stderr.splitlines()
                             if line.strip().startswith("Stream #") and ": Audio:" in line]
            pixel = subprocess.check_output([ffmpeg, "-nostdin", "-v", "error", "-i", str(video),
                                             "-map", "0:V:0", "-frames:v", "1", "-vf", "scale=1:1",
                                             "-pix_fmt", "rgb24", "-f", "rawvideo", "-"])
            red, green, blue = pixel
            with self.subTest(with_audio=with_audio, stream="video"):
                self.assertEqual(fm.video_size(video), (320, 180))
                self.assertGreater(blue, max(red, green) + 150)
            with self.subTest(with_audio=with_audio, stream="audio"):
                if with_audio:
                    audio, = audio_streams
                    self.assertIn("(rus): Audio:", audio)
                    self.assertIn("mono", audio)
                else:
                    self.assertEqual(audio_streams, [])

    def test_subtitles_only_video_keeps_separate_mp4(self):
        self.job(modes=["translate", "subtitles"], target_language="en", subtitles={"language": "target"})
        produced = self.run_job()
        self.assertIn("Клип · субтитры en.mp4", produced)

    def _assert_embedded_caption(self, video, text):
        packets = subprocess.check_output(
            [fm._ffmpeg(), "-nostdin", "-v", "error", "-i", str(video), "-map", "0:s:0",
             "-c:s", "copy", "-f", "data", "-"],
        )
        expected = text.encode("utf-8")
        # A leading gap sample has zero length. The only other sample must be
        # the complete literal cue, with no formatting boxes after its text.
        self.assertEqual(packets.removeprefix(b"\x00\x00"), len(expected).to_bytes(2, "big") + expected)

    def test_selectable_mp4_subtitles_preserve_literal_angle_brackets(self):
        caption = "Type <b> &lt; </b>."
        transcript_path = self.root / "transcript.json"
        transcript = json.loads(transcript_path.read_bytes())
        transcript["segments"] = [dict(transcript["segments"][0], text=caption)]
        transcript_path.write_text(json.dumps(transcript), encoding="utf-8")
        self.job(modes=["subtitles"], subtitles={"language": "source"})

        video_name = "Клип · субтитры ru.mp4"
        self.assertCountEqual(self.run_job(), ["Субтитры.ru.srt", "Субтитры.ru.vtt", video_name])
        materials = self.root / "Материалы"
        self.assertIn(caption, (materials / "Субтитры.ru.srt").read_text(encoding="utf-8"))
        self.assertIn("Type &lt;b&gt; &amp;lt; &lt;/b&gt;.",
                      (materials / "Субтитры.ru.vtt").read_text(encoding="utf-8"))
        self._assert_embedded_caption(materials / video_name, caption)

    def test_selectable_mp4_subtitles_preserve_literal_ass_syntax_and_line_breaks(self):
        source = self.root / "caption.srt"
        target = self.root / "captioned.mp4"
        captions = (r"Keep {name}, C:\dir, {\b1}, \N & >." + "\nSecond line",
                    "foo {\nbar", "foo {\nbar}", "foo \\\nbar")
        for caption in captions:
            with self.subTest(caption=caption):
                contents = f"1\n00:00:00,107 --> 00:00:01,913\n{caption}\n"
                source.write_text(contents, encoding="utf-8")
                fm.mux_subtitles(self.root / "original.mp4", source, target, "en", burn=False)
                self._assert_embedded_caption(target, caption)
                self.assertEqual(source.read_bytes(), contents.encode("utf-8"))

        contents = ("1\n00:00:00,107 --> 00:00:00,900\nfoo {\n\n"
                    "2\n00:00:00,900 --> 00:00:01,913\nbar}\n")
        source.write_bytes(contents.encode("utf-8"))
        fm.mux_subtitles(self.root / "original.mp4", source, target, "en", burn=False)
        captions = subprocess.check_output(
            [fm._ffmpeg(), "-nostdin", "-v", "error", "-i", str(target), "-map", "0:s:0", "-f", "srt", "-"],
        )
        self.assertEqual(captions.decode("utf-8").strip(), contents.strip())
        self.assertEqual(source.read_bytes(), contents.encode("utf-8"))

    def test_manual_import_subtitles_use_selected_source_language(self):
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        manifest["source"] = "manual_import"
        del manifest["incoming_language"]
        manifest_path.write_text(json.dumps(manifest))
        inputs = [manifest_path, self.root / "transcript.json", self.root / "original.mp4", self.root / "file-job.json"]
        self.job(modes=["subtitles"], source_language="en", target_language="fr",
                 subtitles={"language": "source"})
        originals = [path.read_bytes() for path in inputs]

        video_name = "Клип · субтитры en.mp4"
        self.assertCountEqual(self.run_job(), ["Субтитры.en.srt", "Субтитры.en.vtt", video_name])
        video = self.root / "Материалы" / video_name
        probe = subprocess.run(
            [fm._ffmpeg(), "-hide_banner", "-nostdin", "-i", str(video),
             "-map", "0:s:0", "-c:s", "copy", "-f", "null", "-"],
            check=True, capture_output=True, encoding="utf-8", errors="replace",
        )
        self.assertIn("(eng): Subtitle: mov_text", probe.stderr.split("Output #0", 1)[0])
        self.assertEqual(self.calls, [])
        self.assertEqual([path.read_bytes() for path in inputs], originals)

    def test_subtitle_source_language_fallbacks(self):
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        for source, incoming_language, job_options, expected in (
            ("manual_import", None, {}, "orig"),
            ("manual_import", "de", {"source_language": "auto"}, "de"),
            ("manual_import", "fr", {"source_language": "../en"}, "fr"),
            ("manual_import", "ja", {"source_language": True}, "ja"),
            ("recording", "ru", {"source_language": "en"}, "ru"),
        ):
            with self.subTest(source=source, source_language=job_options.get("source_language")):
                manifest.update(source=source, incoming_language=incoming_language)
                manifest_path.write_text(json.dumps(manifest))
                self.job(modes=["subtitles"], subtitles={"language": "source"}, **job_options)
                self.assertIn(f"Субтитры.{expected}.srt", self.run_job())

    def test_manual_import_subtitles_keep_both_files_for_the_same_language(self):
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        manifest["source"] = "manual_import"
        del manifest["incoming_language"]
        manifest_path.write_text(json.dumps(manifest))
        self.job(modes=["subtitles"], source_language="en", target_language="en",
                 subtitles={"language": "both"})
        produced = self.run_job()
        materials = self.root / "Материалы"
        for extension in ("srt", "vtt"):
            source = f"Субтитры.en.оригинал.{extension}"
            target = f"Субтитры.en.{extension}"
            self.assertIn(source, produced)
            self.assertIn(target, produced)
            self.assertNotIn("EN Привет.", (materials / source).read_text())
            self.assertIn("EN Привет.", (materials / target).read_text())

    def test_selectable_subtitle_languages_are_tagged_in_mp4(self):
        for language, code in (("th", "tha"), ("vi", "vie"), ("id", "ind"), ("hi", "hin")):
            with self.subTest(language=language):
                self.job(modes=["translate", "subtitles"], target_language=language,
                         subtitles={"language": "target"})
                filename = f"Клип · субтитры {language}.mp4"
                self.assertIn(filename, self.run_job())
                video = self.root / "Материалы" / filename
                probe = subprocess.run(
                    [fm._ffmpeg(), "-hide_banner", "-nostdin", "-i", str(video),
                     "-map", "0:s:0", "-c:s", "copy", "-f", "null", "-"],
                    check=True, capture_output=True, encoding="utf-8", errors="replace",
                )
                input_info = probe.stderr.split("Output #0", 1)[0]
                self.assertIn(f"({code}): Subtitle: mov_text", input_info)

    def test_same_language_captions_keep_both_source_and_target(self):
        self.job(modes=["subtitles"], target_language="ru", subtitles={"language": "both"})
        produced = self.run_job()
        materials = self.root / "Материалы"
        for extension in ("srt", "vtt"):
            source = f"Субтитры.ru.оригинал.{extension}"
            target = f"Субтитры.ru.{extension}"
            self.assertEqual(produced.count(source), 1)
            self.assertEqual(produced.count(target), 1)
            source_text = (materials / source).read_text()
            self.assertIn("Привет.", source_text)
            self.assertNotIn("EN Привет.", source_text)
            self.assertIn("EN Привет.", (materials / target).read_text())

        video = materials / "Клип · субтитры ru.mp4"
        track = subprocess.run([fm._ffmpeg(), "-v", "error", "-i", str(video), "-map", "0:s:0", "-f", "srt", "-"],
                               check=True, capture_output=True, text=True).stdout
        self.assertIn("EN Привет.", track)

    def test_same_language_source_captions_survive_video_dub(self):
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["incoming_language"] = "ru-RU"
        manifest_path.write_text(json.dumps(manifest))
        self.job(modes=["subtitles", "dub"], target_language="ru-ru", subtitles={"language": "source", "burn": True})
        produced = self.run_job()
        materials = self.root / "Материалы"
        for extension in ("srt", "vtt", "ass"):
            source = f"Субтитры.ru-RU.оригинал.{extension}"
            target = f"Субтитры.ru-ru.{extension}"
            self.assertEqual(produced.count(source), 1)
            self.assertEqual(produced.count(target), 1)
            source_text = (materials / source).read_text()
            self.assertIn("Привет.", source_text)
            self.assertNotIn("EN ", source_text)
            target_text = (materials / target).read_text()
            self.assertIn("EN ", target_text)
            self.assertIn("Привет.", target_text)
        self.assertIn("Клип · озвучка ru-ru.mp4", produced)

    def test_source_subtitles_ignore_video_text_in_audio_metadata(self):
        audio = self.root / "voice.m4a"
        subprocess.run([fm._ffmpeg(), "-v", "error", "-y", "-i", str(self.root / "incoming-original.wav"),
                        "-c:a", "aac", "-metadata", "title=Video: recording", str(audio)], check=True)
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["original_import"] = {"file": audio.name, "name": audio.name}
        manifest_path.write_text(json.dumps(manifest))
        self.job(modes=["subtitles"], target_language="ru", subtitles={"language": "source"})

        produced = self.run_job()

        self.assertIn("Субтитры.ru.srt", produced)
        self.assertIn("Субтитры.ru.vtt", produced)
        self.assertFalse(any(name.endswith(".mp4") for name in produced))

    def test_reexported_video_gets_fresh_path_and_keeps_open_export(self):
        self.job(modes=["subtitles"], subtitles={"language": "source", "burn": False})
        first = next(n for n in self.run_job() if n.endswith(".mp4"))
        materials = self.root / "Материалы"
        previous = (materials / first).read_bytes()
        with (materials / first).open("rb") as player:
            self.job(modes=["subtitles"], subtitles={"language": "source", "burn": True})
            second = next(n for n in self.run_job() if n.endswith(".mp4"))
            self.assertNotEqual(first, second)
            self.assertEqual(player.read(), previous)
            self.assertEqual((materials / first).read_bytes(), previous)
        report = json.loads((materials / ".file-modes.json").read_text())
        self.assertIn(second, report["files"])
        self.assertNotIn(first, report["files"])
        probe = lambda name: subprocess.run(
            [fm._ffmpeg(), "-hide_banner", "-i", str(materials / name)], capture_output=True, text=True).stderr
        self.assertIn("Subtitle: mov_text", probe(first))
        self.assertNotIn("Subtitle:", probe(second))
        self.assertNotEqual((materials / second).read_bytes(), previous)

    def test_text_translation_never_probes_video_or_requires_ffmpeg(self):
        self.job(modes=["translate"], target_language="en")
        with patch.object(fm, "_ffmpeg", side_effect=FileNotFoundError):
            self.assertEqual(self.run_job(), ["Перевод.en.md"])

    def test_corrupt_translation_cache_is_rebuilt_then_reused(self):
        self.job(modes=["translate"], target_language="en")
        self.run_job()
        cache = next((self.root / "processors" / fm.WORK).glob("translation-*.json"))
        for invalid in ("{", "null", '{"texts": {}, "target": "en"}'):
            cache.write_text(invalid)
            self.calls.clear()
            self.run_job()
            self.run_job()
            self.assertEqual(self.calls, ["fake"])

    def test_changed_inputs_cannot_certify_stale_translation(self):
        for name in ("file-job.json", "transcript.json"):
            with self.subTest(name=name):
                self.job(modes=["translate"], target_language="en")
                path = self.root / name
                def change_input(stage, fraction):
                    if stage == "file:cues":
                        path.write_bytes(path.read_bytes() + b" ")
                with self.assertRaisesRegex(fm.FileModeError, "изменился"):
                    fm.run(self.root, translate=self.translate, emit=change_input,
                           processor_config=self._backend_config())
                self.assertEqual(list((self.root / "Материалы").iterdir()), [])

    def test_rejected_rerender_keeps_previous_exports(self):
        self.job(modes=["translate", "subtitles", "dub"], target_language="en",
                 subtitles={"language": "both"})
        self.run_job()
        materials = self.root / "Материалы"
        before = {path.name: path.read_bytes() for path in materials.iterdir()}
        transcript = self.root / "transcript.json"

        def edit_text(text):
            content = json.loads(transcript.read_text())
            content["segments"][0]["text"] = text
            transcript.write_text(json.dumps(content, ensure_ascii=False))

        edit_text("Промежуточный текст.")

        def change_input(stage, fraction):
            if stage == "file:dub" and fraction == 1.0:
                edit_text("Последнее исправление.")

        with self.assertRaisesRegex(fm.FileModeError, "изменился"):
            fm.run(self.root, translate=self.translate, synthesizer=self.synthesizer,
                   emit=change_input, processor_config=self._backend_config())
        self.assertCountEqual((path.name for path in materials.iterdir()), before)
        for name, content in before.items():
            self.assertTrue((materials / name).read_bytes() == content, name)

        produced = self.run_job()
        translated = (materials / "Перевод.en.md").read_text()
        self.assertIn("Последнее исправление.", translated)
        self.assertIn("Клип · озвучка en (2).mp4", produced)
        report = json.loads((materials / ".file-modes.json").read_text())
        self.assertEqual(report["files"], produced)
        self.assertEqual(report["transcript_sha256"], fm._sha(transcript.read_bytes()))
        self.assertTrue(all((materials / name).is_file() for name in produced))
        self.assertEqual(list(materials.glob(".file-modes-*/")), [])

    def test_translation_prompt_change_invalidates_cache(self):
        self.job(modes=["translate"], target_language="en")
        self.run_job()
        self.run_job()
        self.assertEqual(self.calls, ["fake"])
        with patch.object(fm, "PROMPT", fm.PROMPT + "\nUpdated translation instruction."):
            self.run_job()
        self.assertEqual(self.calls, ["fake", "fake"])

    def test_multivoice_dub_muxes_subtitles_into_dubbed_video(self):
        self.job(modes=["translate", "dub"], target_language="en", subtitles={"language": "target", "burn": True})
        real, calls = fm.mux_subtitles, []
        def spy(original, subtitle, target, language, burn, *args):
            calls.append((Path(original).name, Path(subtitle).name, language, burn))
            return real(original, subtitle, target, language, burn, *args)
        fm.mux_subtitles = spy
        self.addCleanup(setattr, fm, "mux_subtitles", real)
        produced = self.run_job()
        materials = self.root / "Материалы"
        self.assertEqual(calls, [("out.mp4", "Субтитры.en.ass", "en", True)])
        self.assertEqual([n for n in produced if n.endswith(".mp4")], ["Клип · озвучка en.mp4"])
        self.assertIn("Субтитры.en.srt", produced)
        self.assertEqual(produced.count("Субтитры.en.vtt"), 1)
        self.assertTrue((materials / "Субтитры.en.srt").is_file())
        self.assertEqual(json.loads((materials / ".file-modes.json").read_text())["dub"]["subtitles"], "burned")

    def test_dub_captions_follow_actual_voice_and_measured_words(self):
        self.job(modes=["dub"], target_language="en", subtitles={"burn": True})
        def align(audio, track, work):
            self.assertEqual(Path(audio).name, "dub.wav")
            self.assertTrue(track["caption_alignment"])
            self.assertEqual(track["language"], "en")
            words = [{"text": text, "start": a, "end": b} for text, a, b in
                     [("EN", .1, .25), ("Привет.", .25, .4), ("Как", .4, .55), ("дела?", .55, .7),
                      ("EN", 2.2, 2.4), ("Хорошо!", 2.4, 2.6)]]
            return {"segments": [{"words": words}]}, []
        self.run_job(align)
        materials = self.root / "Материалы"
        report = json.loads((materials / ".file-modes.json").read_text())
        self.assertEqual(report["captions"]["dub"]["measured_words"], 6)
        self.assertEqual(report["captions"]["dub"]["alignment"], "complete")
        srt = (materials / "Субтитры.en.srt").read_text()
        self.assertIn("00:00:00,100 --> 00:00:00,400", srt)
        self.assertIn("00:00:02,200 --> 00:00:02,600", srt)

    def test_burn_anamorphic_video_uses_even_display_width(self):
        original = self.root / "original.mp4"
        subprocess.run([fm._ffmpeg(), "-v", "error", "-y", "-f", "lavfi", "-i",
                        "color=s=1280x720:r=2:d=1", "-vf", "setsar=27/26", "-c:v", "libx264", str(original)], check=True)
        self.assertEqual(fm.video_size(original), (1330, 720))
        self.job(modes=["subtitles"], subtitles={"language": "source", "burn": True})
        name = next(n for n in self.run_job() if n.endswith(".mp4"))
        self.assertEqual(fm.video_size(self.root / "Материалы" / name), (1330, 720))

    def test_source_burn_uses_short_measured_captions(self):
        self.job(modes=["subtitles"], subtitles={"language": "source", "burn": True})
        transcript = json.loads((self.root / "transcript.json").read_text())
        transcript["segments"][0]["words"] = [
            {"text": text, "start_ms": a, "end_ms": b} for text, a, b in
            [("Привет.", 100, 400), ("Как", 700, 1000), ("дела?", 1100, 1500)]]
        (self.root / "transcript.json").write_text(json.dumps(transcript))
        produced = self.run_job()
        self.assertIn("Субтитры.ru.ass", produced)
        report = json.loads((self.root / "Материалы/.file-modes.json").read_text())
        self.assertEqual(report["captions"]["source"]["measured_words"], 3)

    def test_video_dub_requires_translated_subtitles(self):
        self.job(modes=["translate", "dub"], target_language="en", subtitles={"language": "target", "burn": False})
        real = fm.mux_subtitles
        def broken(*args):
            raise RuntimeError("boom")
        fm.mux_subtitles = broken
        self.addCleanup(setattr, fm, "mux_subtitles", real)
        with self.assertRaisesRegex(fm.FileModeError, "Субтитры не добавились"):
            self.run_job()
        self.assertFalse((self.root / "Материалы" / "Клип · озвучка en.mp4").exists())

    def test_source_subtitles_ignore_malformed_clean_status(self):
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        manifest["original_import"] = {"file": "incoming-original.wav", "name": "Голосовое.wav"}
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        self.job(modes=["subtitles"], subtitles={"language": "source"})

        clean_root = self.root / "processors" / "clean"
        run = clean_root / "r1"
        run.mkdir(parents=True)
        clean_output = run / "clean.json"
        raw_text = "Как дела?"
        clean_text = "Здравствуйте!"
        transcript_path = self.root / "transcript.json"
        transcript = json.loads(transcript_path.read_bytes())
        transcript["segments"][0]["text"] = raw_text
        transcript_path.write_text(json.dumps(transcript), encoding="utf-8")
        clean_output.write_text(
            json.dumps({"segments": [{"id": "incoming-original-1", "text": clean_text}]}),
            encoding="utf-8",
        )
        valid = {
            "status": "complete",
            "run_id": "r1",
            "transcript_version": fm._sha(transcript_path.read_bytes()),
            "output_sha256": {"clean.json": fm._sha(clean_output.read_bytes())},
        }
        materials = self.root / "Материалы"
        for label, saved, expected in (
            ("valid", valid, clean_text),
            ("stale-transcript", dict(valid, transcript_version="stale"), raw_text),
            ("wrong-digest", dict(valid, output_sha256={"clean.json": "wrong"}), raw_text),
            ("root-array", [], raw_text),
            ("null-hashes", dict(valid, output_sha256=None), raw_text),
        ):
            with self.subTest(status=label):
                (clean_root / "status.json").write_text(json.dumps(saved), encoding="utf-8")
                self.assertFalse(materials.exists())
                produced = self.run_job()
                archived = materials.rename(self.root / label)
                self.assertCountEqual(produced, ["Субтитры.ru.srt", "Субтитры.ru.vtt"])
                srt = (archived / "Субтитры.ru.srt").read_text(encoding="utf-8")
                vtt = (archived / "Субтитры.ru.vtt").read_text(encoding="utf-8")
                self.assertIn(f"00:00:00,100 --> 00:00:01,800\n{expected}\n", srt)
                self.assertIn(f"00:00:00.100 --> 00:00:01.800\n{expected}\n", vtt)
                other = raw_text if expected == clean_text else clean_text
                self.assertNotIn(other, srt)
                self.assertNotIn(other, vtt)

    def test_audio_only_dub_and_source_subtitles(self):
        manifest = json.loads((self.root / "manifest.json").read_text())
        manifest["original_import"] = {"file": "incoming-original.wav", "name": "Голосовое.ogg"}
        (self.root / "manifest.json").write_text(json.dumps(manifest))
        self.job(modes=["subtitles", "dub"], target_language="de", subtitles={"language": "source"})
        produced = self.run_job()
        self.assertIn("Голосовое · озвучка de.m4a", produced)
        self.assertIn("Субтитры.ru.srt", produced)
        self.assertFalse(any(name.endswith(".mp4") for name in produced))
        with wave.open(str(self.root / "Материалы" / "Только голос.de.wav")) as voice:
            self.assertGreaterEqual(voice.getnframes(), 4 * fm.RATE)

    def test_apple_dub_preserves_audio_when_pitch_shift_drops_clip(self):
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["original_import"] = {"file": "incoming-original.wav", "name": "Fixture.wav"}
        manifest_path.write_text(json.dumps(manifest))
        transcript_path = self.root / "transcript.json"
        transcript = json.loads(transcript_path.read_text())
        transcript["speakers"].append({"id": "p3", "label": "Собеседник 3"})
        transcript["segments"][1]["end_ms"] = 3000
        transcript["segments"].append({
            "id": "incoming-original-3", "speaker_id": "p3",
            "start_ms": 3300, "end_ms": 3900, "text": "Short.",
        })
        transcript_path.write_text(json.dumps(transcript))
        self.job(modes=["dub"], target_language="en", voice={"provider": "apple"})
        processor_config = self._backend_config()

        short_clip = tone(0.02)
        shifted_clip = tone(0.4, value=2000)
        run = fm._run
        materials = self.root / "Материалы"
        for label, lost_clip in (("empty", tone(0)), ("silent", tone(0.02, value=0))):
            with self.subTest(pitch_result=label):
                def run_with_synthetic_voice(argv, **kwargs):
                    if argv[0] == "/usr/bin/say":
                        text = Path(argv[argv.index("-f") + 1]).read_text(encoding="utf-8")
                        fm.write_wav(argv[argv.index("-o") + 1], short_clip if text == "EN Short." else tone(0.4))
                        return
                    if "-filter:a" in argv and argv[argv.index("-filter:a") + 1].startswith("asetrate="):
                        source = fm.read_wav(argv[argv.index("-i") + 1])
                        fm.write_wav(argv[-1], lost_clip if source == short_clip else shifted_clip)
                        return
                    return run(argv, **kwargs)

                with patch.object(fm, "apple_voices", return_value=[("Synthetic", "en_US")]), \
                        patch.object(fm, "_run", side_effect=run_with_synthetic_voice):
                    produced = fm.run(self.root, translate=self.translate, processor_config=processor_config)
                self.assertIn("Fixture · озвучка en.m4a", produced)
                track = fm.read_wav(materials / "Только голос.en.wav")
                report = json.loads((materials / ".file-modes.json").read_bytes())["dub"]
                materials.rename(self.root / label)
                second_start = 2200 * fm.RATE // 1000
                third_start = 3300 * fm.RATE // 1000
                self.assertEqual(track[second_start:second_start + len(shifted_clip)], shifted_clip)
                self.assertEqual(track[third_start:third_start + len(short_clip)], short_clip)
                self.assertEqual(report["cues"], 3)

    def _run_local_audio_dub(self, voice_samples):
        manifest_path = self.root / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["original_import"] = {"file": "incoming-original.wav", "name": "Fixture.wav"}
        manifest_path.write_text(json.dumps(manifest))
        voice = self.root / "voice.wav"
        fm.write_wav(voice, voice_samples)
        self.job(modes=["dub"], target_language="en", voice={
            "provider": "command",
            "command": [sys.executable, "-c", "import shutil, sys\nshutil.copyfile(*sys.argv[1:])",
                        str(voice), "{output}"],
        })
        return fm.run(self.root, translate=self.translate, processor_config=self._backend_config())

    def test_silent_synthesis_fails_before_publishing(self):
        with self.assertRaisesRegex(fm.FileModeError, "Озвучка вернула аудио без звука"):
            self._run_local_audio_dub(tone(1, value=0))
        self.assertEqual(list((self.root / "Материалы").iterdir()), [])

    def test_quiet_synthesis_can_publish_a_dub(self):
        speech = tone(1, value=100)
        self._assert_dub_preserves_quiet_speech(speech, speech)

    def test_quiet_synthesis_with_trailing_silence_preserves_speech(self):
        speech = tone(0.75, value=100)
        self._assert_dub_preserves_quiet_speech(speech + tone(0.25, value=0), speech)

    def _assert_dub_preserves_quiet_speech(self, samples, speech):
        produced = self._run_local_audio_dub(samples)
        self.assertIn("Fixture · озвучка en.m4a", produced)
        track = fm.read_wav(self.root / "Материалы" / "Только голос.en.wav")
        # The fixture has two cues with enough room for both full clips.
        voiced = array.array("h", (sample for sample in track if sample))
        self.assertEqual(len(voiced), 2 * len(speech))
        self.assertEqual(voiced, speech * 2)

    def test_local_voice_command_preserves_placeholder_like_paths(self):
        recording = self.root / "Recordings {language}"
        recording.mkdir()
        for name in ("incoming-original.wav", "transcript.json"):
            (self.root / name).rename(recording / name)
        manifest = json.loads((self.root / "manifest.json").read_bytes())
        manifest["original_import"] = {"file": "incoming-original.wav", "name": "Fixture.wav"}
        (recording / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
        voice = self.root / "voice.wav"
        fm.write_wav(voice, tone(0.5))
        script = """
import shutil
import sys
from pathlib import Path

voice, text_file, output, language = sys.argv[1:]
assert language == "en"
assert all("Recordings {" + "language}" in Path(path).parts for path in (text_file, output))
assert Path(text_file).read_text(encoding="utf-8").startswith("EN ")
shutil.copyfile(voice, output)
"""
        self.root = recording
        self.job(modes=["dub"], target_language="en", voice={
            "provider": "auto",
            "command": [sys.executable, "-c", script, str(voice), "{text_file}", "{output}", "{language}"],
        })

        produced = fm.run(self.root, translate=self.translate, processor_config=self._backend_config())

        self.assertIn("Fixture · озвучка en.m4a", produced)
        track = fm.read_wav(self.root / "Материалы" / "Только голос.en.wav")
        self.assertEqual(max(map(abs, track)), 4000)

    def test_translation_requires_a_provider(self):
        self.job(modes=["translate"], target_language="en", translation={"provider": "none"})
        with self.assertRaises(fm.FileModeError):
            fm.run(self.root, translate=self.translate, synthesizer=self.synthesizer)


if __name__ == "__main__":
    unittest.main()
