"""Short, speech-timed captions and safe libass rendering (no extra dependencies).

Word evidence is used only when it spells the displayed text. Otherwise timing
is explicitly estimated inside speech spans; translation is never treated as a
word-for-word alignment of the original language.
"""
from __future__ import annotations

import math
import re
import unicodedata

VERSION = "captions-1"
MAX_WORDS = 6
MAX_PHRASE_MS = 2600
PAUSE_MS = 450
KANA_VOICING_MARKS = "\u3099\u309a"
CJK_SENTENCE_STOPS = "。｡！？"
QUOTED_CJK_SENTENCE_END = re.compile(r"[。｡！？][」』”’]+$")
CJK_OPENING_QUOTES = re.compile(r"( ?)([「『]+)$")
BMP_HAN = r"\u3400-\u9fff"
HAN_OR_KANA = r"\u3040-\u30ff" + BMP_HAN
VARIATION_SELECTORS = r"\ufe00-\ufe0f\U000e0100-\U000e01ef"
_BMP_HAN_OR_KANA = re.compile(rf"[{HAN_OR_KANA}]")
_SUPPLEMENTARY_CHARACTERS = re.compile(r"[^\u0000-\uffff]")
_VARIATION_SELECTOR = re.compile(rf"[{VARIATION_SELECTORS}]")


def _is_han_or_kana(character):
    if ord(character) <= 0xFFFF:
        return _BMP_HAN_OR_KANA.fullmatch(character) is not None
    return unicodedata.name(character, "").startswith((
        "CJK UNIFIED IDEOGRAPH-", "CJK COMPATIBILITY IDEOGRAPH-",
    ))


def supplementary_han(text):
    """Return unique supplementary Han characters in the text, in code-point order."""
    return "".join(sorted({character for character in _SUPPLEMENTARY_CHARACTERS.findall(text)
                           if _is_han_or_kana(character)}))


def last_base_character(text):
    """Look past trailing variation selectors in nonempty text."""
    edge = len(text) - 1
    while edge > 0 and _VARIATION_SELECTOR.fullmatch(text[edge]):
        edge -= 1
    return text[edge]


def fragment_separator(left, right):
    """Choose spacing for adjacent transcript fragments, including CJK sentence stops."""
    if not left or not right:
        return " "
    if right[0] in CJK_SENTENCE_STOPS:
        return ""
    if not _is_han_or_kana(right[0]):
        return " "
    return "" if left[-1] in "。｡！？」』" or _is_han_or_kana(last_base_character(left)) else " "


def _canonical_casefold(text):
    return unicodedata.normalize("NFC", unicodedata.normalize("NFC", text).casefold())


def letters(text, *, canonical=False):
    folded = _canonical_casefold(text) if canonical else text.casefold()
    return re.sub(r"[\W_]+", "", folded)


def _canonical_spelling(text):
    """Keep combining marks attached to letters or digits when comparing complete text."""
    spelling, in_word = [], False
    for character in _canonical_casefold(text):
        in_word = character.isalnum() or (in_word and unicodedata.category(character).startswith("M"))
        if in_word:
            spelling.append(character)
    return "".join(spelling)


def _display_tokens(text):
    # Languages without spaces still need bounded captions.
    end = 0
    han = re.escape(supplementary_han(text))
    unspaced = HAN_OR_KANA + r"\uac00-\ud7af" + han
    # Keep decomposed voicing marks with their base kana at caption boundaries.
    voicing = rf"[{KANA_VOICING_MARKS}]*"
    # A variation selector stays with the ideograph whose glyph it selects.
    variant = rf"[{BMP_HAN}{han}][{VARIATION_SELECTORS}]+{voicing}"
    single = rf"[{unspaced}]{voicing}"
    for match in re.finditer(rf"{variant}|{single}|[^\s{unspaced}]+", text):
        yield match.group(), " " if match.start() > end else ""
        end = match.end()


def number(value):
    return not isinstance(value, bool) and isinstance(value, (int, float)) and math.isfinite(value)


