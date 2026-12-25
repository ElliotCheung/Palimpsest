# Palimpsest

A PDF viewer and editor for Windows, Linux and macOS. It opens any PDF, including protected
ones and forms, and changes text where it stands in a file that LaTeX or Word
made: you type on the page itself, the paragraph is set again in its own font,
and the rest of the page stays as it was. An assistant such as Claude Code can
read and edit the open file through the window, and every change it proposes
waits for you.

A palimpsest is a page that was written on again while the first writing still
shows. The icon is that: a slip of clay and its outline in pen, a step apart.

Status: **0.2.1. GitHub's build machines build it, run its tests and start it on
Windows, Linux and macOS. Its author has tried 0.2.0 by hand on Windows; nobody
has used it on macOS yet.**
See "What is tested" below. The design is in [docs/design.md](docs/design.md).

## What it does

- **View**: any PDF MuPDF reads, damaged ones repaired on the way; pages,
  contents, links, search, zoom, text selection and copy.
- **Dark pages**: in the dark theme pages turn dark too, with light words on
  dark paper. Other colours keep their hue, scans and charts go dark with the
  page, and photographs and maps keep their colours. Only the window shows it:
  the file, what you save and what you export stay as they are. The sun beside
  the zoom, or Ctrl+Shift+L, shows pages in their own colours.
- **Contents**: the file's own outline beside the pages, with the entry you
  are at marked. Add a place to it, by the heading you selected or the line at
  the top of the window; rename, move, nest and remove entries. It is the PDF's
  outline, so other readers show what you made.
- **Bookmarks**: Ctrl+D bookmarks the page, a right click any place on it. They
  are yours: kept beside the settings on your computer and not in the file, so
  a file nobody may change can have them too.
- **Comments**: highlight, underline or strike out what you selected, or take a
  marker from Comment above the pages and drag over one stretch after another;
  put a note anywhere, and write what you think of it. All of them are listed
  beside the pages, with those other people made and the answers to them. They
  are the PDF's own annotations, which other readers show and change too. Your
  name goes on them only if you give one in Settings.
- **Protected files**: asks for the password of a locked file; keeps to what a
  file's owner allowed until you type the owner password; saves with the
  protection kept, removed or set anew.
- **Edit text**: click into a paragraph and type, as in Word. The paragraph
  sets itself again as you go, justified lines stay justified, and when it
  needs another line what is under it makes room. A paragraph with indices,
  exponents or a formula in its lines is set again like any other, and so is
  double-spaced text; the items of a list are paragraphs of their own. A
  letter the file's subset font lacks comes from the same or a similar font
  on your computer, and Palimpsest tells you when it did that.
- **Shape paragraphs**: the paragraph you type in, or pick,
  has a frame. Drag its sides to make it narrower or wider, and its foot to
  make it higher or lower: the text sets itself again inside it. Enter splits
  a paragraph at the cursor, and at its end starts another one under it; Backspace at its start or Delete at its end joins
  it with the one there, and the bar under the page has buttons for both. The
  file remembers what you made of a paragraph.
- **Text over columns and pages**: a paragraph cut by the foot of a column or
  a page is one with its rest at the head of the next. Lines that find no room
  any more go on there, and come back when there is room again; running heads
  and page numbers stay where they are, and a footnote goes to the page that
  has its mark. No page is added: where the last one is full, Palimpsest says
  so. Where pages only look like the next one of a text, the note says that
  lines went there, and "Text runs on to the next page" under Paragraph turns
  it off.
- **What belongs to words goes with them**: links such as citations,
  underlines, highlights and other comments, made here or with another reader,
  stay on their words when these move, also to another page; a note stays beside
  its line, and links and the contents still lead to the right place.
- **Fonts**: while you type, the bar under the page sets what is selected (or
  the whole paragraph) in another font family of your computer, another size,
  bold or italic.
- **Add**: new text where you click (drag to give it a width), a picture, or
  your signature, drawn with the mouse or a pen or taken from a picture of it.
  A signature goes on the page as a picture; it is not a digital certificate.
- **Blocks**: a frame shows the paragraph under the pointer. Its edge, and the
  grip beside it, hold it as a whole: a click there picks it, a drag takes it
  elsewhere, and it lines up with what else is on the page. A drag over empty
  paper picks everything it goes round, Shift and a click one more. The arrow
  keys move what is picked a point at a time, with Alt they size it, and a
  picture is sized by its corners.
- **Linked blocks**: "Continue" lets the text of a block run on in another one,
  on its page or on one of the six after it: click the block it should go on in, or
  drag out a new one where the page is empty. Each block keeps its place and
  its width, the ones before the last keep their height, and words move from
  one to the next as you type or size them. An arrow shows the way the text
  takes. The file remembers it, and you can part the blocks again.
- **Links**: Ctrl+K puts a link on what you selected, or on the block or picture
  you picked: to a web or e-mail address, to a page, or to a line you point
  at. The same key changes a link or takes it off, and while you edit, Ctrl
  and a click follows one.
