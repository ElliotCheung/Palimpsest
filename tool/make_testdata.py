#!/usr/bin/env python3
"""Writes two of the made-up files in testdata/.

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


def write(name, font, pages, used, all_widths=False):
    """pages: (width, height, content) each. The font is object 3 onwards."""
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
        b"<< /Type /Catalog /Pages 2 0 R >>",
        f"<< /Type /Pages /Kids [{kids}] /Count {len(pages)} >>".encode(),
        b"<< /Type /Font /Subtype /Type0 /BaseFont /LMRoman10-Regular /Encoding /Identity-H /DescendantFonts [4 0 R] /ToUnicode 7 0 R >>",
        # No DW: the default, a whole em, is what a reader falls back to.
        f"<< /Type /Font /Subtype /CIDFontType0 /BaseFont /LMRoman10-Regular /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor 5 0 R /W [{widths}] >>".encode(),
        b"<< /Type /FontDescriptor /FontName /LMRoman10-Regular /Flags 6 /FontBBox [-430 -290 1417 1127] /ItalicAngle 0 /Ascent 806 /Descent -194 /CapHeight 683 /StemV 69 /FontFile3 6 0 R >>",
        packed(font.data, "/Subtype /OpenType "),
        packed(to_unicode),
    ]
    for i, (w, h, content) in enumerate(pages):
        stream = content.encode()
        objects.append(
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {w} {h}] /Contents {first_page + 2 * i + 1} 0 R /Resources << /Font << /F1 3 0 R >> >> >>".encode()
        )
        objects.append(f"<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"\nendstream")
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


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    font = Font(Path(sys.argv[1]).read_bytes())
    widths_file(font)
    journal_file(font)


if __name__ == "__main__":
    main()
