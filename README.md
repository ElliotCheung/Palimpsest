# Palimpsest

A PDF viewer and editor for Windows. It opens any PDF, including protected
ones and forms, and changes text where it stands in a file that LaTeX or Word
made: you type on the page itself, the paragraph is set again in its own font,
and the rest of the page stays as it was. An assistant such as Claude Code can
read and edit the open file through the window, and every change it proposes
waits for you.

A palimpsest is a page that was written on again while the first writing still
shows. The icon is that: a slip of clay and its outline in pen, a step apart.

Status: **0.2, built and tested on Linux, not yet built or run on Windows.**
See "What is tested" below. The design is in [docs/design.md](docs/design.md).

## What it does

- **View**: any PDF MuPDF reads, damaged ones repaired on the way; pages,
  contents, links, search, zoom, text selection and copy.
- **Protected files**: asks for the password of a locked file; keeps to what a
  file's owner allowed until you type the owner password; saves with the
  protection kept, removed or set anew.
- **Edit text**: click into a paragraph and type, as in Word. The paragraph
  sets itself again as you go, justified lines stay justified, and when it
  needs another line what is under it makes room. A letter the file's subset
  font lacks comes from the same or a similar font on your computer, and
  Palimpsest tells you when it did that.
- **Edit the rest**: remove a line; move, replace or remove a picture; fill a
  form. Undo and redo for all of it.
- **Assistants**: `palimpsest.exe --mcp` serves 12 tools over MCP. Changes arrive
  as suggestions you accept or dismiss, and an assistant can only save a copy.

Not in it: making PDFs from other formats, new text boxes, annotations, page
reorder or merge, signatures, OCR.

## Build (Windows)

Needs Visual Studio 2022 or newer with the C++ workload, and PowerShell 7.

```powershell
./tool/bootstrap_flutter.ps1   # once: the pinned Flutter SDK (3.47.5)
./tool/fetch_mupdf.ps1         # once: MuPDF 1.28.7, checked by SHA-256
./tool/build.ps1               # engine, tests, and the app
```

The app is then `app/build/windows/x64/runner/Release/palimpsest.exe`.

## Connect an assistant

Settings > Assistant shows the command with your own path and key. It has this
shape:

```
claude mcp add palimpsest -- "C:\path\to\palimpsest.exe" --mcp --key <key>
```

Open a PDF in Palimpsest, then ask the assistant to work on it. The first time,
the window asks whether to allow it.

## Develop on Linux

The engine and every test run on Linux; the window itself is Windows only.

```bash
python3 -m venv .venv && .venv/bin/pip install pymupdf==2.3
cmake -S native -B build/native $(tool/dev_mupdf.sh .venv/bin/python) -DCMAKE_BUILD_TYPE=Release
cmake --build build/native --parallel
(cd core && dart pub get && dart test)
(cd app && flutter pub get && flutter test)
```

`PALIMPSEST_NATIVE` names the engine library when it is somewhere else.
`PALIMPSEST_SETTINGS` names another settings file (tests use it).

## What is tested

On Linux, against the sample files in `testdata/` (pdfLaTeX, XeLaTeX with
Chinese, LibreOffice Writer, a form, AES-256 and RC4 protection, an outline
with links and a picture):

- the engine through `core/test` (open, locked and restricted files, text
  edits and their layout, fonts, pictures, forms, undo, save and protection);
- the window through `app/test` (open, password, find, select and copy, type
  into a paragraph on the page, a paragraph that grows, move and remove a
  picture, fill a form, save, close with changes, accept and dismiss an
  assistant's suggestions);
- the assistant link through `app/test/agent*` (permission, every tool, the MCP
  protocol itself).

Not tested yet:

- **Anything on Windows**: the build, the file dialogs, the named pipe between
  `palimpsest.exe --mcp` and the window, fonts found on Windows. The Windows-only
  sources compile with MinGW and link against MuPDF's Windows library, which
  is a syntax check and no more.
- Files made by Microsoft Word itself (the Word-like sample is from
  LibreOffice), large files, vertical text.
- Typing with a real keyboard and an input method (the tests set the text of
  the hidden field; Chinese input on Windows has not been tried).

## Licence

Copyright (C) 2026 Palimpsest contributors.

Palimpsest is free software: you can redistribute it and/or modify it under the
terms of the GNU Affero General Public License as published by the Free
Software Foundation, either version 3 of the License, or (at your option) any
later version. It comes with no warranty. The full text is in
[LICENSE](LICENSE).

It links MuPDF, which is under the same licence (or a commercial licence from
Artifex), so a build given to someone else comes with this source.

`third_party/json` is nlohmann/json (MIT).
