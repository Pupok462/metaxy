"""Speech clocks, short layouts, ASS escaping and actual libass highlight frames."""
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

import captioning as cap
import file_modes as fm
import stt


def segment(text, words=None, end=4000):
    return {"text": text, "start_ms": 0, "end_ms": end, "words": words or []}


def word(text, start, end):
    return {"text": text, "start_ms": start, "end_ms": end}


class CaptionTests(unittest.TestCase):
    def test_subword_tokens_and_zero_duration_punctuation(self):
        words = [word(" При", 100, 200), word("вет", 200, 350), word(",", 350, 350),
                 word(" мир", 500, 800), word("!", 800, 800)]
        result = cap.match_words("Привет, мир!", words, 0, 1000)
        self.assertEqual(result, [word("Привет,", 100, 350), word("мир!", 500, 800)])

    def test_caption_exports_preserve_timing_after_leading_punctuation(self):
        for text, locale, tokens, measured_count in (
            ("「試験」", "ja", [("「", .7, .7), ("試", .7, 1.2), ("験", 1.25, 1.7), ("」", 1.7, 1.7)], 2),
            ("— Привет!", "ru", [("—", .7, .7), ("Привет", .7, 1.7), ("!", 1.7, 1.7)], 1),
        ):
            with self.subTest(text=text), tempfile.TemporaryDirectory() as directory:
                response = stt.normalize({"segments": [{
                    "text": text, "start": 0, "end": 3,
                    "words": [{"word": token, "start": start, "end": end} for token, start, end in tokens],
                }]}, 3, "synthetic", locale)
                normalized_words = response["segments"][0].get("words", [])
                words = [word(w["text"], w["start"] * 1000, w["end"] * 1000) for w in normalized_words]

                path, report = fm.write_captions(
                    Path(directory), [segment(text, words, 3000)], locale, (1920, 1080), False, [])

                self.assertEqual(path.read_text(encoding="utf-8"),
                                 f"1\n00:00:00,700 --> 00:00:01,700\n{text}\n")
                self.assertEqual(report["measured_words"], measured_count)
                self.assertEqual(report["estimated_words"], 0)

    def test_punctuation_only_has_no_measured_timing(self):
        self.assertIsNone(cap.match_words("「」", [word("「」", 200, 400)], 0, 1000))

    def test_measured_cjk_sentences_start_in_separate_caption_cues(self):
        for locale, first, second in (
            ("ja", "了解。", "次へ。"),
            ("ja", "了解。", "吉田。"),
            ("ja", "了解。", "\U00020BB7田。"),
            ("ja", "了解。", "\U0002F804田。"),
            ("ja", "了解｡", "次へ。"),
            ("zh", "确认？", "继续。"),
            ("zh", "确认！", "继续。"),
            ("en", "Okay.", "Next."),
        ):
            with self.subTest(locale=locale, first=first, second=second), tempfile.TemporaryDirectory() as directory:
                text = (" " if locale == "en" else "").join((first, second))
                expected = [(700, 1200, first), (1300, 1800, second)]
                tokens = []
                highlights = []
                for start, end, sentence in expected:
                    if locale == "en":
                        tokens.append(word(sentence, start, end))
                        highlights.append((start, end, sentence))
                    else:
                        middle = start + 200
                        tokens.extend((word(sentence[0], start, middle),
                                       word(sentence[1], middle, end),
                                       word(sentence[2], end, end)))
                        highlights.extend(((start, middle, sentence), (middle, end, sentence)))
                response = stt.normalize({"segments": [{
                    "text": text, "start": 0, "end": 3,
                    "words": [{"word": token["text"], "start": token["start_ms"] / 1000,
                               "end": token["end_ms"] / 1000} for token in tokens],
                }]}, 3, "synthetic", locale)
                words = [word(w["text"], round(w["start"] * 1000), round(w["end"] * 1000))
                         for w in response["segments"][0]["words"]]
                ass_file, report = fm.write_captions(
                    Path(directory), [segment(text, words, 3000)], locale, (1920, 1080), True, [])
                for extension, separator in ((".srt", ","), (".vtt", ".")):
                    with self.subTest(format=extension):
                        rows = re.findall(r"^([\d:.,]+) --> ([\d:.,]+)\n(.+)$",
                                          ass_file.with_suffix(extension).read_text(), re.MULTILINE)
                        self.assertEqual(rows, [(fm._stamp(a, separator), fm._stamp(b, separator), caption)
                                                for a, b, caption in expected])
                with self.subTest(format=".ass"):
                    events = [line.split(",", 9) for line in ass_file.read_text().splitlines()
                              if line.startswith("Dialogue:")]
                    rows = [(fields[1], fields[2], re.sub(r"\{[^}]*\}", "", fields[9])) for fields in events]
                    self.assertEqual(rows, [(cap._stamp(a), cap._stamp(b), caption)
                                            for a, b, caption in highlights])
                self.assertEqual(report["measured_words"], len(highlights))
                self.assertEqual(report["estimated_words"], 0)

    def test_estimated_supplementary_han_keeps_variation_selector_and_spacing(self):
        variant = "\U00020BB7\U000E0100"
        ideograph = "\U0002F804"
        text = f"Meet 😀{variant}{ideograph}田"
        self.assertEqual(cap.estimated_words(text, [(100, 900)]), [
            dict(word("Meet", 100, 500), separator=""),
            dict(word("😀", 500, 600), separator=" "),
            dict(word(variant, 600, 700), separator=""),
            dict(word(ideograph, 700, 800), separator=""),
            dict(word("田", 800, 900), separator=""),
        ])

    def test_measured_cjk_opening_quotes_stay_with_following_caption(self):
        for first, boundary, second, next_start in (
            ("了解。", "", "「次へ」", 750),
            ("了解。", "", "「次へ」", 1400),
            ("了解。", " ", "『「次へ」』", 750),
        ):
            with self.subTest(text=first + boundary + second, next_start=next_start), tempfile.TemporaryDirectory() as directory:
                words = [word("了", 100, 400), word("解", 400, 700),
                         word("次", next_start, next_start + 350), word("へ", next_start + 350, next_start + 600)]
                source = segment(first + boundary + second, words)
                expected = [(100, 700, first), (next_start, next_start + 600, second)]
                ass_file, report = fm.write_captions(Path(directory), [source], "ja", (1920, 1080), True, [])

                for extension, separator in ((".srt", ","), (".vtt", ".")):
                    with self.subTest(format=extension):
                        rows = re.findall(r"^([\d:.,]+) --> ([\d:.,]+)\n(.+)$",
                                          ass_file.with_suffix(extension).read_text(), re.MULTILINE)
                        self.assertEqual(rows, [(fm._stamp(a, separator), fm._stamp(b, separator), caption)
                                                for a, b, caption in expected])
                with self.subTest(format=".ass"):
                    events = [line.split(",", 9) for line in ass_file.read_text().splitlines()
                              if line.startswith("Dialogue:")]
                    rows = [(fields[1], fields[2], re.sub(r"\{[^}]*\}", "", fields[9])) for fields in events]
                    self.assertEqual(rows, [(cap._stamp(a), cap._stamp(b), caption) for a, b, caption in
                                            [(100, 400, first), (400, 700, first),
                                             (next_start, next_start + 350, second),
                                             (next_start + 350, next_start + 600, second)]])
                self.assertEqual(report["measured_words"], 4)
                self.assertEqual(report["estimated_words"], 0)

    def test_measured_cjk_opening_quote_spacing_within_a_caption(self):
        text = "確認 「 次へ」"
        words = [word("確", 100, 400), word("認", 400, 700),
                 word("次", 750, 1100), word("へ", 1100, 1350)]
        phrases, report = cap.make_phrases([segment(text, words)], 1920, 1080)
        self.assertEqual([(p["start_ms"], p["end_ms"], cap.plain_text(p)) for p in phrases], [(100, 1350, text)])
        self.assertEqual(report, {"measured_words": 4, "estimated_words": 0})
        self.assertEqual(cap.match_words(text, words, 0, 4000),
                         [words[0], word("認 「", 400, 700), words[2], word("へ 」", 1100, 1350)])
        phrases, _ = cap.make_phrases([segment("確認「", words[:2])], 1920, 1080)
        self.assertEqual([cap.plain_text(p) for p in phrases], ["確認「"])

    def test_measured_cjk_sentences_split_after_closing_quotes(self):
        for locale, first, second, spoken in (
            ("ja", "「了解。」", "次へ。", "了解次へ"),
            ("zh", "“确认？”", "继续。", "确认继续"),
            ("ja", "「『了解！』」", "次へ。", "了解次へ"),
        ):
            with self.subTest(text=first + second), tempfile.TemporaryDirectory() as directory:
                times = [(700, 900), (900, 1200), (1300, 1500), (1500, 1800)]
                words = [word(letter, *timing) for letter, timing in zip(spoken, times)]
                source = dict(segment(first + second, words, 3000),
                              spans=[(700, 1200), (1300, 1800)])
                ass_file, report = fm.write_captions(
                    Path(directory), [source], locale, (1920, 1080), True, [])

                self.assertEqual(ass_file.with_suffix(".srt").read_text(),
                                 f"1\n00:00:00,700 --> 00:00:01,200\n{first}\n\n"
                                 f"2\n00:00:01,300 --> 00:00:01,800\n{second}\n")
                self.assertEqual(ass_file.with_suffix(".vtt").read_text(),
                                 f"WEBVTT\n\n00:00:00.700 --> 00:00:01.200\n{first}\n\n"
                                 f"00:00:01.300 --> 00:00:01.800\n{second}\n")
                events = [line.split(",", 9) for line in ass_file.read_text().splitlines()
                          if line.startswith("Dialogue:")]
                self.assertEqual([(fields[1], fields[2], re.sub(r"\{[^}]*\}", "", fields[9]))
                                  for fields in events],
                                 [("0:00:00.70", "0:00:00.90", first),
                                  ("0:00:00.90", "0:00:01.20", first),
                                  ("0:00:01.30", "0:00:01.50", second),
                                  ("0:00:01.50", "0:00:01.80", second)])
                self.assertEqual(report["measured_words"], 4)
                self.assertEqual(report["estimated_words"], 0)

    def test_measured_cjk_quote_break_requires_a_sentence_stop_and_a_speech_gap(self):
        words = [word("は", 700, 900), word("い", 900, 1200), word("と", 1300, 1450),
                 word("言", 1450, 1600), word("う", 1600, 1800)]
        for quote, spans, expected in (
            ("「はい。」", [], [(700, 1800, "「はい。」と言う。")]),
            ("「はい。」", [(700, 1800)], [(700, 1800, "「はい。」と言う。")]),
            ("「はい。」", [(700, 1250), (1250, 1800)], [(700, 1800, "「はい。」と言う。")]),
            ("「はい。」", [(700, 1190), (1300, 1800)], [(700, 1800, "「はい。」と言う。")]),
            ("「はい」", [(700, 1200), (1300, 1800)], [(700, 1800, "「はい」と言う。")]),
            ("「はい。」", [(700, 1200), (1300, 1800)], [(700, 1200, "「はい。」"), (1300, 1800, "と言う。")]),
        ):
            with self.subTest(quote=quote, spans=spans):
                source = dict(segment(quote + "と言う。", words, 3000), spans=spans)
                phrases, report = cap.make_phrases([source], 1920, 1080)
                self.assertEqual([(p["start_ms"], p["end_ms"], cap.plain_text(p)) for p in phrases], expected)
                self.assertEqual(report, {"measured_words": 5, "estimated_words": 0})

    def test_estimated_cjk_captions_keep_existing_grouping(self):
        text = "「はい。 」次"
        phrases, report = cap.make_phrases([{"text": text, "start_ms": 700, "end_ms": 1800}])
        self.assertEqual([(p["start_ms"], p["end_ms"], cap.plain_text(p)) for p in phrases],
                         [(700, 1800, text)])
        self.assertEqual(report, {"measured_words": 0, "estimated_words": 6})

    def test_changed_text_invalid_or_coarse_clocks_are_not_word_evidence(self):
        for words in ([word("другое", 0, 1000)], [word("Привет мир", 0, 1000)],
                      [word("Привет", 0, 600), word("мир", 500, 1000)],
                      [word("Привет", 0, float("nan"))]):
            self.assertIsNone(cap.match_words("Привет мир", words, 0, 1000))

    def test_caption_exports_keep_measured_times_for_canonical_equivalents(self):
        composed, decomposed = "Café.", "Cafe\u0301."
        for display, recognized in ((decomposed, composed), (composed, decomposed), (composed, composed)):
            with self.subTest(display=ascii(display), recognized=ascii(recognized)):
                words = [word(recognized, 100, 400), word("Fin.", 1700, 2100)]
                with tempfile.TemporaryDirectory() as directory:
                    path, report = fm.write_captions(
                        Path(directory), [segment(display + " Fin.", words, 2400)], "fr", (1920, 1080), False, [])
                    self.assertEqual(report["measured_words"], 2)
                    self.assertEqual(report["estimated_words"], 0)
                    self.assertEqual(path.read_text(),
                                     f"1\n00:00:00,100 --> 00:00:00,400\n{display}\n\n"
                                     "2\n00:00:01,700 --> 00:00:02,100\nFin.\n")

    def test_differing_accents_do_not_use_word_evidence(self):
        for display, recognized in (
            ("Café", ["Cafe"]),
            ("Cafe\u0301", ["Cafe"]),
            ("Cafe", ["Cafe", "\u0301"]),
            ("\u0390", ["\u03b9"]),
            ("\u0958", ["\u0915"]),
            ("\u0915\u093c", ["\u0915"]),
            ("\u0915", ["\u0915", "\u093c"]),
        ):
            with self.subTest(display=ascii(display), recognized=ascii(recognized)):
                words = [word(recognized[0], 100, 400)]
                words.extend(word(mark, 400, 400) for mark in recognized[1:])
                self.assertIsNone(cap.match_words(display, words, 0, 1000))

    def test_canonical_nukta_forms_keep_measured_times(self):
        composed, decomposed = "\u0958", "\u0915\u093c"
        cases = ((composed, [decomposed]), (decomposed, [composed]), (composed, list(decomposed)))
        for display, recognized in cases:
            with self.subTest(display=ascii(display), recognized=ascii(recognized)):
                words = [word(recognized[0], 100, 400)]
                words.extend(word(mark, 400, 400) for mark in recognized[1:])
                self.assertEqual(cap.match_words(display, words, 0, 1000), [word(display, 100, 400)])

    def test_canonical_matching_preserves_fragment_boundaries(self):
        decomposed_kana = "\u304b\u3099"
        cases = (
            (decomposed_kana, [word(decomposed_kana, 100, 400)]),
            (decomposed_kana, [word("\u304c", 100, 400)]),
            (decomposed_kana, [word("\u304b", 100, 400), word("\u3099", 400, 400)]),
            ("Cafe\u0301", [word("Cafe", 100, 400), word("\u0301", 400, 400)]),
            ("Cafe!\u0301", [word("Cafe!", 100, 400)]),
        )
        for display, words in cases:
            with self.subTest(display=ascii(display)):
                self.assertEqual(cap.match_words(display, words, 0, 1000, include_separators=True),
                                 [dict(word(display, 100, 400), separator="")])

    def test_phrases_follow_words_and_leave_long_silence_empty(self):
        words = [word("Привет", 100, 350), word("мир", 400, 700), word("снова", 3000, 3400)]
        phrases, report = cap.make_phrases([segment("Привет мир снова", words)])
        self.assertEqual([(p["start_ms"], p["end_ms"]) for p in phrases], [(100, 700), (3000, 3400)])
        self.assertEqual(report, {"measured_words": 3, "estimated_words": 0})

    def test_portrait_landscape_and_unspaced_text_are_bounded(self):
        for size in ((1080, 1920), (1920, 1080), (320, 180)):
            for text in ("религиозного культа именно ссылка на это позволяет иногда их иметь при себе легально " * 3,
                         "这是没有空格的字幕应该分成简短的短语", "оченьдлинноенеразрывноеслово" * 6):
                phrases, report = cap.make_phrases([segment(text)], *size)
                self.assertGreater(report["estimated_words"], 0)
                self.assertEqual("".join(cap.letters(p["text"]) for p in phrases), cap.letters(text))
                for phrase in phrases:
                    lines = cap.plain_text(phrase).splitlines()
                    self.assertLessEqual(len(lines), 2)
                    self.assertLessEqual(len(phrase["words"]), cap.MAX_WORDS)
                    self.assertTrue(all(cap.advance(line) * cap.font_size(*size) * phrase["scale"] <= size[0] * .861 for line in lines))

    def test_estimate_never_crosses_capture_gap(self):
        rows = cap.estimated_words("Один два три четыре пять шесть", [(0, 1000), (5000, 6000)])
        self.assertTrue(all(w["end_ms"] <= 1000 or w["start_ms"] >= 5000 for w in rows))

    def test_caption_exports_preserve_source_spacing(self):
        measured = [word("字", 100, 250), word("幕", 250, 400), word("，", 400, 400),
                    word("试", 450, 650), word("验", 650, 850)]
        self.assertEqual(cap.match_words("字幕，试验", measured, 0, 1800),
                         [word("字", 100, 250), word("幕 ，", 250, 400),
                          word("试", 450, 650), word("验", 650, 850)])
        cases = (
            ("字幕保持原文", [], (320, 180), "字幕保持原文"),
            ("字幕，试验", measured, (320, 180), "字幕，试验"),
            ("字幕 ，试验", measured, (320, 180), "字幕 ，试验"),
            ("字幕Metaxy 試験", [], (320, 180), "字幕Metaxy 試験"),
            ("안녕 세계", [], (320, 180), "안녕 세계"),
            ("字幕保持原文", [], (64, 180), "字幕保\n持原文"),
        )
        for source, words, size, expected in cases:
            with tempfile.TemporaryDirectory() as directory:
                materials = Path(directory)
                ass_file, report = fm.write_captions(
                    materials, [segment(source, words, 1800)], "source", size, True, [])
                with self.subTest(source=source, size=size):
                    self.assertEqual(report["phrases"], 1)
                    self.assertEqual(report["measured_words"], 4 if words else 0)
                for extension, body_start in ((".srt", 2), (".vtt", 3)):
                    with self.subTest(source=source, size=size, format=extension):
                        lines = ass_file.with_suffix(extension).read_text().splitlines()
                        self.assertEqual("\n".join(lines[body_start:]), expected)
                with self.subTest(source=source, size=size, format=".ass"):
                    events = [re.sub(r"\{[^}]*\}", "", line.split(",", 9)[9])
                              for line in ass_file.read_text().splitlines() if line.startswith("Dialogue:")]
                    self.assertEqual(set(events), {expected.replace("\n", r"\N")})
                    for line in expected.splitlines():
                        self.assertLessEqual(cap.advance(line) * cap.font_size(*size), size[0] * .86)

    def test_caption_exports_keep_han_variation_selectors_attached(self):
        for variant in ("葛", "葛\ufe00", "葛\U000e0100", "\U00020bb7\U000e0100"):
            first = "こちらでは" + variant
            second = "さんを待つ"
            with self.subTest(variant=ascii(variant)), tempfile.TemporaryDirectory() as directory:
                ass_file, report = fm.write_captions(
                    Path(directory), [segment(first + second, end=2200)], "ja", (1920, 1080), True, [])
                for extension, separator in ((".srt", ","), (".vtt", ".")):
                    with self.subTest(format=extension):
                        rows = re.findall(r"^([\d:.,]+) --> ([\d:.,]+)\n(.+)$",
                                          ass_file.with_suffix(extension).read_text(), re.MULTILINE)
                        self.assertEqual(rows, [
                            (fm._stamp(0, separator), fm._stamp(1200, separator), first),
                            (fm._stamp(1200, separator), fm._stamp(2200, separator), second),
                        ])

                with self.subTest(format=".ass"):
                    events = [line.split(",", 9)[9] for line in ass_file.read_text().splitlines()
                              if line.startswith("Dialogue:")]
                    plain_events = [re.sub(r"\{[^}]*\}", "", event) for event in events]
                    self.assertEqual(set(plain_events), {first, second})
                    for event, plain in zip(events, plain_events):
                        if plain == first:
                            self.assertIn(variant, event)

                with self.subTest(timing="estimated"):
                    self.assertEqual(report["estimated_words"], 11)
                    self.assertEqual(report["measured_words"], 0)

    def test_caption_exports_ignore_variation_selector_width(self):
        for selector in ("", "\ufe00", "\U000e0100"):
            text = "Confirmation numbers 葛" + selector
            with self.subTest(selector=ascii(selector)), tempfile.TemporaryDirectory() as directory:
                ass_file, report = fm.write_captions(
                    Path(directory), [segment(text, end=2000)], "ja", (1080, 1920), True, [])
                self.assertEqual(report["phrases"], 1)
                for extension, prefix in (
                    (".srt", "1\n00:00:00,000 --> 00:00:02,000\n"),
                    (".vtt", "WEBVTT\n\n00:00:00.000 --> 00:00:02.000\n"),
                ):
                    with self.subTest(format=extension):
                        self.assertEqual(
                            ass_file.with_suffix(extension).read_text(encoding="utf-8"),
                            prefix + text + "\n")

                with self.subTest(format=".ass"):
                    events = [line.split(",", 9)[9]
                              for line in ass_file.read_text(encoding="utf-8").splitlines()
                              if line.startswith("Dialogue:")]
                    self.assertEqual({re.sub(r"\{[^}]*\}", "", event) for event in events}, {text})

    def test_caption_width_accounts_for_emoji_presentation(self):
        self.assertAlmostEqual(cap.advance("\u2764\ufe0f"), 1.4)

    def test_caption_exports_keep_kana_voicing_marks_attached(self):
        for prefix, voiced_kana, suffix in (
            ("これはいい", "こ\u3099", "はんです"),
            ("これはやき", "ハ\u309a", "ンです"),
        ):
            first = prefix + voiced_kana
            text = first + suffix
            with self.subTest(kana=ascii(voiced_kana)), tempfile.TemporaryDirectory() as directory:
                ass_file, report = fm.write_captions(
                    Path(directory), [segment(text, end=2000)], "ja", (1920, 1080), True, [])
                self.assertEqual(report["phrases"], 2)

                for extension in (".srt", ".vtt"):
                    with self.subTest(format=extension):
                        lines = ass_file.with_suffix(extension).read_text(encoding="utf-8").splitlines()
                        dialogue = [line for line in lines if line and not line.isascii()]
                        self.assertEqual(dialogue, [first, suffix])

                with self.subTest(format=".ass"):
                    events = [line.split(",", 9)[9] for line in ass_file.read_text(encoding="utf-8").splitlines()
                              if line.startswith("Dialogue:")]
                    self.assertTrue(any(voiced_kana in event for event in events))
                    self.assertFalse(any(re.search(r"(?:\}|\\N)[\u3099\u309a]", event) for event in events))
                    self.assertEqual({re.sub(r"\{[^}]*\}", "", event) for event in events}, {first, suffix})

                with self.subTest(layout="width"):
                    self.assertEqual(cap.advance(voiced_kana), cap.advance(voiced_kana[0]))

    def test_caption_exports_follow_phrase_times_across_segments(self):
        first = segment("Первая. Последняя", [word("Первая.", 0, 400), word("Последняя", 1700, 2200)], 2200)
        for reply_start in (700, 300):
            reply = {"text": "Ответ", "start_ms": reply_start, "end_ms": 1100,
                     "words": [word("Ответ", reply_start, 1100)]}
            expected = [(0, min(400, reply_start), "Первая."),
                        (reply_start, 1100, "Ответ"), (1700, 2200, "Последняя")]
            with self.subTest(reply_start=reply_start), tempfile.TemporaryDirectory() as directory:
                ass_file, report = fm.write_captions(Path(directory), [first, reply], "ru", (1920, 1080), True, [])
                for extension, separator in ((".srt", ","), (".vtt", ".")):
                    with self.subTest(format=extension):
                        rows = re.findall(r"^([\d:.,]+) --> ([\d:.,]+)\n(.+)$",
                                          ass_file.with_suffix(extension).read_text(), re.MULTILINE)
                        self.assertEqual(rows, [(fm._stamp(a, separator), fm._stamp(b, separator), text)
                                                for a, b, text in expected])
                with self.subTest(format=".ass"):
                    rows = []
                    for line in ass_file.read_text().splitlines():
                        if line.startswith("Dialogue:"):
                            fields = line.split(",", 9)
                            rows.append((fields[1], fields[2], re.sub(r"\{[^}]*\}", "", fields[9])))
                    self.assertEqual(rows, [(cap._stamp(a), cap._stamp(b), text) for a, b, text in expected])
                self.assertEqual(report["phrases"], 3)

    def test_ass_highlights_current_word_and_neutralizes_override_text(self):
        words = [word("Привет", 100, 350), word("мир", 500, 800)]
        phrases, _ = cap.make_phrases([segment("Привет мир", words)])
        rendered = cap.ass(phrases, 1080, 1920)
        events = [s for s in rendered.splitlines() if s.startswith("Dialogue:")]
        self.assertEqual(len(events), 3)
        self.assertIn(r"{\1c&H66E4FF&}Привет {\1c&HFFFFFF&}мир", events[0])
        self.assertNotIn("&H66E4FF&", events[1])  # actual pause: no spoken word
        self.assertIn(r"{\1c&HFFFFFF&}Привет {\1c&H66E4FF&}мир", events[2])
        phrases, _ = cap.make_phrases([segment(r"{\pos(0,0)} \N text")])
        safe = cap.ass(phrases, 1080, 1920)
        self.assertNotIn(r"\pos(", safe)
        self.assertNotIn(r"}\N", safe)

    def test_libass_pixels_move_highlight_between_words(self):
        try:
            ffmpeg = fm._ffmpeg()
        except FileNotFoundError:
            self.skipTest("FFmpeg unavailable")
        words = [word("Hello", 0, 800), word("world", 800, 1600)]
        phrases, _ = cap.make_phrases([segment("Hello world", words, 1600)], 360, 640)
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "subs.ass").write_text(cap.ass(phrases, 360, 640))
            data = subprocess.run([ffmpeg, "-v", "error", "-f", "lavfi", "-i", "color=black:s=360x640:r=2:d=2",
                                   "-vf", "ass=subs.ass", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                                  cwd=directory, capture_output=True, check=True).stdout
        centers = []
        for index in (0, 2):
            frame = data[index * 360 * 640 * 3:(index + 1) * 360 * 640 * 3]
            yellow = [i // 3 % 360 for i in range(0, len(frame), 3)
                      if frame[i] > 180 and frame[i + 1] > 150 and frame[i + 2] < 150]
            self.assertGreater(len(yellow), 10)
            centers.append(sum(yellow) / len(yellow))
        self.assertGreater(centers[1] - centers[0], 30)


if __name__ == "__main__":
    unittest.main()