- **Edit the rest**: remove a line or a paragraph; replace or remove a
  picture; fill a form. Undo and redo for all of it.
- **Save a picture**: a right click on a picture of a page, in any tool,
  saves it to a file as the PDF holds it: its own pixels, whatever size the
  page shows it at. A JPEG is written byte for byte, anything else as a PNG.
  A figure drawn with lines and shapes is not a picture and has no such
  menu. A file whose owner does not allow copying keeps its pictures.
- **Assistants**: Palimpsest serves 14 tools over MCP (`palimpsest.exe --mcp`
  on Windows, the helper `palimpsest-mcp` beside the app elsewhere), and shows on
  the page what the assistant is at. [How to set one up](docs/assistants.md).
  - It **reads** the text, the comments, the links and the contents.
  - It **extracts** tables, texts and pictures, and opens them beside the pages.
    Each row of a table says where it was read and takes you there, and one
    whose words are not on that page is marked. You copy or save them; nothing
    is written by itself.
  - It **suggests** changes to the text, the pictures, the form, comments,
    links and contents. You go through them one after another under the page,
    each at its place, and accept or dismiss. It can only save a copy.

Not in it: making PDFs from other formats, drawing on a page, answering
somebody's comment, page reorder or merge, signing with a certificate, OCR.

## Build

**Windows** needs Visual Studio 2022 or newer with the C++ workload, and
PowerShell 7.

```powershell
./tool/bootstrap_flutter.ps1   # once: the pinned Flutter SDK (3.47.5)
./tool/fetch_mupdf.ps1         # once: MuPDF 1.28.7, checked by SHA-256
./tool/build.ps1               # engine, tests, and the app
```

The app is then `app/build/windows/x64/runner/Release/palimpsest.exe`.

**Linux and macOS** need CMake, a C++20 compiler and python3. Linux also needs
what Flutter builds with (`clang ninja-build pkg-config libgtk-3-dev
liblzma-dev`); macOS needs Xcode, on Apple silicon.

```bash
export PATH="$(tool/bootstrap_flutter.sh):$PATH"   # once: the same Flutter SDK
tool/fetch_mupdf.sh                                # once: the same MuPDF, checked by SHA-256
tool/build.sh --package                            # engine, tests, helper, app, and a package in dist/
tool/smoke.sh                                      # start it and reach it through its assistant helper
```

The app is then `app/build/linux/x64/release/bundle/palimpsest` (a folder that
runs from wherever it is put; `dist/palimpsest-<version>-linux-x64.tar.gz` is
that folder packed), or `app/build/macos/Build/Products/Release/Palimpsest.app`
(`dist/Palimpsest-<version>-macos-arm64.zip`).

What differs by system:

| | Windows | Linux | macOS |
|---|---|---|---|
| Package | installer (below) | `.tar.gz` of the app folder | `.zip` of `Palimpsest.app` |
| Assistant helper | `palimpsest.exe --mcp` | `palimpsest-mcp` beside the app | `Palimpsest-mcp` inside the app |
| Open and save dialogs | the system's | `zenity`, or `kdialog` on KDE | the system's |
| Command key | Ctrl | Ctrl | ⌘ |
| Window | side by side on paper | side by side on paper | controls float over the pages on Liquid Glass (macOS 26 and later; frosted before) |
| Settings | `%LOCALAPPDATA%\Palimpsest` | `~/.config/palimpsest` | `~/Library/Application Support/Palimpsest` |

On macOS the app is signed ad hoc, with no Apple developer account, so the
first start needs *Open* from the right-click menu (or *Open Anyway* in
System Settings). There is no Intel build: MuPDF comes prebuilt for Apple
silicon only. Neither Linux nor macOS registers Palimpsest for PDF files yet.

## Installing (Windows)

`Palimpsest-<version>-setup.exe` copies Palimpsest into your own Programs
folder (`%LOCALAPPDATA%\Programs\Palimpsest`), adds **Palimpsest** to the
Start menu, and lists it under *Installed apps* so it can be uninstalled from
there. It asks for no administrator rights, because Palimpsest needs none. Two
boxes are offered, unticked: a desktop shortcut, and listing Palimpsest under
*Open with* for PDF files (your default PDF app stays what it is).

Its main use is updating. Installing a newer version over an older one
replaces every file. An open Palimpsest window has to be closed first, and
setup asks for that. The unseen `palimpsest.exe --mcp` copies that carry an
assistant's requests have no window to close, so setup ends those itself;
reconnect the assistant afterwards (in Claude Code, `/mcp`) and its host
starts a new one.

What it does not do: it installs no driver and no service, starts nothing
with Windows, and reads or writes no PDF. Settings and the assistants you set
up live in `%LOCALAPPDATA%\Palimpsest` and stay when Palimpsest is
uninstalled. A copy that was unzipped or built somewhere else is not touched.

