#!/usr/bin/env python3
"""Gregorian chant in Gregorio's gabc, as modern notation in MusicXML (which MuseScore opens).

    gabc2musicxml.py chant.gabc [chant.musicxml]
    gabc2musicxml.py --self-test

Each note is a stemless quarter, a punctum with a mora a dotted one; the notes of one syllable are slurred; the
divisions become breath, short, single and double bars. The do of a C clef is written as C5 and the fa of an F clef
as F4. Rhythm signs other than the mora, liquescence and adiastematic neumes (nabc) are not carried over: check the
result against the chant."""
import re
import sys
from xml.sax.saxutils import escape

STEPS = "CDEFGAB"
HEIGHTS = "abcdefghijklm"
LINES = {1: "d", 2: "f", 3: "h", 4: "j"}
SPECIAL = {"V/": "℣", "R/": "℟", "A/": "℣", "ae": "æ", "oe": "œ", "'ae": "ǽ", "'oe": "œ́", "*": "*", "+": "†"}
BARS = {",": "tick", "`": "tick", ";": "short", ":": "regular", "::": "light-light"}


def text_of(raw):
    """A syllable's words without gabc's markup."""
    raw = re.sub(r"<sp>(.*?)</sp>", lambda m: SPECIAL.get(m[1], m[1]), raw)
    raw = re.sub(r"<(alt|nlba|eu)>.*?</\1>|<[^>]*>|\[[^\]]*\]|[{}]", "", raw)
    return raw


def parse(source):
    """Returns (headers, events): ("note", step, octave, alter, long, syllable) and ("bar", style, syllable)."""
    head, sep, body = source.partition("%%")
    if not sep:
        raise ValueError("no %% line: this does not look like a gabc file")
    headers = dict(re.findall(r"^\s*([\w-]+)\s*:\s*([^;]*);", head, re.M))
    body = re.sub(r"(?m)%.*$", "", body)
    events, clef, flat_key, flats = [], ("c", "j"), False, {}
    number = 0
    for text, notes in re.findall(r"([^()]*)\(([^()]*)\)", body):
        starts_word = text[:1].isspace()
        if starts_word:
            flats = {}
        words = " ".join(text_of(text).split())
        notes = re.sub(r"\[[^\]]*\]", "", notes.split("|")[0])
        number += 1
        syllable = {"n": number, "text": words, "new": starts_word or not events}
        i = 0
        while i < len(notes):
            c = notes[i]
            m = re.match(r"([cf])(b?)([1-4])", notes[i:])
            if m:
                clef, flat_key, flats = (m[1], LINES[int(m[3])]), bool(m[2]), {}
                i += len(m[0])
                continue
            if c in ",`;:":
                mark = "::" if notes[i:i + 2] == "::" else c
                events.append(("bar", BARS[mark], syllable))
                flats = {}
                i += len(mark)
                i += len(re.match(r"[0-9_']*", notes[i:])[0])
                continue
            height = c.lower()
            if height not in HEIGHTS:
                i += 1
                continue
            after = notes[i + 1:i + 2]
            if after in ("x", "y", "#"):
                flats[height] = {"x": -1, "y": 0, "#": 1}[after]
                i += 2
                continue
            if after == "+" or notes[i:i + 2] == "z0":
                i += 2
                continue
            mods = re.match(r"(?:[.'_~<>wWoOvVsSqrR=]|(?<=[_'])[0-9])*", notes[i + 1:])[0]
            step = HEIGHTS.index(height) - HEIGHTS.index(clef[1]) + (0 if clef[0] == "c" else 3)
            octave = (5 if clef[0] == "c" else 4) + step // 7
            name = STEPS[step % 7]
            alter = flats.get(height, -1 if flat_key and name == "B" else 0)
            repeats = max(1, mods.lower().count("s"), mods.lower().count("v"))
            for r in range(repeats):
                events.append(("note", name, octave, alter, "." in mods and r == repeats - 1, syllable))
            i += 1 + len(mods)
        if not any(e[-1] is syllable for e in events) and words:
            # Words with no note of their own (a verse number, an asterisk) are kept for the next syllable.
            syllable["carry"] = words
            events.append(("words", syllable))
    return headers, events


