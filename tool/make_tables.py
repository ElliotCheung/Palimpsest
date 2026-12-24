#!/usr/bin/env python3
"""Writes testdata/tables.pdf: tables as papers and forms set them, and pages
that only look like one. Everything in it is made up.

    python3 -m pip install reportlab
    python3 tool/make_tables.py
"""
from pathlib import Path

from reportlab.lib import colors
from reportlab.pdfgen import canvas
from reportlab.platypus import Table, TableStyle

target = Path(__file__).resolve().parent.parent / "testdata" / "tables.pdf"
c = canvas.Canvas(str(target), pagesize=(595, 842), invariant=1)
c.setTitle("Tables")


def words(x, y, lines, size=11, lead=14, font="Times-Roman"):
    c.setFont(font, size)
    for i, line in enumerate(lines):
        c.drawString(x, y - i * lead, line)


words(50, 790, ["Orders of the mill"], 16)
words(50, 768, ["Every sack that left the mill in one week, by the day it left."])
grid = Table(
    [
        ["Day", "Buyer", "Sacks", "Price"],
        ["Monday", "The baker at the bridge", "12", "48.00"],
        ["Tuesday", "Widow Farrow", "3", "12.00"],
        ["Wednesday", "", "0", "0.00"],
        ["Thursday", "The inn, for the feast\nof the harvest", "20", "76.50"],
    ],
    colWidths=[90, 170, 60, 80],
)
grid.setStyle(TableStyle([("GRID", (0, 0), (-1, -1), 0.5, colors.black), ("FONT", (0, 0), (-1, -1), "Times-Roman", 10), ("ALIGN", (2, 0), (-1, -1), "RIGHT")]))
w, h = grid.wrap(0, 0)
grid.drawOn(c, 50, 740 - h)

words(50, 590, ["Table 2. Depth and level of the river, measured at the wheel."], 10)
three = Table(
    [
        ["Station", "Depth (m)", "Level (m)", "Error (%)"],
        ["A1", "1.20", "0.35", "2.1"],
        ["A2", "1.85", "0.41", "1.7"],
        ["B1", "2.40", "\u2212", "3.0"],
        ["B2", "2.95", "0.62", "2.6"],
    ],
    colWidths=[80, 80, 80, 80],
)
three.setStyle(TableStyle([("LINEABOVE", (0, 0), (-1, 0), 1, colors.black), ("LINEBELOW", (0, 0), (-1, 0), 0.5, colors.black), ("LINEBELOW", (0, -1), (-1, -1), 1, colors.black), ("FONT", (0, 0), (-1, -1), "Times-Roman", 10)]))
w, h = three.wrap(0, 0)
three.drawOn(c, 50, 580 - h)
words(
    50,
    440,
    [
        "The river rose with the moon as well as with the rain, which nobody at the mill had",
        "seen in all those years, and the wheel turned faster on the days after a full moon than",
        "on any other day of the month. The miller had put it down to the grain.",
    ],
)

# Columns with nothing drawn between them.
for i, (name, a, b) in enumerate([("Grain", "1901", "1902"), ("Wheat", "410", "395"), ("Rye", "120", "144"), ("Barley", "88", "91"), ("Oats", "64", "70")]):
    c.setFont("Times-Roman", 10)
    c.drawString(60, 360 - i * 14, name)
    c.drawRightString(200, 360 - i * 14, a)
    c.drawRightString(280, 360 - i * 14, b)
c.showPage()

# No table: two columns of prose, then a list.
prose = [
    "The river that runs past the mill was",
    "measured each morning for a year and",
    "the numbers were written in a green",
    "book that nobody opened again until",
    "the mill was sold. Then the book was",
    "read from end to end by a clerk with",
    "time to spare, who told no one of it.",
]
words(50, 780, prose)
words(310, 780, prose[::-1])
words(50, 640, ["1.  Bring the sacks to the door.", "2.  Count them twice.", "3.  Write the number in the green book."])
c.showPage()
c.save()
print(target)