def match_words(text, words, start_ms, end_ms, *, include_separators=False):
    """Project recognizer tokens onto display words, preserving measured times.

    Whisper subword tokens and punctuation/case changes are supported. Changed
    wording, incomplete evidence and invalid clocks must use the fallback.
    """
    if not isinstance(words, list) or not words:
        return None
    previous = start_ms
    for word in words:
        if not isinstance(word, dict) or not isinstance(word.get("text"), str):
            return None
        a, b = word.get("start_ms"), word.get("end_ms")
        if not number(a) or not number(b) or not start_ms <= a <= b <= end_ms or a < previous:
            return None
        previous = b

    # Compare complete spellings before tokenization can separate an accent from its base.
    recognized = "".join(word["text"] for word in words)
    if _canonical_spelling(recognized) != _canonical_spelling(text):
        return None

    # Use the same spelling for both sets of offsets. Composition can cross a token
    # boundary; in that case preserve any alignment supported by the original offsets.
    display_tokens = list(_display_tokens(text))
    for canonical in (True, False):
        recognized_spellings = [letters(word["text"], canonical=canonical) for word in words]
        display_spellings = [letters(token, canonical=canonical) for token, _ in display_tokens]
        if "".join(recognized_spellings) == "".join(display_spellings):
            break
    else:
        return None

    evidence, position = [], 0
    for word, spelling in zip(words, recognized_spellings):
        if spelling:
            evidence.append((position, position + len(spelling), word["start_ms"], word["end_ms"]))
            position += len(spelling)
    out, position = [], 0
    prefix = ""
    for (token, separator), spelling in zip(display_tokens, display_spellings):
        length = len(spelling)
        covered = [w for w in evidence if w[0] < position + length and w[1] > position]
        position += length
        if not covered:
            if out:  # punctuation-only display token
                out[-1]["text"] += (separator if include_separators else " ") + token
            else:
                prefix += separator + token
            continue
        a, b = covered[0][2], covered[-1][3]
        if b <= a:
            return None
        # A coarse ASR run covering multiple words is not word evidence.
        if out and a < out[-1]["end_ms"]:
            return None
        if not out and prefix:
            token = (prefix + separator + token).lstrip(" ")
            separator = " " if prefix.startswith(" ") else ""
        if out and include_separators:
            previous_text = out[-1]["text"]
            opening = CJK_OPENING_QUOTES.search(previous_text)
            if opening:
                # Keep the quotes with the speech they open, including at a cue break.
                before, quotes = opening.groups()
                out[-1]["text"] = previous_text[:opening.start()]
                token = quotes + separator + token
                separator = before
        out.append({"text": token, "start_ms": a, "end_ms": b})
        if include_separators:
            out[-1]["separator"] = separator
    return out or None


def estimated_words(text, spans):
    """Bounded fallback, never assign a word across a capture/speech gap."""
    words = list(_display_tokens(text))
    spans = [(a, b) for a, b in spans if number(a) and number(b) and b > a]
    if not words or not spans:
        return []
    total = sum(b - a for a, b in spans)
    weights = [max(1, len(letters(token))) for token, _ in words]
    total_weight = sum(weights)
    used, out = 0, []
    for (token, separator), weight in zip(words, weights):
        middle = (used + weight / 2) / total_weight * total
        before = 0
        for a, b in spans:
            if middle < before + b - a or (a, b) == spans[-1]:
                start = max(a, a + used / total_weight * total - before)
                end = min(b, a + (used + weight) / total_weight * total - before)
                out.append({"text": token, "start_ms": start, "end_ms": min(b, max(start + 1, end)),
                            "separator": separator})
                break
            before += b - a
        used += weight
    return out


def font_size(width, height):
    return max(10, round(min(width * .055, height * .065)))


def advance(text):
    """Conservative glyph budget; libass must not auto-wrap a third line."""
    # Keep extra room for U+FE0F, which can select a wider emoji glyph.
    return sum(1.05 if unicodedata.east_asian_width(c) in ("W", "F") else
               .35 if c.isspace() else .8 if c.isupper() else .7
               for c in text
               if c not in KANA_VOICING_MARKS
               and (c == "\ufe0f" or not _VARIATION_SELECTOR.fullmatch(c)))


def _join_words(words):
    return "".join(w["separator"] + w["text"] for w in words).lstrip(" ")


def _lines(words, index):
    return [_join_words(words[:index]), _join_words(words[index:])] if index else [_join_words(words)]


def line_break(words, budget):
    if advance(_join_words(words)) <= budget:
        return None
    candidates = [(max(advance(line) for line in _lines(words, i)), i)
                  for i in range(1, len(words))]
    if not candidates:
        return None
    cost, index = min(candidates)
    return index if cost <= budget else -1


