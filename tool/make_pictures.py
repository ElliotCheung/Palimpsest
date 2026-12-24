#!/usr/bin/env python3
"""Writes testdata/pictures.pdf: the kinds of pictures and colours that a page
drawn dark has to tell apart. Everything in it is made up.

    python3 -m pip install numpy pillow reportlab
    python3 tool/make_pictures.py
"""
import io
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont
from reportlab.lib.utils import ImageReader
from reportlab.pdfgen import canvas

rng = np.random.default_rng(4)


def clouds(w, h):
    a = np.zeros((h, w))
    for k in (4, 8, 16, 32):
        small = Image.fromarray((rng.random((k, k)) * 255).astype("uint8"))
        a += np.asarray(small.resize((w, h), Image.BICUBIC), float) / k
    return (a - a.min()) / (a.max() - a.min())


def picture(r, g, b):
    return Image.fromarray(np.stack([r, g, b], -1).clip(0, 255).astype("uint8"))


def photograph(w=300, h=200):
    y, n, m = np.linspace(0, 1, h)[:, None], clouds(w, h), clouds(w, h)
    return picture(90 + 120 * y + 60 * n, 140 + 60 * m - 40 * y, 230 - 190 * y + 30 * n)


def chart(w=300, h=200):
    im = Image.new("RGB", (w, h), "white")
    d = ImageDraw.Draw(im)
    d.line((25, 10, 25, 180, 290, 180), fill="black", width=1)
    for i, c in enumerate([(200, 40, 40), (40, 90, 200), (40, 150, 70)]):
        d.line([(25 + x * 2.5, 150 - i * 35 - 20 * np.sin(x / 12 + i)) for x in range(106)], fill=c, width=2)
    return im


def heat_map(w=300, h=200):
    """A map in colours on white of its own, with words under it."""
    im, n = Image.new("RGB", (w, h), "white"), clouds(220, 140)
    im.paste(picture(255 * n, 255 * (1 - abs(n - 0.5) * 2), 255 * (1 - n)), (40, 20))
    ImageDraw.Draw(im).text((125, 172), "Offset (km)", fill="black", font=ImageFont.load_default())
    return im


def scan(w=450, h=300):
    n = clouds(w, h) * 14
    im = picture(236 - n, 230 - n, 214 - n)
    d = ImageDraw.Draw(im)
    for i in range(12):
        d.text((20, 20 + i * 22), f"A scanned page of a made-up letter, line {i}, with its paper.", fill=(50, 45, 42))
    return im


def read(im, kind="JPEG"):
    data = io.BytesIO()
    im.save(data, kind)
    data.seek(0)
    return ImageReader(data)


target = Path(__file__).resolve().parent.parent / "testdata" / "pictures.pdf"
c = canvas.Canvas(str(target), pagesize=(595, 842), invariant=1)
c.setTitle("Pictures")
c.setFont("Times-Roman", 16)
c.drawString(50, 790, "Colours and pictures")
c.setFont("Times-Roman", 11)
for x, words, colour in [(50, "A blue link", (0, 0, 1)), (130, "red words", (1, 0, 0)), (200, "grey words", (0.4, 0.4, 0.4))]:
    c.setFillColorRGB(*colour)
    c.drawString(x, 770, words)
c.setFillColorRGB(0, 0, 0)
c.drawImage(read(photograph()), 50, 560, 240, 160)
c.drawImage(read(chart(), "PNG"), 300, 560, 240, 160)
c.drawImage(read(heat_map(), "PNG"), 50, 390, 240, 160)
c.drawImage(read(scan()), 300, 390, 240, 160)
# A photograph in a circle, one with a white panel on it, one cut in strips.
c.saveState()
ring = c.beginPath()
ring.circle(130, 300, 70)
c.clipPath(ring, stroke=0)
c.drawImage(read(photograph()), 20, 225, 240, 160)
c.restoreState()
c.drawImage(read(photograph()), 300, 220, 240, 160)
c.setFillColorRGB(1, 1, 1)
c.rect(320, 240, 140, 50, fill=1, stroke=0)
c.setFillColorRGB(0, 0, 0)
c.drawString(326, 260, "A panel on a photograph")
whole = photograph()
for i in range(8):
    c.drawImage(read(whole.crop((0, i * 25, 300, i * 25 + 25))), 50, 200 - (i + 1) * 17.5, 180, 17.5)
c.showPage()
c.setFillColorRGB(0.12, 0.14, 0.2)
c.rect(0, 0, 595, 842, fill=1, stroke=0)
c.setFillColorRGB(1, 1, 1)
c.setFont("Times-Roman", 30)
c.drawString(60, 700, "A page that is dark by itself")
c.showPage()
c.save()
print(target)
