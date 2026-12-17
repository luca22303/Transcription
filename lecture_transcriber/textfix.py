"""Clean-up of recognized text before it is written.

* Legal citations in the usual German notation:
  "Paragraf 823 Absatz 1 Satz 2 BGB" -> "§ 823 Abs. 1 S. 2 BGB",
  "Paragrafen 823 und 826" -> "§§ 823 und 826",
  "Artikel 20 Absatz 3 Grundgesetz" -> "Art. 20 Abs. 3 GG".
* Corrections the user saved in the app ("Eigen Wert" -> "Eigenwert"),
  stored in <Vorlesungen>/.korrekturen.json and applied to every new text.
"""

from __future__ import annotations

import json
import re
import threading
from pathlib import Path
from typing import List, Optional

# --- legal citations ---------------------------------------------------------
_NUMBER_WORDS = {
    "eins": "1", "zwei": "2", "drei": "3", "vier": "4", "fünf": "5", "sechs": "6",
    "sieben": "7", "acht": "8", "neun": "9", "zehn": "10", "elf": "11", "zwölf": "12",
}
_ORDINALS = {"erste": "1", "zweite": "2", "dritte": "3", "vierte": "4", "fünfte": "5"}
_PARTS = {
    "absatz": "Abs.", "abs.": "Abs.", "satz": "S.", "s.": "S.", "nummer": "Nr.", "nr.": "Nr.",
    "halbsatz": "Hs.", "hs.": "Hs.", "alternative": "Alt.", "alt.": "Alt.",
    "variante": "Var.", "var.": "Var.", "buchstabe": "lit.", "lit.": "lit.",
}
# Spelling as Whisper tends to write it -> correct abbreviation.
_LAWS = {
    "BGB": "BGB", "STGB": "StGB", "GG": "GG", "ZPO": "ZPO", "STPO": "StPO", "HGB": "HGB",
    "VWGO": "VwGO", "VWVFG": "VwVfG", "GMBHG": "GmbHG", "AKTG": "AktG", "EGBGB": "EGBGB",
    "BVERFGG": "BVerfGG", "OWIG": "OWiG", "BAUGB": "BauGB", "BIMSCHG": "BImSchG",
    "INSO": "InsO", "UWG": "UWG", "AGG": "AGG", "AEUV": "AEUV", "EUV": "EUV", "EMRK": "EMRK",
    "DSGVO": "DSGVO", "GVG": "GVG", "FAMFG": "FamFG", "ZVG": "ZVG", "PRODHAFTG": "ProdHaftG",
    "STVG": "StVG", "STVO": "StVO", "WEG": "WEG", "BDSG": "BDSG", "AO": "AO", "SGB": "SGB",
    "VVG": "VVG", "ARBGG": "ArbGG", "KSCHG": "KSchG", "TZBFG": "TzBfG", "BETRVG": "BetrVG",
    "BVERFG": "BVerfG", "BGH": "BGH", "BVERWG": "BVerwG", "EUGH": "EuGH", "BAG": "BAG",
}
_LAW_NAMES = [
    (r"(?:des\s+)?Bürgerlichen\s+Gesetzbuch(?:e?s)?|Bürgerliche[sn]?\s+Gesetzbuch", "BGB"),
    (r"(?:des\s+)?Grundgesetz(?:e?s)?", "GG"),
    (r"(?:des\s+)?Strafgesetzbuch(?:e?s)?", "StGB"),
    (r"(?:der\s+)?Strafprozessordnung", "StPO"),
    (r"(?:der\s+)?Zivilprozessordnung", "ZPO"),
    (r"(?:des\s+)?Handelsgesetzbuch(?:e?s)?", "HGB"),
    (r"(?:der\s+)?Verwaltungsgerichtsordnung", "VwGO"),
    (r"(?:des\s+)?Verwaltungsverfahrensgesetz(?:e?s)?", "VwVfG"),
]