Build it, with [Inno Setup 6](https://jrsoftware.org/isinfo.php) installed:

```powershell
pwsh -File tool/build.ps1 -Installer     # build, test, then dist\setup\Palimpsest-<version>-setup.exe
pwsh -File tool/installer.ps1            # only the setup, from the built app
pwsh -File tool/installer.ps1 -Install   # and update the installed copy, silently
pwsh -File tool/installer_test.ps1       # try it as "Palimpsest (test)", beside the installed one
```

`tool/installer.ps1` takes `-Version`, `-Source`, `-OutputDir` and `-Iscc`,
and prints the setup's path and SHA-256. Run silently, setup stops with a
message, and changes nothing, while a Palimpsest window is open.

The built app carries the Visual C++ runtime files it needs beside
`palimpsest.exe` (`tool/bundle_runtime.ps1`), because MuPDF comes prebuilt
against the shared runtime; a PC without Visual Studio can run it.

The installer is **not code-signed**. Windows will most likely show
"Windows protected your PC" when it is opened; *More info* and then *Run
anyway* continue. The build log prints the installer's SHA-256 for anyone who
wants to compare.

Every build on GitHub installs it on the build machine, starts the installed
copy, reaches it through its assistant helper, installs over it while an
unseen helper runs, and uninstalls it, and fails if anything is left behind.

## Connect an assistant

**Settings › Assistants › Set up…** goes through it step by step for Claude Code,
Claude Desktop, Codex, Pi or another, and says when the assistant is there.
**[docs/assistants.md](docs/assistants.md)** has the same steps in full, what to ask first,
and what to do when it does not connect.

An assistant that was not set up can ask too: the window then asks whether to allow it.The helper and the window find each other
through a named pipe on Windows and a socket in your own runtime folder
elsewhere; nothing listens on the network.

## Develop

`tool/build.sh --skip-app` (or `tool/build.ps1 -SkipApp`) builds the engine and
runs the binding's tests; `(cd app && flutter test)` runs the window's tests
against it, without building the app.

`PALIMPSEST_NATIVE` names the engine library when it is somewhere else.
`PALIMPSEST_SETTINGS` names another settings file (tests use it).
`PALIMPSEST_RUNTIME_DIR` names another folder for the assistant link's sockets
on Linux and macOS.

## What is tested

By the checks on GitHub, on Windows (x64), Linux (x64) and macOS (Apple
silicon), against the sample files in `testdata/` (pdfLaTeX, XeLaTeX with
Chinese, LibreOffice Writer, a form, AES-256 and RC4 protection, an outline
with links and a picture, two columns, a font with an incomplete list of
widths, a made-up journal page and a double-spaced page, a made-up book of
five pages, a list over three, a made-up paper with citations, notes and
underlined words):

- the engine through `core/test` (open, locked and restricted files, text
  edits and their layout, paragraphs with formulas, two columns and a
  paragraph that runs from one into the other, text and lists that run from
  page to page, paragraphs made narrower, higher, two of one and one of two,
  links and what they lead to, underlines, notes and a reader's marks that go
  with their words, the contents changed, comments made, read, changed and
  removed, squeezed lines, double spacing, letter widths, fonts and
  sizes, new text, pictures, their size and their saving to a file, forms,
  undo, save and protection);
- the window through `app/test` (open, password, find, select and copy, type
  into a paragraph on the page, a paragraph that grows, typing across two
  columns and from page to page, links and contents after that, size a
  paragraph by its handles, split and join paragraphs, set words in another
  size, add text, a picture and a signature, move a paragraph, move, size and
  remove a picture, save a picture to a file, highlight words and write about
  them, a note that is dragged, bookmarks, entries of the contents, fill a
  form, save, close with
  changes, accept and dismiss an assistant's suggestions);
- the assistant link through `app/test/agent*` (permission, every tool, the MCP
  protocol itself), and on Linux and macOS the socket itself
  (`core/test/agent_socket_test.dart`);
- the built app: it is started with a sample PDF and asked, through its
  assistant helper, which windows are open (`tool/smoke.sh`,
  `tool/smoke.ps1`);
- on Windows, the installer: installed, started, installed over while a helper
  runs, uninstalled, nothing left behind.

By hand: on Linux, opening a file and typing into a paragraph with real key
presses; on Windows, the author tried what is new in 0.2.0 with an installer
that the Windows check built. What is new in 0.2.1 the tests try with simulated
mouse and keys, on the made-up samples.

Not tested yet:

- **Use by a person on macOS, and more than a first try on Windows.** The
  checks start the app there and talk to it; on macOS nobody has looked at
  the window or worked in it.
- The open and save dialogs, on every system (no test opens one), and fonts
  found on Windows and macOS.
- Files made by Microsoft Word itself (the Word-like sample is from
  LibreOffice), large files, vertical text.
- Typing with an input method (Chinese input has not been tried anywhere).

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
