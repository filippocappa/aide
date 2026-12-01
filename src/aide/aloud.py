"""Text as it should be read aloud (2026-12-01). A lesson's Italian came out hard to follow: "Art. 2351(4)", "S.p.A.",
"ad es.", "20%" and "€50,000" were read badly, and the translation's English glosses in brackets ("(voting caps)") were
read in brackets with Italian sounds. `aloud(text, lang, source)` writes them as they're said: the articles, the
company forms (in full) and the abbreviations in words, numbers, percentages, euros and fractions in words (Italian),
and the glosses (a short bracket whose words are in `source`, the English the text was translated from) kept as an
aside between commas, the course being in English; with the language left to it, the voice reads them in English.

Used before ElevenLabs reads a lesson (speech.py); it changes only what's heard, never what's shown."""

import re

from num2words import num2words

# Company forms, as they're said (Italian: in full; spelt out, they came out wrong)
_FORMS_IT = [(r"S\.?a\.?p\.?a\.", "società in accomandita per azioni"),
             (r"S\.?r\.?l\.?s\.", "società a responsabilità limitata semplificata"),
             (r"S\.?r\.?l\.?", "società a responsabilità limitata"), (r"S\.?p\.?A\.?", "società per azioni"),
             (r"S\.?n\.?c\.?", "società in nome collettivo"), (r"S\.?a\.?s\.?", "società in accomandita semplice")]
_FORMS_EN = [(r"S\.?a\.?p\.?a\.", "S.A.P.A."), (r"S\.?r\.?l\.?s\.", "S.R.L.S."), (r"S\.?r\.?l\.?", "S.R.L."),
             (r"S\.?p\.?A\.?", "S.P.A.")]
_ABBR_IT = [(r"\bad es\.", "ad esempio"), (r"\bes\.(?=\s)", "esempio"), (r"\becc\.", "eccetera"),
            (r"\bcfr\.", "confronta"), (r"\bc\.\s?c\.", "codice civile"), (r"\bp\.\s?es\.", "per esempio"),
            (r"\bn\.\s?(?=\d)", "numero "), (r"\bpar\.\s?(?=\d)", "paragrafo "), (r"\bpag\.\s?(?=\d)", "pagina "),
            (r"\bpp?\.\s?(?=\d)", "pagina "), (r"\bvs\.?(?=\s)", "contro"), (r"\bmln\b", "milioni"),
            (r"\bmld\b", "miliardi"), (r"\bdott\.", "dottor"), (r"\bprof\.", "professor")]
_ABBR_EN = [(r"\be\.g\.,?", "for example"), (r"\bi\.e\.,?", "that is"), (r"\betc\.", "and so on"),
            (r"\bvs\.?(?=\s)", "versus"), (r"\bp\.\s?(?=\d)", "page ")]
_SUFFIXES = "bis|ter|quater|quinquies|sexies|septies|octies|novies|decies|undecies|duodecies|terdecies|" \
            "quaterdecies|quinquiesdecies|sexiesdecies|septiesdecies"
_ARTICLE = re.compile(rf"\b(Artt?|Arts?|Articles?|Articol[oi])\.?\s*(\d+)(?:[-\s]?({_SUFFIXES}))?"
                      rf"(?:\s*\((\d+)\)|\s*,?\s*(?:c\.|co\.|comma|para\.?|paragraph)\s*(\d+))?", re.I)
_FRACTIONS_IT = {(1, 2): "metà", (1, 3): "un terzo", (2, 3): "due terzi", (1, 4): "un quarto",
                 (3, 4): "tre quarti", (1, 5): "un quinto", (2, 5): "due quinti", (1, 10): "un decimo",
                 (1, 20): "un ventesimo", (1, 40): "un quarantesimo"}
_DEN_IT = {2: "mezzi", 3: "terzi", 4: "quarti", 5: "quinti", 10: "decimi", 20: "ventesimi", 40: "quarantesimi"}


def aloud(text: str, lang: str, source: str = "") -> str:
    """`text` ("it" or "en") as it's said; `source`: the text it was translated from, for the glosses."""
    if lang == "it":
        text = _glosses(text, source)
    text = _ARTICLE.sub(lambda m: _article(m, lang), text)
    for pattern, said in (_FORMS_IT if lang == "it" else _FORMS_EN):
        text = re.sub(rf"(?<![\w.]){pattern}(?!\w)", said, text, flags=re.I)
    for pattern, said in (_ABBR_IT if lang == "it" else _ABBR_EN):
        text = re.sub(pattern, said, text, flags=re.I)
    if lang == "it":
        text = _numbers_it(text)
    return re.sub(r"[ \t]{2,}", " ", text).strip()


