#!/usr/bin/env python3
"""Writes testdata/widths.pdf: one page set in a font that is in the file
whole, while the file lists widths only for the letters its text uses (as
Word and many PDF libraries write a font they do not cut down). A letter
typed anew has no listed width, so its width has to come from the font
itself; a reader that takes the file's default instead sets it a whole em
wide.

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


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    font = Path(sys.argv[1]).read_bytes()
    t = tables(font)
    units = struct.unpack(">H", t["head"][18:20])[0]
    metrics = struct.unpack(">H", t["hhea"][34:36])[0]
    glyph = char_map(t["cmap"])

    def advance(gid):
        gid = min(gid, metrics - 1)
        return round(struct.unpack(">H", t["hmtx"][4 * gid : 4 * gid + 2])[0] * 1000 / units)

    lines = [
        (18, 720, "Notes on the well"),
        (11, 690, "The tool sees the bed when the well is level with it. The"),
        (11, 676, "depth of the bed is told with the width of the shell."),
    ]
    used = sorted({glyph[ord(ch)] for _, _, text in lines for ch in text})
    content = ["BT"]
    for size, y, text in lines:
        codes = "".join(f"{glyph[ord(ch)]:04X}" for ch in text)
        content.append(f"/F1 {size} Tf 1 0 0 1 72 {y} Tm <{codes}> Tj")
    content.append("ET")
    stream = "\n".join(content).encode()

    by_glyph = {}
    for ch, gid in sorted(glyph.items()):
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

    def packed(data, extra=""):
        z = zlib.compress(data, 9)
        return f"<< /Length {len(z)} /Filter /FlateDecode {extra}>>\nstream\n".encode() + z + b"\nendstream"

    widths = " ".join(f"{gid} [{advance(gid)}]" for gid in used)
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        f"<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"\nendstream",
        b"<< /Type /Font /Subtype /Type0 /BaseFont /LMRoman10-Regular /Encoding /Identity-H /DescendantFonts [6 0 R] /ToUnicode 9 0 R >>",
        # No DW: the default, a whole em, is what a reader falls back to.
        f"<< /Type /Font /Subtype /CIDFontType0 /BaseFont /LMRoman10-Regular /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor 7 0 R /W [{widths}] >>".encode(),
        b"<< /Type /FontDescriptor /FontName /LMRoman10-Regular /Flags 6 /FontBBox [-430 -290 1417 1127] /ItalicAngle 0 /Ascent 806 /Descent -194 /CapHeight 683 /StemV 69 /FontFile3 8 0 R >>",
        packed(font, "/Subtype /OpenType "),
        packed(to_unicode),
    ]
    out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for i, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += f"{i} 0 obj\n".encode() + body + b"\nendobj\n"
    xref = len(out)
    out += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode()
    out += "".join(f"{o:010d} 00000 n \n" for o in offsets).encode()
    out += f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
    target = Path(__file__).resolve().parent.parent / "testdata" / "widths.pdf"
    target.write_bytes(out)
    print(f"Wrote {target} ({len(out)} bytes)")


if __name__ == "__main__":
    main()
