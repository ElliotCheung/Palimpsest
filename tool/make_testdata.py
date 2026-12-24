#!/usr/bin/env python3
"""Writes five of the made-up files in testdata/.

widths.pdf: one page set in a font that is in the file whole, while the file
lists widths only for the letters its text uses (as Word and many PDF
libraries write a font they do not cut down). A letter typed anew has no
listed width, so its width has to come from the font itself; a reader that
takes the file's default instead sets it a whole em wide.

journal.pdf: two pages laid out the way two kinds of real file are, with
made-up words. Page 1 is a journal's page: a running head over two columns,
lines with no space characters (the room between words is a kern), one line
squeezed with a letter spacing that a kern takes back after each letter, a
paragraph that goes on from the foot of the left column at the head of the
right one, small print at the foot, and a page number. Page 2 is a thesis
page as a browser prints it: lines twice their size apart, an empty line
written as a single space.

pages.pdf: a small book of five pages, for text that runs from page to page.
Two chapters open with a large heading over text that starts lower than on the
other pages; the pages between have a running head. One paragraph is cut by the
foot of page 1 and one by that of page 3, while page 2 ends with a whole one.
Page 3 has a heading in its text and a note under a rule, and page 4, the last
of its chapter, has room. The font of the text goes by one name on pages 1, 2
and 5 and by another on pages 3 and 4. A phrase near the foot of page 1 is in a
font that page 2 does not have (it knows another by that name), and one near
the foot of page 2 is in a colour space that only page 2 names.

list.pdf: three low pages with a list on them, for items that run from page to
page. The number of each item is a piece of text of its own, out at the left
edge where the running text starts. That text fills page 1, and its last line
stands at the head of page 2, right over the number of the first item. An item
is cut by the foot of page 2, and page 3 has items only.

links.pdf: a short paper of four pages, for what goes along with text. Its
citations, contents and note marks are links over the page, written as LaTeX
writes them: a citation that is broken over a line end has two. They lead to
named places, one of them to a place given outright, and so do the entries of
the document's outline. The list of references runs from page 3 to page 4. Some
words are underlined, some of them over a line end, and some struck out; notes
stand under a rule at the foot of pages 1 and 2, and the mark of the first is in
the last line of page 1. A few words on page 2 are highlighted, with a comment,
the way a reader's program does it.

    python3 tool/make_testdata.py /path/to/lmroman10-regular.otf

Latin Modern Roman is under the GUST Font License, which allows passing it
on. Nothing else is needed: the font's tables are read here.
"""
import struct
import sys
import zlib
from pathlib import Path


def tables(data):
    count = struct.unpack(">H", data[4:6])[0]
    out = {}
    for i in range(count):
        tag, _, offset, length = struct.unpack(">4sIII", data[12 + 16 * i : 28 + 16 * i])
        out[tag.decode()] = data[offset : offset + length]
    return out


def char_map(cmap):
    """Unicode -> glyph, from a format 4 subtable."""
    count = struct.unpack(">H", cmap[2:4])[0]
    for i in range(count):
        platform, encoding, offset = struct.unpack(">HHI", cmap[4 + 8 * i : 12 + 8 * i])
        if (platform, encoding) in ((3, 1), (0, 3)) and struct.unpack(">H", cmap[offset : offset + 2])[0] == 4:
            sub = cmap[offset:]
            segs = struct.unpack(">H", sub[6:8])[0] // 2
            ends = struct.unpack(f">{segs}H", sub[14 : 14 + 2 * segs])
            at = 16 + 2 * segs
            starts = struct.unpack(f">{segs}H", sub[at : at + 2 * segs])
            deltas = struct.unpack(f">{segs}h", sub[at + 2 * segs : at + 4 * segs])
            ranges_at = at + 4 * segs
            ranges = struct.unpack(f">{segs}H", sub[ranges_at : ranges_at + 2 * segs])
            out = {}
            for s in range(segs):
                for ch in range(starts[s], ends[s] + 1):
                    if ch == 0xFFFF:
                        continue
                    if ranges[s] == 0:
                        gid = (ch + deltas[s]) & 0xFFFF
                    else:
                        where = ranges_at + 2 * s + ranges[s] + 2 * (ch - starts[s])
                        gid = struct.unpack(">H", sub[where : where + 2])[0]
                        if gid:
                            gid = (gid + deltas[s]) & 0xFFFF
                    if gid:
                        out[ch] = gid
            return out
    raise SystemExit("The font has no Unicode map this script reads.")


class Font:
    def __init__(self, data):
        self.data = data
        t = tables(data)
        self.t = t
        self.units = struct.unpack(">H", t["head"][18:20])[0]
        self.metrics = struct.unpack(">H", t["hhea"][34:36])[0]
        self.glyph = char_map(t["cmap"])

    def advance(self, gid):
        gid = min(gid, self.metrics - 1)
        return round(struct.unpack(">H", self.t["hmtx"][4 * gid : 4 * gid + 2])[0] * 1000 / self.units)

    def codes(self, text):
        return "".join(f"{self.glyph[ord(ch)]:04X}" for ch in text)

    def width(self, text):
        """In thousandths of the size."""
        return sum(self.advance(self.glyph[ord(ch)]) for ch in text)


def packed(data, extra=""):
    z = zlib.compress(data, 9)
    return f"<< /Length {len(z)} /Filter /FlateDecode {extra}>>\nstream\n".encode() + z + b"\nendstream"