def _glosses(text: str, source: str) -> str:
    """"azioni senza voto (no vote) e" → "azioni senza voto, no vote, e": a bracket of at most five words with no
    digits, each of whose words is in the English it came from, said as an aside."""
    english = {w.casefold() for w in re.findall(r"[A-Za-z']+", source)}
    if not english:
        return text

    def gloss(m: re.Match) -> str:
        words = re.findall(r"[A-Za-z']+", m.group(1))
        inner = m.group(1).strip()
        if not words or len(words) > 5 or re.search(r"\d", inner) or re.search(r"[^\sA-Za-z'\-/,]", inner):
            return m.group(0)
        if not all(w.casefold() in english for w in words):
            return m.group(0)
        after = text[m.end():m.end() + 1]
        return f", {inner}" + ("" if not after or after in ".,;:!?)" else ",")
    return re.sub(r"\s*\(([^()\n]{1,60})\)", gloss, text)


def _article(m: re.Match, lang: str) -> str:
    word, number, suffix, para = m.group(1), m.group(2), m.group(3), m.group(4) or m.group(5)
    plural = word.casefold() in ("artt", "arts", "articles", "articoli")
    if lang == "it":
        out = ("articoli " if plural else "articolo ") + number + (f" {suffix.lower()}" if suffix else "")
        return out + (f", comma {para}" if para else "")
    out = ("Articles " if plural else "Article ") + number + (f" {suffix.lower()}" if suffix else "")
    return out + (f", paragraph {para}" if para else "")


_EURO = re.compile(r"€\s?(\d[\d.,]*)\s?(M|k|K|mln|milioni|mila|miliardi|bn|B)?\b")
_PERCENT = re.compile(r"(\d[\d.,]*)\s?%")
_FRACTION = re.compile(r"(?<![\d/])(\d{1,2})/(\d{1,3})(?![\d/])")
_ORDINAL = re.compile(r"\b(\d{1,3})(?:°|ª|º)")
_NUMBER = re.compile(r"(?<![\w.,])\d[\d.,]*(?![\w])")


def _value(s: str) -> float | int | None:
    """"50,000" or "50.000" (thousands), "4.4" or "4,4" (a decimal), "0,1" → the number."""
    s = s.rstrip(".,")
    if re.fullmatch(r"\d{1,3}(?:[.,]\d{3})+", s) and not re.fullmatch(r"0[.,]\d{3}", s):
        return int(re.sub(r"[.,]", "", s))
    if re.fullmatch(r"\d+", s):
        return int(s)
    if re.fullmatch(r"\d+[.,]\d+", s):
        return float(s.replace(",", "."))
    return None


def _it(n: float | int) -> str:
    """A number in Italian words: "4.4" → "quattro virgola quattro", "0.05" → "zero virgola zero cinque"."""
    if isinstance(n, float) and not n.is_integer():
        whole, _, dec = f"{n}".partition(".")
        after = " ".join(num2words(int(d), lang="it") for d in dec) if dec.startswith("0") or len(dec) > 2 \
            else num2words(int(dec), lang="it")
        return f"{num2words(int(whole), lang='it')} virgola {after}"
    return num2words(int(n), lang="it")


def _numbers_it(text: str) -> str:
    def euro(m: re.Match) -> str:
        n = _value(m.group(1))
        if n is None:
            return m.group(0)
        scale = (m.group(2) or "").casefold()
        word = {"m": " milioni di euro", "mln": " milioni di euro", "milioni": " milioni di euro",
                "k": " mila euro", "mila": " mila euro", "bn": " miliardi di euro", "b": " miliardi di euro",
                "miliardi": " miliardi di euro"}.get(scale, " euro")
        if scale in ("k", "mila") and n == int(n):
            return num2words(int(n) * 1000, lang="it") + " euro"
        if scale in ("m", "mln", "milioni") and n == 1:
            return "un milione di euro"
        return _it(n) + word

    def percent(m: re.Match) -> str:
        n = _value(m.group(1))
        return m.group(0) if n is None else _it(n) + " per cento"

    def fraction(m: re.Match) -> str:
        a, b = int(m.group(1)), int(m.group(2))
        if (a, b) in _FRACTIONS_IT:
            return _FRACTIONS_IT[(a, b)]
        if b in _DEN_IT and a > 1:
            return f"{num2words(a, lang='it')} {_DEN_IT[b]}"
        return m.group(0)

    def ordinal(m: re.Match) -> str:
        return num2words(int(m.group(1)), lang="it", to="ordinal")

    def number(m: re.Match) -> str:
        n = _value(m.group(0))
        tail = m.group(0)[len(m.group(0).rstrip(".,")):]
        return m.group(0) if n is None else _it(n) + tail

    text = _EURO.sub(euro, text)
    text = _PERCENT.sub(percent, text)
    text = _FRACTION.sub(fraction, text)
    text = _ORDINAL.sub(ordinal, text)
    return _NUMBER.sub(number, text)