_HEAD = re.compile(r"(?<![\w§])(Paragra(?:f|ph)(?:en|s)?|§§?|Artikeln?|Art\.)\s*(?=\d)", re.I)
_UNIT = re.compile(r"(\d+)(?:\s?([a-z])(?![\wäöüß.]))?", re.I)
_NUM = r"(\d+|eins|zwei|drei|vier|fünf|sechs|sieben|acht|neun|zehn|elf|zwölf)(?![\wäöüß])"
_PART = re.compile(
    r",?\s+(Absatz|Abs\.|Satz|S\.|Nummer|Nr\.|Halbsatz|Hs\.|Alternative|Alt\.|Variante|Var\.)\s+" + _NUM
    + r"|,?\s+(Buchstabe|lit\.)\s+([a-z])(?![\wäöüß])"
    + r"|,?\s+(erste|zweite|dritte|vierte|fünfte)n?\s+(Alternative|Variante|Halbsatz)",
    re.I,
)
_FOLLOWING = re.compile(r"\s*(?:\bff\.?|\bf\.(?!\w)|\s+folgende(?:n)?\b)", re.I)
_LIST = re.compile(r"(\s*,\s*|\s+(?:und|oder|bis)\s+)(?=\d)", re.I)
_LAW = re.compile(
    r"\s+(?:(" + "|".join(n for n, _ in _LAW_NAMES) + r")|((?:[A-Za-z]\.){2,}|[A-Za-z]{2,12}))(?![\wäöüß])"
)
_IVM = re.compile(r"\s+(?:in\s+Verbindung\s+mit|i\.\s?V\.\s?m\.?)\s+(?=(?:Paragra|§|Art|\d))", re.I)


def _law(match: re.Match) -> Optional[str]:
    if match.group(1):
        for pattern, abbr in _LAW_NAMES:
            if re.fullmatch(pattern, match.group(1)):
                return abbr
    token = match.group(2) or ""
    if token.islower():  # "weg", "ao" are ordinary words
        return None
    return _LAWS.get(token.replace(".", "").upper())


def _citation(text: str, pos: int, head: str):
    """Parse one citation starting at `pos` (after the head).

    Returns (citation, end, law) - law is the abbreviation found after it or None.
    """
    units, plural = [], head.lower().startswith(("paragrafen", "paragraphen", "§§", "artikeln"))
    while True:
        m = _UNIT.match(text, pos)
        if not m:
            break
        unit = m.group(1) + (m.group(2).lower() if m.group(2) else "")
        pos = m.end()
        while True:  # Abs. 1 S. 2 Nr. 3 ...
            p = _PART.match(text, pos)
            if not p:
                break
            if p.group(1):
                num = _NUMBER_WORDS.get(p.group(2).lower(), p.group(2))
                unit += f" {_PARTS[p.group(1).lower()]} {num}"
            elif p.group(3):
                unit += f" lit. {p.group(4).lower()}"
            else:
                unit += f" {_PARTS[p.group(6).lower()]} {_ORDINALS[p.group(5).lower()]}"
            pos = p.end()
        f = _FOLLOWING.match(text, pos)
        if f:
            unit += " ff."
            plural = True
            pos = f.end()
        has_parts = " " in unit
        while True:
            sep = _LIST.match(text, pos)
            if not sep:
                break
            word = sep.group(1).strip()
            joiner = ", " if word == "," else f" {word} "
            nxt = re.match(r"\d+(?![\w])", text[sep.end():])
            # "§ 823 Abs. 1 und 2": a small number after a part continues the part.
            if has_parts and nxt and int(nxt.group()) <= 12:
                unit += joiner + nxt.group()
                pos = sep.end() + nxt.end()
                continue
            break
        units.append(unit)
        if not sep:
            break
        units.append(joiner)
        plural = True
        pos = sep.end()
    if not units:
        return None, pos, None
    is_article = head.lower().startswith("art")
    out = ("Art. " if is_article else ("§§ " if plural else "§ ")) + "".join(units)
    found = None
    law = _LAW.match(text, pos)
    if law:
        abbr = _law(law)
        if abbr:
            out += " " + abbr
            pos = law.end()
            found = abbr
    return out, pos, found


# Upper-case spellings of mixed-case abbreviations anywhere in the text: "STGB" -> "StGB".
_CASE = re.compile(r"\b(" + "|".join(k for k, v in _LAWS.items() if k != v) + r")\b")


