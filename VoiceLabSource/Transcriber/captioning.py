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


def letters(text):
    return re.sub(r"[\W_]+", "", text.casefold())


def tokens(text):
    # Languages without spaces still need bounded captions.
    return re.findall(r"[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]|[^\s\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]+", text)


def number(value):
    return not isinstance(value, bool) and isinstance(value, (int, float)) and math.isfinite(value)


def match_words(text, words, start_ms, end_ms):
    """Project recognizer tokens onto display words, preserving measured times.

    Whisper subword tokens and punctuation/case changes are supported. Changed
    wording, incomplete evidence and invalid clocks must use the fallback.
    """
    if not isinstance(words, list) or not words:
        return None
    evidence, position, previous = [], 0, start_ms
    for word in words:
        if not isinstance(word, dict) or not isinstance(word.get("text"), str):
            return None
        a, b = word.get("start_ms"), word.get("end_ms")
        if not number(a) or not number(b) or not start_ms <= a <= b <= end_ms or a < previous:
            return None
        spelling = letters(word["text"])
        if spelling:
            evidence.append((position, position + len(spelling), a, b))
            position += len(spelling)
        previous = b
    if not evidence or "".join(letters(w["text"]) for w in words) != letters(text):
        return None
    out, position = [], 0
    for token in tokens(text):
        length = len(letters(token))
        covered = [w for w in evidence if w[0] < position + length and w[1] > position]
        position += length
        if not covered:
            if out:  # punctuation-only display token
                out[-1]["text"] += " " + token
                continue
            return None
        a, b = covered[0][2], covered[-1][3]
        if b <= a:
            return None
        # A coarse ASR run covering multiple words is not word evidence.
        if out and a < out[-1]["end_ms"]:
            return None
        out.append({"text": token, "start_ms": a, "end_ms": b})
    return out or None


def estimated_words(text, spans):
    """Bounded fallback, never assign a word across a capture/speech gap."""
    words = tokens(text)
    spans = [(a, b) for a, b in spans if number(a) and number(b) and b > a]
    if not words or not spans:
        return []
    total = sum(b - a for a, b in spans)
    weights = [max(1, len(letters(w))) for w in words]
    total_weight = sum(weights)
    used, out = 0, []
    for text, weight in zip(words, weights):
        middle = (used + weight / 2) / total_weight * total
        before = 0
        for a, b in spans:
            if middle < before + b - a or (a, b) == spans[-1]:
                start = max(a, a + used / total_weight * total - before)
                end = min(b, a + (used + weight) / total_weight * total - before)
                out.append({"text": text, "start_ms": start, "end_ms": min(b, max(start + 1, end))})
                break
            before += b - a
        used += weight
    return out


def font_size(width, height):
    return max(10, round(min(width * .055, height * .065)))


def advance(text):
    """Conservative glyph budget; libass must not auto-wrap a third line."""
    return sum(1.05 if unicodedata.east_asian_width(c) in ("W", "F") else
               .35 if c.isspace() else .8 if c.isupper() else .7 for c in text)


def line_break(words, budget):
    if advance(" ".join(words)) <= budget:
        return None
    candidates = [(max(advance(" ".join(words[:i])), advance(" ".join(words[i:]))), i)
                  for i in range(1, len(words))]
    if not candidates:
        return None
    cost, index = min(candidates)
    return index if cost <= budget else -1


def make_phrases(segments, width=1080, height=1920):
    phrases, counts = [], {"measured_words": 0, "estimated_words": 0}
    budget = width * .86 / font_size(width, height)
    for segment in sorted(segments, key=lambda s: s["start_ms"]):
        words = match_words(segment["text"], segment.get("words"), segment["start_ms"], segment["end_ms"])
        measured = words is not None
        words = words or estimated_words(segment["text"], segment.get("spans") or [(segment["start_ms"], segment["end_ms"])])
        counts["measured_words" if measured else "estimated_words"] += len(words)
        groups, group = [], []
        for word in words:
            if group and (len(group) >= MAX_WORDS or word["end_ms"] - group[0]["start_ms"] > MAX_PHRASE_MS
                          or word["start_ms"] - group[-1]["end_ms"] >= PAUSE_MS
                          or re.search(r"[.!?…]$", group[-1]["text"])
                          or line_break([w["text"] for w in group + [word]], budget) == -1):
                groups.append(group)
                group = []
            group.append(word)
        if group:
            groups.append(group)
        for group in groups:
            index = line_break([w["text"] for w in group], budget)
            # Shrink an unusually long unbreakable token to fit the safe width.
            longest = max(advance(" ".join(w["text"] for w in group[:index])),
                          advance(" ".join(w["text"] for w in group[index:]))) if index else advance(" ".join(w["text"] for w in group))
            scale = min(1, budget / max(1, longest))
            phrases.append({"id": str(len(phrases)), "start_ms": group[0]["start_ms"], "end_ms": group[-1]["end_ms"],
                            "words": group, "break": index, "scale": scale, "measured": measured,
                            "text": " ".join(w["text"] for w in group)})
    # Concurrent speakers share one caption lane; never stack whole paragraphs.
    for current, following in zip(phrases, phrases[1:]):
        current["end_ms"] = min(current["end_ms"], following["start_ms"])
    return [p for p in phrases if p["end_ms"] > p["start_ms"]], counts


def plain_text(phrase):
    words = [w["text"] for w in phrase["words"]]
    index = phrase["break"]
    return " ".join(words) if not index else " ".join(words[:index]) + "\n" + " ".join(words[index:])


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
                    parts.append(r"\N" if index == phrase["break"] else " ")
                active = word["start_ms"] <= (a + b) / 2 < word["end_ms"]
                parts.append((r"{\1c&H66E4FF&}" if active else r"{\1c&HFFFFFF&}") + _escape(word["text"]))
            rows.append(f"Dialogue: 0,{_stamp(a)},{_stamp(b)},Speech,,0,0,0,,{''.join(parts)}")
    return "\n".join(rows) + "\n"
