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

**A line** is what stands on one baseline, read from left to right, with the
small things set against it: an index, an exponent, the bar of a root, a tall
sign. They belong to the line they touch, so a line with a formula in it is
one line. The white between two columns ends a line: a gap no wider than a
wide space is taken for a gutter when the rows above and below end or start
at it too.

Some typesetters squeeze a line with a letter spacing as wide as a space and
take it back with a kern after every letter but the last of a word. Read as
written, such a line has no spaces and runs past its margin. The spacing is
moved into the kerns when the line is read (the letters stay where they
are), and a rewrite of the line sets the letter spacing to nothing and back.
In such a line a space may be a seventh of an em: when four or more of a
line's spaces are that narrow and none is clearly wider, they are spaces and
a line may end there, where elsewhere room that narrow is taken for the
inside of something (the dots of an ellipsis).

**A paragraph** is a run of lines that read on from one to the next: lines
set to a shared right margin, or ragged lines of prose that could not have
taken the next word. A table row, a display formula or a heading stands
alone. A word broken at a line end ("for-" / "mation") is read as one word,
unless the page writes it with its hyphen somewhere else, or the word before
the hyphen has one already ("signal-to-" / "noise"). A line is as large
as most of its letters, so a few words set larger leave it in its paragraph.

Lines up to three times their size apart (double spacing) are one paragraph
when the lines around them keep the same distance; one pair alone is a
heading over its text. A column's edges are those of the lines of one size
that follow each other: a running head over a column, smaller and as wide as
the page, says nothing of how wide the column is. In a list set with first
lines out and the rest in (references), a line set out starts the next item.
A line of prose has words: the pieces of a formula, one over the other and
by chance as wide as each other, are not read on.

**A paragraph cut by the foot of a column** goes on at the head of the next:
its last line there is full, no running text of its size stands under it,
and the column to its right starts with a line that is not set in. (On a
page that does not set its paragraphs in, a full stop at the foot ends the
paragraph.) The two parts are one paragraph: a change in the first pushes
words over into the second or brings them back, each line keeps to its own
column's edges, and a new line goes under the last one, in the second
column. `split` in a page's paragraphs says how many lines stand in the
first. The move tool takes one column's part at a time.

**Setting it again** (`type` in the engine):

1. The line that was typed in keeps its end while its word spaces can take
   up the change, as a typesetter's would.
2. Past that, words move to the next line, or come up from it, line after
   line until one ends where it did. Lines the change does not reach are not
   written again: every other byte of the page stays.
3. Lines of a justified paragraph are set to the margin again; its last line
   and ragged text are left as they fall. No word is hyphenated anew, but a
   line may end after a hyphen of a word that has two or more
   ("tens-of-" / "kilometers-long"). A line filled anew has its spaces set
   anew, also when it ends at the word it ended at before.
4. When the paragraph needs another line, what stands under it in its column
   makes room: the white between things (before a formula, a table, a
   heading) gives what it can spare, and nothing past that moves. When there
   is no room left on the page the change is refused, and said: the small
   print at a page's foot and its number, alone on the lowest line, stay
   where they are. A paragraph that loses a line brings up what follows it
   closely.
5. Each piece keeps its own font, size and height on the line as it moves: an
   index stays an index. A rule drawn with a word (an underline, the bar of a
   root) moves with it.

A change to one line alone (`editLine`, which assistants use) stays in that
line: `fit` says whether its right edge is kept (`auto` for a justified
line, `keep`), or its end moves (`shift`).

**Fonts.** Generated PDFs embed subsets, so a letter that was never used is not
in the file. When the new text needs one, the engine looks for the same face on
the computer, then for a close one (serif for serif, mono for mono), embeds it
for the new glyphs and says so in the result (`note`), so a substitution is
never silent. If nothing has the glyph the edit is refused (`no-glyph`).

A font that is embedded whole can have a letter the file never used, and
then the file's list of widths does not cover it: a viewer draws it at the
file's default width, which is wrong. A letter typed in such a font is given
the width its font program draws it at, and that width is written into the
file's list, so every viewer sets it the same.

**Another font** (`style`). A stretch of a paragraph, or all of it, is set in
a font family of this computer, at another size, bold or italic, and the
paragraph is set again around it. A size alone keeps the file's own font. A
face the family does not have is refused, not imitated.

**New things** (`insertText`, `insertImage`, `place`). New text is written at
the end of the page's own content, in a font of this computer like the page's
commonest one unless a family is named, on one line or wrapped to a width. It
is then text like any other: read back as a paragraph, typed into, moved. A
picture is added the same way and can be given another box. A signature is a
picture the person drew in the window or chose from a file: the step is named
for what it is, and nothing else tells the two apart. No certificate is
involved, and the window says so where the signature is drawn.

**Moving** (`move`). Lines and pictures are moved by an offset. Lines moved
together (a paragraph) take along the rules drawn with them.

**A picture, saved** (`exportImage`). A picture of a page is written to a
file as the PDF holds it, not as the page shows it: its own pixels, whatever
size it is drawn at. A JPEG in grey or RGB is written byte for byte. Anything
else is written as a PNG, which loses nothing: grey or RGB, other colour
spaces turned to RGB, with the picture's soft mask as its transparency when
the two are of one size. A form XObject (a figure of lines and shapes) is no
picture and is refused. Nothing in the PDF changes and no step is made. It
is copying from the file, so a file whose owner does not allow copying
refuses it until the owner's password is given. In the window it is a right
click on a picture, in any tool, and a button when a picture is picked up.
No assistant's tool does it: a tool that writes a file wherever it is told
is not one to hand out.

**Other edits.** A line or a picture can be removed, a picture replaced, a
form field filled. Every edit is one step in a journal, so undo and redo are
exact, also after a save. Each page has a revision number; an edit carries the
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
- **A signature is the person's.** They draw or choose it and put it on the
  page themselves. No tool places one, and the instructions say so.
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
| `palimpsest_edit` | Suggest changes: `replace`, `text`, `paragraph`, `font`, `add`, `place`, `remove`, `move`, `resize`, `picture`, `fill` |
| `palimpsest_undo` | Take back the assistant's own waiting suggestions |
| `palimpsest_show` | Scroll the window to a page or suggestion |
| `palimpsest_wait` | Wait for the person to accept, dismiss, edit, save, open or close |
| `palimpsest_save` | Save a copy beside the original |

Pages are numbered from 1, as the window shows them. Resources
`palimpsest://status` and `palimpsest://page`, and prompts `proofread` and `fill-form`,
are read through the same tools.

## Not built

- Text never runs on to the next page: a paragraph at the foot of a full page
  takes no more lines, and one that goes on overleaf is two paragraphs. A
  paragraph is read across two columns of one page, not across three, and
  not past a figure or a table that stands in the second column's head.
- A moved word keeps its font, but not a colour of its own.

- Text inside a form XObject (a figure pasted as one object) is not editable in
  place; the figure can be moved, replaced or removed as a whole.
- Vector drawings cannot be picked. Vertical text and Type 3 fonts are read
  but not edited.
- No annotations or highlights, no page reorder or merge, no OCR for scans
  (an assistant can read a scan from its picture).
- No signing with a certificate: a signature is a picture on the page and
  proves nothing by itself. A drawn signature is not kept for the next file.
- New text is one paragraph in one font and one colour (black); a line break
  cannot be typed into it in the window.
- Bold or italic needs the font's family on this computer: a face is never
  faked by thickening or slanting.
- Windows, Linux and macOS (Apple silicon). No phone or web version.