# Whisper often drops the spoken word "Paragraf" and writes just the number
# ("823 Absatz 1", "433 BGB"). A bare number counts as a citation if it is
# followed by "Absatz"/"Abs." or by a law. Not after words like "Seite".
_BARE = re.compile(r"(?<![\w§.,:/-])(?=\d{1,4}(?!\d|[.,]\d))")
_PREV_WORD = re.compile(r"(\S+)\s*$")
_NOT_AFTER = {
    "kapitel", "seite", "seiten", "s", "folie", "folien", "abschnitt", "nummer", "nr", "randnummer",
    "rn", "rdnr", "zeile", "teil", "band", "fall", "aufgabe", "übung", "jahr", "jahre", "jahren",
    "minute", "minuten", "uhr", "prozent", "euro", "absatz", "abs", "satz", "halbsatz", "hs",
    "alternative", "alt", "variante", "var", "buchstabe", "lit", "artikel", "art", "paragraf",
    "paragraph", "paragrafen", "paragraphen", "§", "§§",
}
# Laws cited by article, not by paragraph.
_ARTICLE_LAWS = {"GG", "AEUV", "EUV", "EMRK", "DSGVO", "EGBGB"}


def _bare_citation(text: str, pos: int):
    """A citation without "Paragraf" starting at `pos`, or (None, pos)."""
    prev = _PREV_WORD.search(text[max(0, pos - 40):pos])
    if prev and prev.group(1).lower().rstrip(".:,") in _NOT_AFTER:
        return None, pos
    citation, end, law = _citation(text, pos, "§")
    if citation is None or (law is None and " Abs. " not in citation):
        return None, pos
    if law is not None and text[end:end + 1] == "-":  # "2023 BGB-Reform"
        return None, pos
    if law in _ARTICLE_LAWS:
        citation = "Art. " + citation.split(" ", 1)[1]
    return citation, end


def format_legal(text: str) -> str:
    """German legal citation style for recognized speech."""
    text = _CASE.sub(lambda m: _LAWS[m.group(1)], text)
    text = re.sub(r"§(?=\d)", "§ ", text)
    starts = [(m.start(), 0, m) for m in _HEAD.finditer(text)]
    starts += [(m.start(), 1, m) for m in _BARE.finditer(text)]
    out, pos = [], 0
    for start, bare, m in sorted(starts, key=lambda x: (x[0], x[1])):
        if start < pos:
            continue
        if bare:
            citation, end = _bare_citation(text, start)
        else:
            citation, end, _law_found = _citation(text, m.end(), m.group(1))
        if citation is None:
            continue
        out.append(text[pos:start])
        out.append(citation)
        pos = end
        ivm = _IVM.match(text, pos)
        if ivm:
            out.append(" i.V.m. ")
            pos = ivm.end()
    out.append(text[pos:])
    return "".join(out)


# --- user corrections ----------------------------------------------------------
def _pattern(term: str) -> re.Pattern:
    words = [re.escape(w) for w in term.split()]
    return re.compile(r"(?<![\w])" + r"\s+".join(words) + r"(?![\w])", re.I)


class Corrections:
    """Replacements the user saved, applied to all future transcripts."""

    def __init__(self, path: Path):
        self.path = Path(path)
        self._lock = threading.Lock()
        self._cache = None
        self._mtime = None

    def items(self) -> List[dict]:
        with self._lock:
            try:
                mtime = self.path.stat().st_mtime
            except OSError:
                return []
            if mtime != self._mtime:
                try:
                    data = json.loads(self.path.read_text("utf-8"))
                    self._cache = [d for d in data if isinstance(d, dict) and d.get("from")]
                except (OSError, ValueError):
                    self._cache = []
                self._mtime = mtime
            return [dict(d) for d in self._cache]

    def _save(self, items: List[dict]):
        tmp = self.path.with_name(self.path.name + ".tmp")
        tmp.write_text(json.dumps(items, ensure_ascii=False, indent=2), "utf-8")
        tmp.replace(self.path)

    def add(self, source: str, target: str) -> List[dict]:
        source, target = " ".join(source.split()), " ".join(target.split())
        if not source or source.lower() == target.lower():
            return self.items()
        items = [d for d in self.items() if d["from"].lower() != source.lower()]
        items.append({"from": source, "to": target})
        self._save(items)
        return self.items()

    def remove(self, source: str) -> List[dict]:
        items = [d for d in self.items() if d["from"].lower() != source.strip().lower()]
        self._save(items)
        return self.items()

    def apply(self, text: str) -> str:
        for d in self.items():
            text = _pattern(d["from"]).sub(lambda m, to=d["to"]: to, text)
        return " ".join(text.split())


def fix_text(text: str, corrections: Optional[Corrections] = None, legal: bool = True) -> str:
    if legal:
        text = format_legal(text)
    if corrections is not None:
        text = corrections.apply(text)
    return text
