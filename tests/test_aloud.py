from aide.aloud import aloud

SOURCE = "Shares with no vote, limited vote, half the capital, multiple votes, voting caps and staggered voting."


def test_italian_is_written_as_its_said():
    text = ("Azioni senza voto (no vote) e a voto limitato (limited) (Art. 2351(4)): fino a 10 voti per azione "
            "(riforma 2024), solo nelle S.p.A. non quotate; ad es. il 20% o la metà (half). Capitale €50,000.")
    out = aloud(text, "it", SOURCE)
    assert "senza voto, no vote, e a voto limitato, limited," in out and "la metà, half. Capitale" in out
    assert "(riforma duemilaventiquattro)" in out  # not a gloss: it has a number
    assert "articolo duemilatrecentocinquantuno, comma quattro" in out
    assert "dieci voti" in out and "solo nelle società per azioni non quotate" in out and "ad esempio" in out
    assert "venti per cento" in out and "cinquantamila euro" in out


def test_italian_numbers_fractions_and_abbreviations():
    assert aloud("un terzo è 1/3, due terzi 2/3", "it") == "un terzo è un terzo, due terzi due terzi"
    assert aloud("€4.4M", "it") == "quattro virgola quattro milioni di euro"
    assert aloud("Artt. 2380-bis e 2409 c.c.", "it") == "articoli duemilatrecentottanta bis e duemilaquattrocentonove codice civile"
    assert aloud("le S.r.l. e le s.r.l.s.", "it") == "le società a responsabilità limitata e le società a responsabilità limitata semplificata"
    assert aloud("Sassari, n. 3 ecc.", "it") == "Sassari, numero tre eccetera"


def test_english_keeps_its_numbers_and_glosses():
    assert aloud("Art. 2351(4), e.g. 20% (half)", "en", SOURCE) == "Article 2351, paragraph 4, for example 20% (half)"