def write(name, font, pages, used, all_widths=False, extra=(), catalog=""):
    """pages: (width, height, content) each, and its resources when they are
    not just the font as /F1, and what else its dictionary has. The font is
    object 3 onwards, then come the pages and then the `extra` objects."""
    by_glyph = {}
    for ch, gid in sorted(font.glyph.items()):
        by_glyph.setdefault(gid, ch)
    pairs = sorted(by_glyph.items())
    cmap = [
        "/CIDInit /ProcSet findresource begin 12 dict begin begincmap",
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def",
        "/CMapName /Adobe-Identity-UCS def /CMapType 2 def",
        "1 begincodespacerange <0000> <FFFF> endcodespacerange",
    ]
    for i in range(0, len(pairs), 100):
        chunk = pairs[i : i + 100]
        cmap.append(f"{len(chunk)} beginbfchar")
        cmap += [f"<{gid:04X}> <{ch:04X}>" for gid, ch in chunk if ch <= 0xFFFF]
        cmap.append("endbfchar")
    cmap.append("endcmap CMapName currentdict /CMap defineresource pop end end")
    to_unicode = "\n".join(cmap).encode()

    listed = sorted(set(by_glyph)) if all_widths else used
    widths = " ".join(f"{gid} [{font.advance(gid)}]" for gid in listed)
    first_page = 8
    kids = " ".join(f"{first_page + 2 * i} 0 R" for i in range(len(pages)))
    objects = [
        f"<< /Type /Catalog /Pages 2 0 R {catalog}>>".encode(),
        f"<< /Type /Pages /Kids [{kids}] /Count {len(pages)} >>".encode(),
        b"<< /Type /Font /Subtype /Type0 /BaseFont /LMRoman10-Regular /Encoding /Identity-H /DescendantFonts [4 0 R] /ToUnicode 7 0 R >>",
        # No DW: the default, a whole em, is what a reader falls back to.
        f"<< /Type /Font /Subtype /CIDFontType0 /BaseFont /LMRoman10-Regular /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor 5 0 R /W [{widths}] >>".encode(),
        b"<< /Type /FontDescriptor /FontName /LMRoman10-Regular /Flags 6 /FontBBox [-430 -290 1417 1127] /ItalicAngle 0 /Ascent 806 /Descent -194 /CapHeight 683 /StemV 69 /FontFile3 6 0 R >>",
        packed(font.data, "/Subtype /OpenType "),
        packed(to_unicode),
    ]
    for i, (w, h, content, *resources) in enumerate(pages):
        stream = content.encode()
        named = resources[0] if resources else "/Font << /F1 3 0 R >>"
        more = resources[1] if len(resources) > 1 else ""
        objects.append(
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {w} {h}] /Contents {first_page + 2 * i + 1} 0 R /Resources << {named} >> {more}>>".encode()
        )
        objects.append(f"<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"\nendstream")
    objects += extra
    out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for i, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += f"{i} 0 obj\n".encode() + body + b"\nendobj\n"
    xref = len(out)
    out += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode()
    out += "".join(f"{o:010d} 00000 n \n" for o in offsets).encode()
    out += f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
    target = Path(__file__).resolve().parent.parent / "testdata" / name
    target.write_bytes(out)
    print(f"Wrote {target} ({len(out)} bytes)")


def widths_file(font):
    lines = [
        (18, 720, "Notes on the well"),
        (11, 690, "The tool sees the bed when the well is level with it. The"),
        (11, 676, "depth of the bed is told with the width of the shell."),
    ]
    used = sorted({font.glyph[ord(ch)] for _, _, text in lines for ch in text})
    content = ["BT"]
    for size, y, text in lines:
        content.append(f"/F1 {size} Tf 1 0 0 1 72 {y} Tm <{font.codes(text)}> Tj")
    content.append("ET")
    write("widths.pdf", font, [(595, 842, "\n".join(content))], used)


def fill(font, words, size, measure, first_indent, space=250, tightest=250):
    """Lines of words: as many as the measure takes with spaces of `space`
    thousandths. Returns (words of the line, indent) each."""
    lines, line, indent = [], [], first_indent
    for word in words:
        trial = line + [word]
        natural = (sum(font.width(w) for w in trial) + tightest * (len(trial) - 1)) * size / 1000
        if line and natural > measure - indent:
            lines.append((line, indent))
            line, indent = [word], 0
        else:
            line = trial
    if line:
        lines.append((line, indent))
    return lines


def kerned(font, words, size, measure, full):
    """One line as a TJ array with no space characters: the room between two
    words is a kern, as wide as the line needs to reach its measure."""
    if full and len(words) > 1:
        gap = (measure * 1000 / size - sum(font.width(w) for w in words)) / (len(words) - 1)
    else:
        gap = 250
    return "[" + f" {-gap:.1f} ".join(f"<{font.codes(w)}>" for w in words) + "] TJ", gap


def squeezed(font, words, size, measure):
    """The same line the way a typesetter squeezes one: a letter spacing as
    wide as the space between two words, taken back by a kern after each
    letter but the last of a word."""
    gap = (measure * 1000 / size - sum(font.width(w) for w in words)) / (len(words) - 1)
    parts = []
    for w, word in enumerate(words):
        for i, ch in enumerate(word):
            parts.append(f"<{font.codes(ch)}>")
            if i + 1 < len(word):
                parts.append(f"{gap:.1f}")
    return f"{gap * size / 1000:.4f} Tc [" + "".join(parts) + "] TJ 0 Tc", gap


def journal_file(font):
    size, leading = 10, 12
    left, right, width = 50, 310, 235
    top, rows = 780, 12
    first = (
        "The river that runs past the mill was measured each morning for a year and the"
        " numbers were written in a green book that nobody opened again until the mill"
        " was sold. Then the book was read from end to end by a clerk with time to spare."
    ).split()
    second = (
        "What the clerk found is the matter of this note. The level of the water rose and"
        " fell with the moon as well as with the rain, which nobody at the mill had seen"
        " in all those years, and the wheel turned faster on the days after a full moon"
        " than on any other day of the month. The miller had put it down to the grain."
        " We set out the numbers again here, month by month, so that a reader who doubts"
        " the clerk can add them up alone and see whether the moon or the grain has the"
        " better of it in the end."
    ).split()
    third = (
        "The green book is kept in the town hall now. Its last pages are blank, and the"
        " clerk has asked that they stay so."
    ).split()
    out = ["BT"]
    used = set()

    def say(text):
        used.update(font.glyph[ord(ch)] for ch in text)

    # The running head: smaller, as wide as both columns, close over them.
    head_l, head_r = "Notes of the Mill Society (2026) 3, 12-19", "Clerk and others"
    gap = (545 - 50) * 1000 / 8.5 - font.width(head_l) - font.width(head_r)
    out.append(f"/F1 8.5 Tf 1 0 0 1 50 {top + 14} Tm [<{font.codes(head_l)}> {-gap:.1f} <{font.codes(head_r)}>] TJ")
    say(head_l + head_r)
    out.append(f"/F1 {size} Tf")

    slots = [(left, top - leading * i) for i in range(rows)] + [(right, top - leading * i) for i in range(rows)]
    at = 0
    squeeze_at = None
    for index, words in enumerate((first, second, third)):
        lines = fill(font, words, size, width, 12)
        if index == 1:
            # One line of it takes a word more than it should, squeezed: the
            # first of its lines that such a word brings to between 0.135 and
            # 0.188 of an em a space.
            def laid(which):
                made, rest, indent, n = [], list(words), 12, 0
                while rest:
                    tight = 140 if n == which else 250
                    line = []
                    while rest:
                        trial = line + [rest[0]]
                        if line and (sum(font.width(w) for w in trial) + tight * (len(trial) - 1)) * size / 1000 > width - indent:
                            break
                        line = trial
                        rest.pop(0)
                    made.append((line, indent))
                    indent, n = 0, n + 1
                return made

            for which in range(1, 9):
                lines = laid(which)
                line, indent = lines[which]
                gap = ((width - indent) * 1000 / size - sum(font.width(w) for w in line)) / (len(line) - 1)
                if 135 < gap < 188:
                    squeeze_at = which
                    break
            assert squeeze_at is not None
        for k, (line, indent) in enumerate(lines):
            x, y = slots[at]
            at += 1
            full = k + 1 < len(lines)
            say("".join(line))
            if index == 1 and k == squeeze_at:
                text, gap = squeezed(font, line, size, width - indent)
                assert 130 < gap < 190, gap
            else:
                text, gap = kerned(font, line, size, width - indent, full)
                assert not full or 200 < gap < 700, (index, k, gap)
            out.append(f"1 0 0 1 {x + indent} {y} Tm {text}")
        if index == 1:
            # It has to be cut by the foot of the left column, a full line there.
            assert at > rows + 1 and at - len(lines) < rows - 2, (at, len(lines))
    # Small print at the foot, two lines, and the page's number.
    small = ["Made up for the tests of Palimpsest: there is no Mill Society, no clerk and no green book, and", "the numbers spoken of were never taken."]
    out.append("/F1 7 Tf")
    for i, text in enumerate(small):
        out.append(f"1 0 0 1 50 {60 - 9 * i} Tm [" + " -250 ".join(f"<{font.codes(w)}>" for w in text.split()) + "] TJ")
        say(text.replace(" ", ""))
    out.append(f"/F1 8 Tf 1 0 0 1 535 60 Tm <{font.codes('12')}> Tj")
    out.append("ET")
    out.append("0.4 w 50 790 m 545 790 l S")
    page1 = "\n".join(out)

    # A thesis page: 12 on 24, space characters, the room a kern after each.
    size, leading, x0, measure = 12, 24, 90, 432
    paras = [
        (
            "I thank the people of the mill, who let me read their green book for a whole"
            " winter and never once asked what I hoped to find in it. I thank the clerk"
            " above all, who had read it before me and told me where to look."
        ).split(),
        (
            "The town hall gave me a table by the window and a lamp for the dark days."
            " Without the lamp this work would have stopped in the first week of"
            " December, and I am glad that it did not."
        ).split(),
    ]
    out = ["BT", "/F1 14 Tf"]
    title = "Thanks"
    out.append(f"1 0 0 1 {306 - font.width(title) * 14 / 2000:.2f} 700 Tm <{font.codes(title)}> Tj")
    say(title + " ")
    out.append(f"/F1 {size} Tf")
    y = 700 - leading
    out.append(f"1 0 0 1 {x0} {y} Tm <{font.codes(' ')}> Tj")  # the empty line
    y -= leading
    for words in paras:
        lines = fill(font, words, size, measure, 36)
        for k, (line, indent) in enumerate(lines):
            full = k + 1 < len(lines)
            say("".join(line))
            extra = 0.0
            if full and len(line) > 1:
                extra = ((measure - indent) * 1000 / size - sum(font.width(w) for w in line)) / (len(line) - 1) - font.width(" ")
            sp = font.codes(" ")
            text = "[" + f"<{sp}> {-extra:.1f} ".join(f"<{font.codes(w)}>" for w in line) + "] TJ"
            out.append(f"1 0 0 1 {x0 + indent} {y} Tm {text}")
            y -= leading
    out.append(f"1 0 0 1 303 60 Tm <{font.codes('v')}> Tj")
    say("v")
    out.append("ET")
    page2 = "\n".join(out)
    # Every width is listed: this file is about how the lines are set.
    write("journal.pdf", font, [(595, 842, page1), (612, 792, page2)], sorted(used), all_widths=True)


# Helvetica Oblique, one of the fonts every reader has.
SLANTED = dict(zip("aehiklmnorst", (556, 556, 556, 222, 500, 222, 833, 556, 556, 333, 500, 278)))
SLANTED |= {" ": 278, "M": 833, "N": 722, "f": 278}

# A title opens a chapter on a new page; a heading stands in the text. *…* is
# in the slanted font, _…_ in colour, and ^ is the mark of the note.
STORY = [
    ("title", "1 The Mill"),
    ("text", "The mill stands where the river bends, and it was there before the road and before the town. Nobody knows who built it. The oldest beam has a date cut into it, but the cutter had no head for figures, and the clerk has read it as three different years on three different days."),
    ("text", "In those days the grain came by water. The boats tied up under the big window, and the sacks went up on a rope that ran over a wheel no larger than a plate. The rope is gone; the wheel hangs in the town hall, over the door, where the children are told that it is the moon."),
    ("text", "The miller kept a book. It says how many sacks went up and how many came down again as flour, and now and then it says what the weather was like, or who had been rude. The clerk keeps it in a drawer and will not lend it to anybody. It has to be read at the hall, by the window, with clean hands, and a reader who turns two pages at once is asked to go back and begin the page again."),
    ("text", "Most of what follows is taken from the *Notes of the Mill*. Where they say nothing I have asked the people who live by the water, and where those said nothing either I have left a gap, because a gap is honest and a guess is only a guess with its hat on."),
    ("text", "The river is not a large one. In a dry summer a child can walk across it with dry knees, and in a wet spring it comes up to the second step of the mill and looks at the door. The miller drew a line on the wall for every year it did so. There are eleven lines, and one of them is higher than the lamp."),
    ("text", "The boats had names, and the names are in the notes too. There was one that leaked, and one that was always late, and one that had been painted by a man who knew only one letter. Of the men who rowed them we hear less. They were paid by the sack, they ate their bread on the step, and one of them could whistle so that the dog on the other bank got up and went home. The dog is in the notes too, under its own name."),
    ("text", "He did not trust the river, and he said so every evening to anyone who was there. Yet he never moved a sack to the upper floor before the water was at the first step, and he was proud of that, and he lost four sacks by it. They are in the book as well, each with its price, in _green ink that has not faded_ at all."),
    ("text", "The wheel is a different matter. It was made of oak in the town and brought down the hill on two carts, and it turned for sixty years before anything on it broke.^ The wheel stood for nine days, and the book has nine empty lines."),
    ("head", "The sound of it"),
    ("text", "People who grew up by the mill say that they could not sleep in a house without it. It was not loud. It was a low sound with a small knock in it, once in every turn, and the knock was the thing they missed. One of them had a clock made that knocked in the same way."),
    ("text", "The clerk has heard the clock and finds it too fast. By the book the wheel turned four times in a minute when the river was high, and three times or less in August, and the clock knocks five times and does not know what month it is. I have not told this to the owner of the clock, who is old and sleeps well, and I would ask the reader not to do so either, should the two of them ever meet by the water and come to speak of clocks."),
    ("text", "The last sack went up on a day in March. The book gives the day and the weather, which was fair, and under it the miller wrote his name, as he had never done before. The rest of the pages are blank."),
    ("text", "What he did after that nobody has told me. The house by the mill was let to a painter, and then to nobody."),
    ("title", "2 The Town"),
    ("text", "The town is younger than the mill and has always been a little cross about it. It has a hall, a square with a pump in it, and a road that goes on to a larger town, where nobody has heard of either of them."),
    ("text", "On market days the square is full by eight and empty by noon. What happens in between has never been written down, and the clerk is thinking of doing something about that."),
]


def pages_file(font):
    size, leading, x0, measure = 10, 13, 48, 264
    top = 420  # the first row of a full page; a row is a leading further down
    # The rows that text may stand in, and what the font goes by, on each page.
    room = [(4, 22), (0, 22), (0, 18), (0, 22), (4, 22)]
    names = ["/F1", "/F1", "/T1_0", "/T1_0", "/F1"]
    pages = [[] for _ in room]
    used = set()

    def shown(text, style):
        if style == "*":
            return f"({text})"
        used.update(font.glyph[ord(ch)] for ch in text)
        return f"<{font.codes(text)}>"

    def wide(text, style):
        if style == "*":
            return sum(SLANTED[ch] for ch in text)
        return font.width(text) * (0.7 if style == "^" else 1)

    def words_of(text):
        """Each a list of (letters, style)."""
        out, style = [], ""
        for word in text.split():
            parts, run = [], ""
            for ch in word:
                if ch not in "*_^":
                    run += ch
                    continue
                if run:
                    parts.append((run, style))
                run = ""
                if ch == "^":
                    parts.append(("1", "^"))
                else:
                    style = "" if style == ch else ch
            if run:
                parts.append((run, style))
            out.append(parts)
        return out

    def set_apart(line):
        """The line's words with the spaces between them; one is of a phrase
        only inside it."""
        out = []
        for k, word in enumerate(line):
            out += word
            if k + 1 < len(line):
                same = word[-1][1] == line[k + 1][0][1] and word[-1][1] != "^"
                out.append((" ", word[-1][1] if same else ""))
        return out

    def broken(words, indent):
        lines, line = [], []
        for word in words:
            trial = line + [word]
            if line and sum(wide(*part) for part in set_apart(trial)) * size / 1000 > measure - indent:
                lines.append((line, indent))
                line, indent = [word], 0
            else:
                line = trial
        return lines + [(line, indent)]

    def say(page, x, y, text, at, face=None):
        letters = f"({text})" if face else shown(text, "")
        pages[page].append(f"BT {face or names[page]} {at} Tf 1 0 0 1 {x:.2f} {y} Tm {letters} Tj ET")

    def set_line(page, y, line, indent, full):
        """The spaces are glyphs, and a kern after each makes up what a full
        line lacks to its measure."""
        parts = set_apart(line)
        gap = ((measure - indent) * 1000 / size - sum(wide(*part) for part in parts)) / (len(line) - 1) if full else 0
        assert 0 <= gap < 420, (gap, line)
        out, items, now = [f"BT {names[page]} {size} Tf 1 0 0 1 {x0 + indent} {y} Tm"], [], ""
        leave = {"": "", "*": f"{names[page]} {size} Tf", "_": "0 g", "^": f"0 Ts {names[page]} {size} Tf"}
        enter = {"": "", "*": f"/F2 {size} Tf", "_": "/Ink cs 0.05 0.45 0.2 sc", "^": f"{names[page]} {size * 0.7:g} Tf 3.6 Ts"}
        for text, style in parts + [("", "")]:
            if style != now:
                out += ["[" + " ".join(items) + "] TJ", leave[now], enter[style]]
                items, now = [], style
            if text:
                items.append(shown(text, style) + (f" {-gap:.1f}" if text == " " and full else ""))
        if items:
            out.append("[" + " ".join(items) + "] TJ")
        pages[page].append(" ".join(part for part in out + ["ET"] if part))

    page, row, before, cut, whole = 0, room[0][0], None, [], []
    for kind, text in STORY:
        if kind == "title":
            if before:
                page += 1
                row = room[page][0]
            say(page, x0, top - 22, text, 18)
        elif kind == "head":
            say(page, x0, top - leading * row - 20, text, 12)
            row += 3
        else:
            lines = broken(words_of(text), 14 if before == "text" else 0)
            for k, (line, indent) in enumerate(lines):
                if row > room[page][1]:
                    (cut if k else whole).append(page + 1)
                    page += 1
                    row = room[page][0]
                set_line(page, top - leading * row, line, indent, k + 1 < len(lines))
                row += 1
        before = kind
    assert (cut, whole, page) == ([1, 3], [2], 4), (cut, whole, page)

    head = "The Mill and the River"
    for i in (1, 2, 3):
        say(i, x0 if i % 2 else x0 + measure - font.width(head) * 0.009, 446, head, 9)
    for i in range(len(pages)):
        say(i, 177.5, 104, str(i + 1), 9, "/F2" if i == 1 else None)
    pages[2].append(f"0.4 w {x0} 162 m {x0 + 80} 162 l S")
    pages[2].append(f"BT {names[2]} 5 Tf 1 0 0 1 {x0} 153 Tm 2.8 Ts {shown('1', '')} Tj 0 Ts {names[2]} 8 Tf {shown(' It was a peg as long as a thumb, and it is in the hall as well, in a', '')} Tj ET")
    say(2, x0, 143, "box of its own.", 8)
    slanted, other = 8 + 2 * len(pages), 9 + 2 * len(pages)
    named = [
        f"/Font << /F1 3 0 R /F2 {slanted} 0 R >>",
        f"/Font << /F1 3 0 R /F2 {other} 0 R >> /ColorSpace << /Ink [/CalRGB << /WhitePoint [0.9505 1 1.089] /Gamma [2.2 2.2 2.2] >>] >>",
        "/Font << /T1_0 3 0 R >>",
        "/Font << /T1_0 3 0 R >>",
        "/Font << /F1 3 0 R >>",
    ]
    extra = [
        f"<< /Type /Font /Subtype /Type1 /BaseFont /{base} /Encoding /WinAnsiEncoding >>".encode()
        for base in ("Helvetica-Oblique", "Courier")
    ]
    write(
        "pages.pdf",
        font,
        [(360, 504, "\n".join(content), of) for content, of in zip(pages, named)],
        sorted(used),
        all_widths=True,
        extra=extra,
    )


BEFORE = [
    "When the mill was sold the clerk went through it with a lamp and a pencil and wrote down what was in it. It took two days. The buyer had thought of the mill as a house by the water, and was surprised to find that it was mostly things.",
    "The list is kept with the book, and it is given here as it stands. The clerk did not put the things in order, or did not say what the order was. What comes first was perhaps only what stood nearest to the door, and what comes last was found when the lamp was going out and the clerk wanted to go home.",
]
THINGS = [
    "A wheel of oak with its shaft, worn on one side. It had been turned round once, so that the worn side was up, and nobody had thought it worth the trouble a second time.",
    "Four sacks, empty, and a fifth that the clerk did not open.",
    "One rope as long as the mill is high, and a shorter one that was used for the dog when there were visitors.",
    "Two lamps. The clerk had brought one of them along, and took it off the list again on the way home.",
    "Six chairs, one without a back. It was kept for people who talked too long about the price of flour, and the miller is said to have offered it with great kindness.",
    "Nine pegs. They are as long as a thumb, and fit nothing that was found.",
    "The sound of the river, which the buyer asked to have struck off, and which the clerk left in.",
]


def list_file(font):
    size, leading, x0, measure, inner = 10, 13, 48, 264, 20
    top, rows = 206, 10
    pages, slots, cut = [[]], [], []
    used = set()

    def say(x, y, text, at=size):
        used.update(font.glyph[ord(ch)] for ch in text)
        pages[-1].append(f"BT /F1 {at} Tf 1 0 0 1 {x:.2f} {y} Tm <{font.codes(text)}> Tj ET")

    def set_out(lines, x, width, name, number=""):
        for k, (words, indent) in enumerate(lines):
            if len(slots) == rows:
                pages.append([])
                slots.clear()
                if k:
                    cut.append((name, k, len(lines)))
            y = top - leading * len(slots)
            slots.append(y)
            if k == 0 and number:
                say(x0, y, number)
            # The spaces are glyphs, and a kern after each fills the line.
            extra = 0.0
            if k + 1 < len(lines):
                extra = ((width - indent) * 1000 / size - font.width(" ".join(words))) / (len(words) - 1)
                assert 0 <= extra < 420, (name, k, extra)
            used.update(font.glyph[ord(ch)] for ch in "".join(words) + " ")
            shown = f"<{font.codes(' ')}> {-extra:.1f} ".join(f"<{font.codes(word)}>" for word in words)
            pages[-1].append(f"BT /F1 {size} Tf 1 0 0 1 {x + indent} {y} Tm [{shown}] TJ ET")

    gap = font.width(" ")
    for i, text in enumerate(BEFORE):
        set_out(fill(font, text.split(), size, measure, 14 if i else 0, gap, gap), x0, measure, f"text {i + 1}")
    for i, text in enumerate(THINGS):
        set_out(fill(font, text.split(), size, measure - inner, 0, gap, gap), x0 + inner, measure - inner, f"item {i + 1}", f"{i + 1}.")
    assert len(pages) == 3 and len(cut) == 2 and cut[0][0] == "text 2" and cut[0][2] - cut[0][1] == 1, cut
    assert cut[1][0].startswith("item"), cut
    write("list.pdf", font, [(360, 262, "\n".join(page)) for page in pages], sorted(used), all_widths=True)


# A heading starts a part. _…_ is underlined and ~…~ struck out, ^ is the mark
# of the next note, and {words|place} leads to that place. *…* was highlighted
# by a reader, who asks something about it.
PAPER = [
    ("title", "What the Wheel Knew"),
    ("contents", ["1 The knock", "2 The river", "3 The book", "References"]),
    ("head", "1 The knock"),
    ("text", "A mill makes two sounds, and people who have not lived by one know only the first. That is the water. The second is a knock, once in every turn of the wheel, and the {miller's daughter|cite.dots} was the first to put it on paper. She drew it as a row of dots under a tune, and _the dots are not in time with the tune_, which has worried everyone who has looked at them since."),
    ("text", "We went to look for the knock with a clock and a cushion. The clock was for the time and the cushion for the floor, which is stone. In four nights we heard it nine hundred times,^ and by the third we had stopped hearing it, as people who live there do {[2]|cite.clerk}. It is the kind of sound that is there when it stops."),
    ("text", "It is not the wheel itself that knocks. The clerk {[2]|cite.clerk} thought so, and so did the painter who had the house after him {[3]|cite.painter}, and both of them were ~wrong~ not quite right. A wheel of oak is quiet as long as it is wet, and this one was wet for sixty years. What knocks is a peg that was put in by hand, on a day when nobody was looking."),
    ("head", "2 The river"),
    ("text", "The peg would have said nothing without the river. In a dry summer the wheel stood still, and the notes of the mill have a line for each of those days with nothing on it {[4]|cite.notes}. In a wet spring it turned so fast that the knock became a rattle, and the miller went out at night and _asked it to be quiet, which it was not_ until the water fell."),
    ("text", "How high the water was can still be read off the wall. There are eleven lines, and {part 3|section.3} says who drew them. We have measured them all with a rule from the school.^ They agree with the book *to the width of a thumb*, and where they do not, it is the thumb that we would doubt, for it was not always the same one."),

    ("text", "Whoever wants to hear what the river does to the wheel can still do so. A clock was made after the knock, and it hangs in a kitchen by the square, a little too fast {[2]|cite.clerk}. Its owner has never been told, and _we would ask the reader to keep it so_."),
    ("head", "3 The book"),
    ("text", "All that we know of the numbers comes from one book. It is green, and it was kept by a man who wrote down what he saw and not what he thought of it. {The notes of the mill|cite.notes} have been printed since, without the drawings and with a word about the dog that is not in the book at all."),

    ("text", "The numbers that we took ourselves are kept with the book, and may be seen by anyone with clean hands: {http://example.com/mill|http://example.com/mill}."),
    ("head", "References"),
    ("entry", "cite.dots", "The miller's daughter. A tune for the wheel, with dots. One sheet, in the drawer under the green book. The tune has been played once."),
    ("entry", "cite.clerk", "The town clerk. On being asked about the mill. Papers of the town hall, a thin one, with an index that is longer than the paper."),
    ("entry", "cite.painter", "A painter. Four years in the house by the water, and what I did not paint there. Printed for the author, who has all the copies."),
    ("entry", "cite.notes", "Notes of the mill, sixty years of them. Printed by the town from the green book, without the drawings, and sold at the pump."),
]
NOTES = [
    "Give or take. The clock lost nine minutes a night, and we put them on again in the morning, or took them off.",
    "It was one of the wooden ones. It is a little shorter now than it was, and so perhaps are our numbers.",
]


def links_file(font):
    size, leading, x0, measure, inner = 10, 13, 48, 264, 18
    top, foot = 420, 134  # the first and the last baseline of a full page
    small, close = 8, 10  # the notes
    pages = [{"out": [], "links": [], "notes": [], "asked": [], "y": top}]
    places, order, cut = {}, [], {"text": [], "link": 0, "rule": 0, "mark": []}
    used = set()

    def shown(text):
        used.update(font.glyph[ord(ch)] for ch in text)
        return f"<{font.codes(text)}>"

    def say(page, x, y, text, at=size):
        pages[page]["out"].append(f"BT /F1 {at} Tf 1 0 0 1 {x:.2f} {y:.2f} Tm {shown(text)} Tj ET")

    def link(page, x, y, x1, to, at=size):
        """As hyperref draws one: a point more than its letters on each side."""
        pages[page]["links"].append((x - 1, y - 0.25 * at - 0.5, x1 + 1, y + 0.75 * at + 0.5, to))

    def words_of(text):
        """Each a list of (letters, marks), the marks being a set of styles; a
        link is one of them, by its number."""
        out, word, run, on, i, count = [], [], "", set(), 0, 0

        def end_run():
            nonlocal run
            if run:
                word.append((run, frozenset(on)))
            run = ""

        while i < len(text):
            ch = text[i]
            i += 1
            if ch == " ":
                end_run()
                out.append(word)
                word = []
            elif ch in "_~*":
                end_run()
                on ^= {ch}
            elif ch == "^":
                end_run()
                order.append(NOTES[len(order)])
                word.append((str(len(order)), frozenset({"^"})))
            elif ch == "{":
                end_run()
                close_at = text.index("}", i)
                label, _, to = text[i:close_at].partition("|")
                text = text[:i] + label + "\0" + text[close_at + 1 :]
                count += 1
                on.add(("link", count, to))
            elif ch == "\0":
                end_run()
                on = {mark for mark in on if mark in ("_", "~", "*")}
            else:
                run += ch
        end_run()
        return out + [word]

    def wide(parts):
        return sum(font.width(t) * (0.7 if "^" in marks else 1) for t, marks in parts) * size / 1000

    space = font.width(" ") * size / 1000

    def broken(words, width, indent):
        lines, line = [], []
        for word in words:
            trial = line + [word]
            if line and sum(wide(w) for w in trial) + space * (len(trial) - 1) > width - indent:
                lines.append((line, indent))
                line, indent = [word], 0
            else:
                line = trial
        return lines + [(line, indent)]

    def notes_of(line):
        return [int(t) - 1 for word in line for t, marks in word if "^" in marks]

    def small_lines(note):
        return fill(font, NOTES[note].split(), small, measure - 6, 0, 333, 333)

    def rows_of(page):
        return sum(len(small_lines(n)) for n in pages[page]["notes"])

    def lowest(page, more=()):
        rows = rows_of(page) + sum(len(small_lines(n)) for n in more)
        return foot + (close * (rows - 1) + 9 + 11 if rows else 0)

    def set_line(page, y, line, x, width, full):
        """The spaces are glyphs, and a kern after each fills the line."""
        gap = (width - sum(wide(w) for w in line) - space * (len(line) - 1)) / (len(line) - 1) if full else 0
        assert 0 <= gap < 5, (gap, line)
        items, out = [], [f"BT /F1 {size} Tf 1 0 0 1 {x:.2f} {y:.2f} Tm"]
        now, at, open_ = False, x, {}
        for k, word in enumerate(line):
            for j, (text, marks) in enumerate(word):
                if ("^" in marks) != now:
                    out += ["[" + " ".join(items) + "] TJ", f"/F1 {size * 0.7:g} Tf 3.6 Ts" if not now else f"0 Ts /F1 {size} Tf"]
                    items, now = [], not now
                items.append(shown(text))
                w = wide([(text, marks)])
                for mark in marks:
                    if mark == "^":
                        link(page, at, y + 3.6, at + w, f"Hfootnote.{text}", 7)
                    elif mark in open_ and open_[mark][1] >= at - space - gap - 0.01:
                        open_[mark][1] = at + w
                    else:
                        open_[mark] = [at, at + w]
                at += w
            if k + 1 < len(line):
                if now:
                    out += ["[" + " ".join(items) + "] TJ", f"0 Ts /F1 {size} Tf"]
                    items, now = [], False
                items.append(shown(" ") + f" {-gap * 1000 / size:.1f}")
                at += space + gap
        out.append("[" + " ".join(items) + "] TJ")
        pages[page]["out"].append(" ".join(out + ([f"0 Ts /F1 {size} Tf"] if now else []) + ["ET"]))
        for mark, (a, b) in open_.items():
            if mark == "_":
                pages[page]["out"].append(f"{a:.2f} {y - 1.7:.2f} {b - a:.2f} 0.5 re f")
            elif mark == "~":
                pages[page]["out"].append(f"q 0.5 w 0.7 0 0 RG {a:.2f} {y + 2.4:.2f} m {b:.2f} {y + 2.4:.2f} l S Q")
            elif mark == "*":
                pages[page]["asked"].append((a, y - 2.5, b, y + 7.5))
            else:
                link(page, a, y, b, mark[2])
        return open_

    page, before, contents = 0, None, []

    def turn():
        nonlocal page
        page += 1
        pages.append({"out": [], "links": [], "notes": [], "asked": [], "y": top})

    def place(name, y):
        places[name] = (page, x0 if name.startswith(("sec", "cite")) else x0 + 6, y)

    def paragraph(words, x, width, indent, name=None):
        seen = {}
        lines = broken(words, width, indent)
        for k, (line, first) in enumerate(lines):
            if pages[page]["y"] < lowest(page, notes_of(line)):
                cut["text"].append((page + 1, k, len(lines)))
                turn()
            y = pages[page]["y"]
            if k == 0 and name:
                place(name, y + 10.5)
            for note in notes_of(line):
                pages[page]["notes"].append(note)
                cut["mark"].append((note + 1, page, y))
            for mark in set_line(page, y, line, x + first, width - first, k + 1 < len(lines)):
                if mark in seen:
                    cut["rule" if mark == "_" else "link"] += 1
                seen[mark] = True
            pages[page]["y"] -= leading

    entries = 0
    for kind, *what in PAPER:
        y = pages[page]["y"]
        if kind == "title":
            say(page, x0, y - 6, what[0], 18)
            pages[page]["y"] -= 3 * leading
        elif kind == "contents":
            for text in what[0]:
                contents.append((page, pages[page]["y"], text))
                pages[page]["y"] -= leading
        elif kind == "head":
            if y - 7 - 3 * leading < lowest(page):
                turn()
                y = pages[page]["y"]
            else:
                y -= 7
            number = what[0].split()[0]
            place(f"section.{number}" if number.isdigit() else "section*.1", y + 20)
            say(page, x0, y, what[0], 12)
            pages[page]["y"] = y - leading - 5
        elif kind == "text":
            paragraph(words_of(what[0]), x0, measure, 14 if before == "text" else 0)
        else:
            entries += 1
            if pages[page]["y"] < lowest(page):
                turn()
            say(page, x0, pages[page]["y"], f"[{entries}]")
            paragraph(words_of(what[1]), x0 + inner, measure - inner, 0, what[0])
        before = kind

    assert cut["rule"] and cut["link"] and page == 3, (cut, page)
    marks = {number: (on, y) for number, on, y in cut["mark"]}
    on, y = marks[1]
    assert on == 0 and y - leading < lowest(0), (marks, lowest(0))

    for i, one in enumerate(pages):
        y = foot + close * (rows_of(i) - 1)
        if one["notes"]:
            one["out"].append(f"0.4 w {x0} {y + 9} m {x0 + 80} {y + 9} l S")
        for note in one["notes"]:
            places[f"Hfootnote.{note + 1}"] = (i, x0 + 6, y + 8.5)
            one["out"].append(f"BT /F1 5 Tf 1 0 0 1 {x0 + 2} {y} Tm 2.8 Ts {shown(str(note + 1))} Tj 0 Ts ET")
            for words, _ in small_lines(note):
                say(i, x0 + 6, y, " ".join(words), small)
                y -= close
        say(i, 177.5, 104, str(i + 1), 9)
    for on, y, text in contents:
        name = f"section.{text[0]}" if text[0].isdigit() else "section*.1"
        say(on, x0, y, text)
        number = str(places[name][0] + 1)
        say(on, x0 + measure - font.width(number) * size / 1000, y, number)
        link(on, x0, y, x0 + font.width(text) * size / 1000, name)

    # The objects after the pages: the links, the places by name, the outline.
    first = 8 + 2 * len(pages)
    extra, named = [], []

    def add(body):
        extra.append(body.encode())
        return first + len(extra) - 1

    def spot(name):
        on, x, y = places[name]
        return f"[{8 + 2 * on} 0 R /XYZ {x:g} {y:g} null]"

    def numbers(values):
        return " ".join(f"{v:.2f}" for v in values)

    def highlight(on, boxes):
        """With its look, a question and the window that opens in, as a
        reader's program adds them."""
        x, y, x1, y1 = (f(box[i] for box in boxes) for i, f in enumerate((min, min, max, max)))
        drawn = "/G0 gs 1 0.9 0.2 rg " + " ".join(f"{numbers((a, b, c - a, d - b))} re f" for a, b, c, d in boxes)
        look = add(
            f"<< /Type /XObject /Subtype /Form /BBox [{numbers((x, y, x1, y1))}] "
            f"/Resources << /ExtGState << /G0 << /BM /Multiply >> >> >> /Length {len(drawn)} >>\nstream\n{drawn}\nendstream"
        )
        corners = " ".join(numbers((a, d, c, d, a, b, c, b)) for a, b, c, d in boxes)
        own = add(
            f"<< /Type /Annot /Subtype /Highlight /Rect [{numbers((x, y, x1, y1))}] /QuadPoints [{corners}] /C [1 0.9 0.2] /F 4 "
            f"/T (A reader) /Contents (Whose thumb?) /AP << /N {look} 0 R >> /Popup {look + 2} 0 R /P {8 + 2 * on} 0 R >>"
        )
        return [own, add(f"<< /Type /Annot /Subtype /Popup /Rect [{numbers((x1, y - 40, x1 + 90, y))}] /Parent {own} 0 R /P {8 + 2 * on} 0 R >>")]

    for on, one in enumerate(pages):
        refs = []
        for a, b, c, d, to in one["links"]:
            if to.startswith("http"):
                act = f"/A << /S /URI /URI ({to}) >>"
            elif to == "section*.1":
                act = f"/Dest {spot(to)}"  # a place given outright
            else:
                act = f"/A << /S /GoTo /D ({to}) >>"
            refs.append(add(f"<< /Type /Annot /Subtype /Link /Border [0 0 0] /H /I /Rect [{a:.3f} {b:.3f} {c:.3f} {d:.3f}] {act} >>"))
        if one["asked"]:
            refs += highlight(on, one["asked"])
        annots = " ".join(f"{n} 0 R" for n in refs)
        named.append(f"/Annots [{annots}] " if refs else "")
    names = sorted(name for name in places if name != "section*.1")
    at = {name: add(f"<< /D {spot(name)} >>") for name in names}
    half = len(names) // 2
    kids = [
        add(f"<< /Limits [({part[0]}) ({part[-1]})] /Names [{' '.join(f'({name}) {at[name]} 0 R' for name in part)}] >>")
        for part in (names[:half], names[half:])
    ]
    tree = add(f"<< /Kids [{' '.join(f'{n} 0 R' for n in kids)}] >>")
    heads = [text for _, _, text in contents]
    root = first + len(extra)
    lines = []
    for i, text in enumerate(heads):
        name = f"section.{text[0]}" if text[0].isdigit() else "section*.1"
        to = f"/A << /S /GoTo /D ({name}) >>" if text[0].isdigit() else f"/Dest {spot(name)}"
        around = (f"/Prev {root + i} 0 R " if i else "") + (f"/Next {root + i + 2} 0 R " if i + 1 < len(heads) else "")
        lines.append(f"<< /Title ({text}) /Parent {root} 0 R {around}{to} >>")
    add(f"<< /Type /Outlines /First {root + 1} 0 R /Last {root + len(heads)} 0 R /Count {len(heads)} >>")
    for line in lines:
        add(line)
    write(
        "links.pdf",
        font,
        [(360, 504, "\n".join(one["out"]), "/Font << /F1 3 0 R >>", more) for one, more in zip(pages, named)],
        sorted(used),
        all_widths=True,
        extra=extra,
        catalog=f"/Names << /Dests {tree} 0 R >> /Outlines {root} 0 R ",
    )
    return cut


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    font = Font(Path(sys.argv[1]).read_bytes())
    widths_file(font)
    journal_file(font)
    pages_file(font)
    list_file(font)
    links_file(font)


if __name__ == "__main__":
    main()
