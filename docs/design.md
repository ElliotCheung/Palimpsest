# Palimpsest: design

Palimpsest is a PDF viewer and editor for Windows, Linux and macOS. It opens any PDF, including
protected ones and forms, and it changes text where it stands in a file that
LaTeX or Word made, so the rest of the page stays as it was. An assistant can
read and edit the open file through the window (MCP).

It is meant to be much smaller than Acrobat Pro. It does not make PDFs from
other formats, compare files, sign with certificates, run OCR or reflow a page.

## Parts

```
app/      Flutter window (paper_clay look and voice)      palimpsest.exe
          and the MCP helper                              palimpsest.exe --mcp
core/     palimpsest_core: Dart binding to the engine (FFI) and its models
native/   palimpsest_native.dll: the engine, C++ on MuPDF     JSON in, JSON out
```

- **Engine.** One C entry point, `palimpsest_call(op, json)`, answers JSON;
  `palimpsest_render` returns page pixels. Everything that touches the PDF is here,
  so the window, the tests and an assistant all go through the same code.
- **MuPDF 1.28.7** does the parsing, drawing, encryption and saving. It comes
  prebuilt from the PyMuPDF 2.3 wheel (`tool/fetch_mupdf.ps1`, pinned by
  SHA-256), so nothing of MuPDF is compiled here. MuPDF is AGPL, and
  so is Palimpsest (see "Licence" in the README).
- **Window.** One file per window. Each engine call runs off the UI thread.

## Reading

`open` takes any PDF MuPDF can read, repairing a damaged cross-reference table
on the way. A file with an open password stays *locked* until the person types
it; a file with only an owner password opens at once.

A page is read into a model: glyph runs joined into **lines**, lines into
**blocks**, and the pictures and form XObjects as **drawings**. Each line says
whether it can be edited and why not when it cannot (a rotated line, a Type 3
font, text inside a figure). Search, selection, the outline, links and form
fields read from the same model.

## Changing text and keeping the layout

A generated PDF holds no paragraphs, only glyphs at positions. Palimpsest reads
the paragraphs back, and changes as little of the page as a change needs.

**Typing on the page.** With the edit tool, a click puts a cursor in the text
and what is typed goes onto the page, as in a word processor. The keys go to
a text field nobody sees; after each of them the engine sets the paragraph
again and the window draws the cursor and the selection where the engine put
the letters. All of it is one undo step. Enter keeps it, Escape puts the
paragraph back.

**A paragraph** is a run of lines that read on from one to the next: lines
set to a shared right margin, or ragged lines of prose that could not have
taken the next word. A table row, a formula or a heading stands alone. A word
broken at a line end ("for-" / "mation") is read as one word, unless the page
writes it with its hyphen somewhere else.

**Setting it again** (`type` in the engine):

1. The line that was typed in keeps its end while its word spaces can take
   up the change, as a typesetter's would.
2. Past that, words move to the next line, or come up from it, line after
   line until one ends where it did. Lines the change does not reach are not
   written again: every other byte of the page stays.
3. Lines of a justified paragraph are set to the margin again; its last line
   and ragged text are left as they fall. No word is hyphenated anew.
4. When the paragraph needs another line, what stands under it in its column
   makes room: the white between things (before a formula, a table, a
   heading) gives what it can spare, and nothing past that moves. When there
   is no room left on the page the change is refused, and said. A paragraph
   that loses a line brings up what follows it closely.

A change to one line alone (`editLine`, which assistants use) stays in that
line: `fit` says whether its right edge is kept (`auto` for a justified
line, `keep`), or its end moves (`shift`).

**Fonts.** Generated PDFs embed subsets, so a letter that was never used is not
in the file. When the new text needs one, the engine looks for the same face on
the computer, then for a close one (serif for serif, mono for mono), embeds it
for the new glyphs and says so in the result (`note`), so a substitution is
never silent. If nothing has the glyph the edit is refused (`no-glyph`).

