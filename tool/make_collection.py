#!/usr/bin/env python3
"""Writes testdata/two-faces.ttc: a font collection with an upright and a bold
face in one file, as macOS ships Times and Helvetica. Its letters are plain
bars, a thin one and a thick one, so nothing in it is anybody's design.

Needs fontTools (python3 -m pip install fonttools).
"""

import pathlib
import string

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTCollection

LETTERS = string.ascii_letters + string.digits + " .,-;:'()"


def face(style, thick):
    names = [".notdef"] + [f"g{ord(c)}" for c in LETTERS]
    font = FontBuilder(1000, isTTF=True)
    font.setupGlyphOrder(names)
    font.setupCharacterMap({ord(c): f"g{ord(c)}" for c in LETTERS})
    glyphs = {}
    for name in names:
        pen = TTGlyphPen(None)
        if name != "g32":
            pen.moveTo((50, 0))
            pen.lineTo((50, 600))
            pen.lineTo((50 + thick, 600))
            pen.lineTo((50 + thick, 0))
            pen.closePath()
        glyphs[name] = pen.glyph()
    font.setupGlyf(glyphs)
    font.setupHorizontalMetrics({name: (500, 50) for name in names})
    font.setupHorizontalHeader(ascent=800, descent=-200)
    font.setupNameTable(
        {
            "familyName": "Palimpsest Bars",
            "styleName": style,
            "fullName": f"Palimpsest Bars {style}",
            "psName": f"PalimpsestBars-{style}",
        }
    )
    font.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWeightClass=700 if thick > 100 else 400)
    font.setupPost()
    font.font["head"].created = font.font["head"].modified = 0
    font.font.recalcTimestamp = False
    return font.font


both = TTCollection()
both.fonts = [face("Regular", 60), face("Bold", 300)]
both.save(pathlib.Path(__file__).parent.parent / "testdata" / "two-faces.ttc")
