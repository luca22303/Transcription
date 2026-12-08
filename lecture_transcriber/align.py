"""Word timing for the text shown in the app.

When a paragraph is played back, Whisper recognizes that piece of audio again
with word timestamps. The recognized words are matched to the displayed
(possibly edited) words; words without a match - e.g. "§" for spoken
"Paragraf" or words you typed yourself - get times in between their
neighbours.
"""

from __future__ import annotations

import difflib
import re
from typing import List, Sequence, Tuple


def _key(word: str) -> str:
    return re.sub(r"[^\w§]", "", word.lower())


def map_word_times(display: str, recognized: Sequence[Tuple[str, float, float]],
                   span: Tuple[float, float]) -> List[List[float]]:
    """[start, end] for every whitespace-separated word of `display`."""
    words = display.split()
    if not words:
        return []
    rec = [(w, a, b) for w, a, b in recognized if _key(w)]
    times: List[List[float]] = [None] * len(words)  # type: ignore[list-item]
    sm = difflib.SequenceMatcher(a=[_key(w) for w in words], b=[_key(w) for w, _, _ in rec], autojunk=False)
    for block in sm.get_matching_blocks():
        for k in range(block.size):
            _w, a, b = rec[block.b + k]
            times[block.a + k] = [a, b]
    # Fill gaps between known words, proportional to word length.
    lo, hi = span
    i = 0
    while i < len(words):
        if times[i] is not None:
            i += 1
            continue
        j = i
        while j < len(words) and times[j] is None:
            j += 1
        n = j - i
        if i > 0 and j < len(words):   # between two known words
            a, b = times[i - 1][1], times[j][0]
        elif j < len(words):           # at the start: right before the first known word
            b = times[j][0]
            a = max(lo, b - 0.35 * n)
        elif i > 0:                    # at the end: right after the last known word
            a = times[i - 1][1]
            b = min(hi, a + 0.35 * n)
        else:                          # nothing recognized: spread over the span
            a, b = lo, hi
        if b < a:
            b = a
        total = sum(len(w) + 1 for w in words[i:j])
        t = a
        for k in range(i, j):
            d = (b - a) * (len(words[k]) + 1) / total if total else 0
            times[k] = [t, t + d]
            t += d
        i = j
    # Monotonic and sane.
    last = lo
    for t in times:
        t[0] = max(t[0], last)
        t[1] = max(t[1], t[0])
        last = t[0]
    return [[round(a, 3), round(b, 3)] for a, b in times]