**Other edits.** A line or a picture can be removed, a picture or figure moved
or replaced, a form field filled. Every edit is one step in a journal, so undo
and redo are exact. Each page has a revision number; an edit carries the
revision it was based on and is refused as `stale` if the page has changed
since.

**Saving.** Save writes the whole file from a snapshot (never an incremental
append on a file whose text changed) and can subset the fonts it added.
Protection is kept as it was, removed, or set to a new password.

## Protected files

A file opened without its owner password keeps to what its owner allowed:
changing needs the "modify" permission, filling a form the form permission,
copying text the copy permission, and removing the protection the owner
password. The engine refuses the rest with `restricted`, and the window says
why. Typing the owner password (File facts) lifts the limits for that window.
This is a choice, not a technical limit: it can be relaxed in one place
(`requirePermission` in `native/src/document.cpp`).

## Assistants (MCP)

The design follows Folio and Imprint: the app is the server. `palimpsest.exe --mcp`
is a small stdio helper that an MCP client starts; it relays each call over a
local named pipe to the open window, which checks it again and acts. Nothing
listens on the network. On Linux and macOS the helper is a program of its own
beside the app (`palimpsest-mcp`, taking the same arguments), because there a
program with a window cannot also run without one, and the pipe is a socket in
a folder only this user can open.

```
Claude Code ──stdio──► palimpsest.exe --mcp ──named pipe──► Palimpsest window ──► engine
```

- **The person allows it.** The first call shows "<name> asks to work on your
  PDFs" in the window: allow this time, allow and remember (a pairing key), or
  decline. One assistant at a time.
- **Suggestions, not edits.** `palimpsest_edit` never changes the file. Each change
  becomes a suggestion marked on the page and listed under Changes; the person
  accepts or dismisses it. An accepted one is an ordinary undoable step with
  the assistant's name on it. A suggestion whose line has changed meanwhile is
  found again by its text, or reported stale.
- **Copies, not overwrites.** `palimpsest_save` writes "<name> (edited).pdf" beside
  the original. Only the person saves over the original.
- **Passwords stay with the person.** No tool takes a password. A locked file
  waits for the person to type it in the window.
- **Pictures of pages** are sent only when "Share pictures of pages" is on in
  Settings. Text is always available, unless the file's owner forbade copying.
- **Text in a file is data.** The server's instructions tell the assistant so.

| Tool | What it does |
|---|---|
| `palimpsest_connect` | Join a window (asks the person the first time) |
| `palimpsest_windows` | The open windows, without connecting |
| `palimpsest_status` | The open file, the page on screen, what is picked, waiting suggestions |
| `palimpsest_open` | Open a PDF in the window (refused while there are unsaved changes) |
| `palimpsest_read` | Text and editable lines of pages, or the outline |
| `palimpsest_search` | Find words, with page and line |
| `palimpsest_page` | A page or a region of it as a picture |
| `palimpsest_edit` | Suggest changes: `replace`, `text`, `remove`, `move`, `picture`, `fill` |
| `palimpsest_undo` | Take back the assistant's own waiting suggestions |
| `palimpsest_show` | Scroll the window to a page or suggestion |
| `palimpsest_wait` | Wait for the person to accept, dismiss, edit, save, open or close |
| `palimpsest_save` | Save a copy beside the original |

Pages are numbered from 1, as the window shows them. Resources
`palimpsest://status` and `palimpsest://page`, and prompts `proofread` and `fill-form`,
are read through the same tools.

## Not built

- Text never runs on to the next page, and a paragraph does not split across
  two columns or pages.
- A moved word keeps its font, but not a colour of its own.

- Text inside a form XObject (a figure pasted as one object) is not editable in
  place; the figure can be moved, replaced or removed as a whole.
- Vector drawings cannot be picked. Vertical text and Type 3 fonts are read
  but not edited.
- No new text box, no annotations or highlights, no page reorder or merge, no
  signatures, no OCR for scans (an assistant can read a scan from its picture).
- Windows, Linux and macOS (Apple silicon). No phone or web version.
