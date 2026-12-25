# Palimpsest

A PDF viewer and editor for Windows, Linux and macOS. It changes text where it stands: you type on
the page itself, the paragraph is set again in its own font, and the rest of the page stays as it
was. An assistant such as Claude Code can read and edit the open file through the window, and every
change it suggests waits for you.

A palimpsest is a page that was written on again while the first writing still shows. The icon is
that: a slip of clay and its outline in pen, a step apart.

## What it does

- **Read** any PDF, protected ones and forms too: contents, bookmarks, links, search, and pages that
  turn dark in the dark theme while the file stays as it is.
- **Edit text** as in Word. The paragraph sets itself again as you type, across columns and pages,
  and links, underlines, footnotes and comments stay with their words.
- **Work with blocks.** Move, size, split and join paragraphs and pictures, and let the text of one
  block run on in another.
- **Add** text, a picture, your signature as a picture, a link, an entry in the contents.
- **Comment.** Highlight, underline, strike out, or put a note anywhere. They are the PDF's own
  comments, which other readers show too.
- **Fill forms**, save a picture as the file holds it, and set, keep or take off a password.
- **Let an assistant help.** It reads the file, takes tables, texts and pictures out of it, and
  suggests changes that you go through one after another.

[docs/guide.md](docs/guide.md) has all of it in full.

Not in it: making PDFs from other formats, drawing on a page, answering somebody's comment,
reordering or merging pages, signing with a certificate, OCR.

## Where it stands

Every version is built, tested and started on Windows, Linux and macOS by the checks on GitHub. Its
author has tried it by hand on Windows; **nobody has worked with it on a Mac yet**. Try it on a copy
of a document that matters. [docs/testing.md](docs/testing.md) says what is tested and what is not.

## Installing

The files are under [Releases](https://github.com/ElliotCheung/Palimpsest/releases).

**Windows.** Run `Palimpsest-<version>-setup.exe`. It asks for no administrator rights, installs no
driver or service, and your default PDF app stays what it is. To update, run a newer setup over it
with Palimpsest closed, then connect the assistant again (in Claude Code, `/mcp`). It is not
code-signed, so Windows will most likely show "Windows protected your PC": *More info*, then *Run
anyway*.

**Linux.** Unpack `palimpsest-<version>-linux-x64.tar.gz` and run `./install.sh` in it: Palimpsest is
then among your applications, and under *Open With* for a PDF. It asks for no administrator rights,
and `~/.local/opt/palimpsest/install.sh --remove` takes it out again. Or run `palimpsest` from the
folder and install nothing. It needs GTK 3, and on KDE `kdialog` for KDE's own file dialog.

**macOS.** Unpack `Palimpsest-<version>-macos-arm64.zip` on Apple silicon, or `-macos-x64.zip` on an
Intel Mac: *About This Mac* names a *Chip* on the first and a *Processor* on the second. It is signed
without an Apple developer account, so the first start needs *Open* from the right-click menu, or
*Open Anyway* in System Settings. On macOS 26 and later its controls float over the page on Liquid
Glass; before that they are frosted. Once it has been started, *Open With* in the Finder has it for a
PDF; your default PDF app stays what it is.

Settings, bookmarks and the assistants you set up stay when Palimpsest is removed.

## Assistants

**Settings › Assistants › Set up…** connects Claude Code, Claude Desktop, Codex, Pi or another, step
by step. [docs/assistants.md](docs/assistants.md) has the same steps in full, what to ask first, and
what to do when it does not connect. Nothing listens on the network.

## Building

```powershell
./tool/bootstrap_flutter.ps1   # Windows: the pinned Flutter, once and when its version moves
./tool/fetch_mupdf.ps1         # once: MuPDF
./tool/build.ps1               # the engine, tests and the app
```

```bash
export PATH="$(tool/bootstrap_flutter.sh):$PATH"   # Linux and macOS: the same
tool/fetch_mupdf.sh                                # once: MuPDF
tool/build.sh --package                            # the engine, tests, the app and a package in dist/
```

[docs/building.md](docs/building.md) says what has to be there first, and what differs by system.

## Read more

| | |
|---|---|
| [docs/guide.md](docs/guide.md) | Everything Palimpsest does |
| [docs/keys-and-pointers.md](docs/keys-and-pointers.md) | The keys and the mouse pointers, for each system |
| [docs/assistants.md](docs/assistants.md) | Connecting an assistant, and what it may do |
| [docs/testing.md](docs/testing.md) | What is tested, and what nobody has tried yet |
| [docs/design.md](docs/design.md) | How it is made, and why |
| [docs/building.md](docs/building.md) | Building, the setup, and working on it |
| [docs/releases](docs/releases) | What each release brought |
| [AGENTS.md](AGENTS.md) | For whoever changes the code |

## Licence

Copyright (C) 2026 Palimpsest contributors.

Palimpsest is free software: you can redistribute it and/or modify it under the terms of the GNU
Affero General Public License as published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version. It comes with no warranty. The full text is in
[LICENSE](LICENSE).

It links MuPDF, which is under the same licence (or a commercial licence from Artifex), so a build
given to someone else comes with this source. `third_party/json` is nlohmann/json (MIT).