def musicxml(source):
    headers, events = parse(source)
    sung = []
    for e in events:
        if e[0] == "note" and (not sung or sung[-1] is not e[5]):
            sung.append(e[5])
    for i, s in enumerate(sung):
        first = s["new"]
        last = i + 1 == len(sung) or sung[i + 1]["new"]
        s["syllabic"] = "single" if first and last else "begin" if first else "end" if last else "middle"
    measures, current, carried = [], [], ""
    for i, e in enumerate(events):
        if e[0] == "words":
            carried = (carried + " " + e[1]["carry"]).strip()
        elif e[0] == "bar":
            if current:
                measures.append((current, e[1]))
                current = []
        else:
            _, step, octave, alter, long, s = e
            before = i > 0 and events[i - 1][0] == "note" and events[i - 1][5] is s
            after = i + 1 < len(events) and events[i + 1][0] == "note" and events[i + 1][5] is s
            out = f"<note><pitch><step>{step}</step>"
            out += f"<alter>{alter}</alter>" if alter else ""
            out += f"<octave>{octave}</octave></pitch><duration>{3 if long else 2}</duration><voice>1</voice>"
            out += f"<type>quarter</type>{'<dot/>' if long else ''}<stem>none</stem>"
            if before != after:
                out += f'<notations><slur type="{"start" if after else "stop"}"/></notations>'
            if not before and (s["text"] or carried):
                words = (carried + " " + s["text"]).strip()
                carried = ""
                out += f"<lyric><syllabic>{s['syllabic']}</syllabic><text>{escape(words)}</text></lyric>"
            current.append(out + "</note>")
    if current:
        measures.append((current, "light-heavy"))
    title = escape(headers.get("name", "Chant").strip())
    xml = ['<?xml version="1.0" encoding="UTF-8"?>',
           '<score-partwise version="3.1">', f"<work><work-title>{title}</work-title></work>",
           '<part-list><score-part id="P1"><part-name print-object="no">Voice</part-name></score-part></part-list>',
           '<part id="P1">']
    for n, (notes, bar) in enumerate(measures, 1):
        xml.append(f'<measure number="{n}" implicit="yes">')
        if n == 1:
            xml.append('<attributes><divisions>2</divisions><time print-object="no"><senza-misura/></time>'
                       '<clef><sign>G</sign><line>2</line></clef></attributes>')
        xml += notes
        xml.append(f'<barline location="right"><bar-style>{bar}</bar-style></barline></measure>')
    xml.append("</part></score-partwise>")
    return "\n".join(xml) + "\n"


def self_test():
    import xml.etree.ElementTree as ET
    chant = "name: Invented;\n%%\n(c4) La(j)tern(hi~) light.(g.) (::) O(ixiv//hi) <sp>V/</sp>() night(gsss) (f3) end(h.) (::)"
    root = ET.fromstring(musicxml(chant))
    notes = root.findall(".//note")
    got = [(n.findtext("pitch/step"), n.findtext("pitch/octave"), n.findtext("pitch/alter"), n.find("dot") is not None) for n in notes]
    assert got == [("C", "5", None, False), ("A", "4", None, False), ("B", "4", None, False),
                   ("G", "4", None, True), ("B", "4", "-1", False), ("A", "4", None, False),
                   ("B", "4", "-1", False), ("G", "4", None, False), ("G", "4", None, False),
                   ("G", "4", None, False), ("F", "4", None, True)], got
    assert [w.text for w in root.iter("text")] == ["La", "tern", "light.", "O", "℣ night", "end"]
    assert [s.text for s in root.iter("syllabic")][:3] == ["begin", "end", "single"]
    assert [b.text for b in root.iter("bar-style")] == ["light-light", "light-light"]
    print("ok")


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
    elif len(sys.argv) in (2, 3):
        out = sys.argv[2] if len(sys.argv) == 3 else re.sub(r"\.gabc$", "", sys.argv[1]) + ".musicxml"
        with open(sys.argv[1], encoding="utf-8") as f:
            result = musicxml(f.read())
        with open(out, "x", encoding="utf-8") as f:
            f.write(result)
        print(out)
    else:
        sys.exit(__doc__)