def make_phrases(segments, width=1080, height=1920):
    phrases, counts = [], {"measured_words": 0, "estimated_words": 0}
    budget = width * .86 / font_size(width, height)
    for segment in sorted(segments, key=lambda s: s["start_ms"]):
        words = match_words(segment["text"], segment.get("words"), segment["start_ms"], segment["end_ms"],
                            include_separators=True)
        measured = words is not None
        spans = segment.get("spans") or []
        words = words or estimated_words(segment["text"], spans or [(segment["start_ms"], segment["end_ms"])])
        counts["measured_words" if measured else "estimated_words"] += len(words)
        groups, group = [], []
        for word in words:
            if group and (len(group) >= MAX_WORDS or word["end_ms"] - group[0]["start_ms"] > MAX_PHRASE_MS
                          or word["start_ms"] - group[-1]["end_ms"] >= PAUSE_MS
                          or re.search(r"[.!?…]$", group[-1]["text"])
                          or (measured and re.search(r"[。｡！？]$", group[-1]["text"]))
                          or (measured and QUOTED_CJK_SENTENCE_END.search(group[-1]["text"])
                              and any(group[-1]["end_ms"] <= left_end < right_start <= word["start_ms"]
                                      for (_, left_end), (right_start, _) in zip(spans, spans[1:])))
                          or line_break(group + [word], budget) == -1):
                groups.append(group)
                group = []
            group.append(word)
        if group:
            groups.append(group)
        for group in groups:
            index = line_break(group, budget)
            # Shrink an unusually long unbreakable token to fit the safe width.
            longest = max(advance(line) for line in _lines(group, index))
            scale = min(1, budget / max(1, longest))
            phrases.append({"id": str(len(phrases)), "start_ms": group[0]["start_ms"], "end_ms": group[-1]["end_ms"],
                            "words": group, "break": index, "scale": scale, "measured": measured,
                            "text": _join_words(group)})
    # Phrases from overlapping segments can interleave in time.
    phrases.sort(key=lambda phrase: phrase["start_ms"])
    # Concurrent speakers share one caption lane; never stack whole paragraphs.
    for current, following in zip(phrases, phrases[1:]):
        current["end_ms"] = min(current["end_ms"], following["start_ms"])
    return [p for p in phrases if p["end_ms"] > p["start_ms"]], counts


def plain_text(phrase):
    return "\n".join(_lines(phrase["words"], phrase["break"]))


def _escape(text):
    # ASS has executable override syntax. Full-width literals also neutralize
    # user text such as \\N / {\\pos(...)} without adding a line or changing style.
    return "".join(c for c in text if ord(c) >= 32).replace("\\", "＼").replace("{", "｛").replace("}", "｝")


def _stamp(ms):
    cs = max(0, round(ms / 10))
    return f"{cs // 360000:01}:{cs // 6000 % 60:02}:{cs // 100 % 60:02}.{cs % 100:02}"


def ass(phrases, width, height):
    size = font_size(width, height)
    margin = round(height * (.12 if height > width else .08))
    side = round(width * .07)
    rows = ["[Script Info]", "ScriptType: v4.00+", f"PlayResX: {width}", f"PlayResY: {height}",
            "WrapStyle: 2", "ScaledBorderAndShadow: yes", "", "[V4+ Styles]",
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
            f"Style: Speech,Arial,{size},&H00FFFFFF,&H0066E4FF,&H00141414,&H80000000,-1,0,0,0,100,100,0,0,1,{max(1, size * .055):.1f},1,2,{side},{side},{margin},1",
            "", "[Events]", "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"]
    for phrase in phrases:
        points = {phrase["start_ms"], phrase["end_ms"]}
        for word in phrase["words"]:
            points.update((max(phrase["start_ms"], min(phrase["end_ms"], word["start_ms"])),
                           max(phrase["start_ms"], min(phrase["end_ms"], word["end_ms"]))))
        for a, b in zip(sorted(points), sorted(points)[1:]):
            if _stamp(a) == _stamp(b):
                continue
            parts = [f"{{\\fs{size * phrase['scale']:.1f}}}"]
            for index, word in enumerate(phrase["words"]):
                if index:
                    parts.append(r"\N" if index == phrase["break"] else word["separator"])
                active = word["start_ms"] <= (a + b) / 2 < word["end_ms"]
                parts.append((r"{\1c&H66E4FF&}" if active else r"{\1c&HFFFFFF&}") + _escape(word["text"]))
            rows.append(f"Dialogue: 0,{_stamp(a)},{_stamp(b)},Speech,,0,0,0,,{''.join(parts)}")
    return "\n".join(rows) + "\n"
