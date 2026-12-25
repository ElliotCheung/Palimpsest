# Palimpsest: design

Palimpsest is a PDF viewer and editor for Windows, Linux and macOS. It opens any PDF, including
protected ones and forms, and it changes text where it stands in a file that
LaTeX or Word made, so the rest of the page stays as it was. An assistant can
read and edit the open file through the window (MCP).

It is meant to be much smaller than Acrobat Pro. It does not make PDFs from
other formats, compare files, sign with certificates, run OCR, or add, remove
and reorder pages.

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
fields read from the same model. Finding, selecting and copying go by the text
as MuPDF reads it, which sees no spaces in a line that was set very tight; there
the spaces of the model are put in.

## Changing text and keeping the layout

A generated PDF holds no paragraphs, only glyphs at positions. Palimpsest reads
the paragraphs back, and changes as little of the page as a change needs.

**Typing on the page.** With the edit tool, a click puts a cursor in the text
and what is typed goes onto the page, as in a word processor. The keys go to
a text field nobody sees; after each of them the engine sets the paragraph
again and the window draws the cursor and the selection where the engine put
the letters, on whichever page that is. All of it is one undo step; while the
typing goes on, undo goes back through it by words, and then through the
steps before it. Enter makes two paragraphs of one, Backspace at the start
and Delete at the end make one of two. After Enter at the end nothing is on
the page until the next letter: that is set as the paragraph's last word and
split off, so what is under it makes room as for any other word. What an
input method is still putting together is shown beside the cursor and set
once it is done. A click elsewhere or Ctrl Enter finishes; saving does not;
Escape puts the paragraph back. Where there is no room for what was typed, the page keeps
what there was room for, and the bar under it says so.

**A line** is what stands on one baseline, read from left to right, with the
small things set against it: an index, an exponent, the bar of a root, a tall
sign. They belong to the line they touch, so a line with a formula in it is
one line. Two of them with a larger letter between (the figures of C₂H₄) are
no line of their own, however close together. The white between two columns
ends a line: a gap no wider than a wide space is taken for a gutter when the
rows above and below end or start at it too.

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
the page, says nothing of how wide the column is. A line of prose has words:
the pieces of a formula, one over the other and by chance as wide as each
other, are not read on.

The items of a list are paragraphs of their own. In a list set with first
lines out and the rest in (references), a line set out starts the next item.
Among items with numbers or marks one without may also be the second line of a
text whose first is set in. A number or a mark that stands by itself before its
item is no line of the text over or under it, and goes where its item goes.

**A paragraph cut by the foot of a column or a page** goes on at the head of
the next: its last line there is full, no running text of its size stands
under it, and the next column is like it and starts with a line that is not
set in, or no further than the lines of the paragraph are (an item's last
line). Where paragraphs are not set in, a full stop at the foot ends the
paragraph. Its parts are one paragraph, however many columns and pages it
runs over: it is picked, typed into and set again as one, a change in one
part pushes words over into the next or brings them back, and each line keeps
to its own column's edges. A page's own list of paragraphs has the part that
stands there (`split` says how many of its lines stand in the first of that
page's columns); `paragraph` tells all of it, each line with its page. Moving
and Remove take one part at a time.

**Words and blocks with one tool.** There is no tool for moving. The pointer says
which of the two a press would take: on words it is a text cursor; the edge of
the frame round their block, and the grip beside it, hold the block
([keys-and-pointers.md](keys-and-pointers.md)). What is picked as a block moves with a drag
anywhere on it, and its words are drawn where they would go, taken from the
page's own picture. It lines up with the edges and middles of the other
blocks and pictures within five pixels (not with Ctrl held), and stays on the
paper. A burst of arrow keys is one step.

**What is text and what is the page's own** (`native/src/flow.cpp`) the file
does not say either. It is read from the page and from the two on either
side: a running head stands at the same height there and says the same, a
page's number stands alone, and small print at the foot is a note or a
caption. Those stay where they are, whatever the text does, but for a note
whose mark goes to another page (see "What goes along with words"). So does a
picture at a column's head, with the text going on under it.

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
   anew, also when it ends at the word it ended at before. A space typed into
   a line that keeps its end is as wide as the others there, so many small
   changes leave a line as even as one does; before a line's spaces would get
   narrower than three fifths of their usual width, it is filled anew.
4. When the paragraph needs another line, what stands under it makes room.
   Where the text runs on (the column is full, and the next one is like it),
   the lines that find no room any more go on at the head of the next column
   or page, and so on from there; no heading is left at a foot without its
   text. Lines come back when there is room for them: at once where a
   paragraph is cut by the foot, and where the next page starts with another
   one, as soon as a page that had been full would end three lines short. How
   low the text of each page went when the file was opened is kept while it is
   open, so no page gets shorter from change to change. Lines move whole: only
   the paragraph that was changed has its lines broken anew.
5. Where the text does not run on, the white between things (before a
   formula, a table, a heading) gives what it can spare, and nothing past
   that moves; a paragraph that loses a line brings up what follows it
   closely.
6. When there is no room left, or something would have to go to another page
   that cannot (a picture between the lines, words drawn as outlines, the mark
   of a note where it is not clear which note is whose), the change is
   refused, and said, with the page where the text found no way on. No page is
   added.
7. Each piece keeps its own font, size, colour and height on the line as it
   moves: an index stays an index, and a new word typed after one is set like
   the text. On another page its font and its colour may go by other names, or
   be missing: they are looked up there, and put among that page's resources.

**What goes along with words.** A PDF ties nothing to a word. An underline is
a line drawn at some place, a link is a box over the page, and what a link
leads to is a height on a page. Which words each was meant for, the engine
reads from what stands there before a change; the change says where every one
of those letters went; and they are put there again, in the same undo step.

- **Rules** (`along.cpp`): an underline, a line through words, the bar of a
  root. One whose words come to stand in two lines, or on two pages, is drawn
  in two, and in one again when they are together again.
- **Links** (`links.cpp`): a citation, an address, an entry of the contents. A
  link over words that a line's end now parts has a box for each line, and one
  that a page's end parts is two links.
  One the person puts there (`editLinks`) is a link annotation like any other
  program's, one for a stretch over several lines, with a box for each. Only
  web and e-mail addresses can be typed, and a place in the file is a page
  with a height on it.
- **What links lead to**: places with a name, those a link or an entry of the
  outline gives outright. Each goes with the line that stood next under it, so
  a citation still finds its reference on the page before or after.
- **What a reader marked**, here or with some other program: a highlight, an underline,
  a wavy line, a strike-out, with the comment on it. One whose words come to
  stand on two pages is there twice, as a mark lies on one page only. A note
  goes with the line whose height it is at, or with the picture it is on, and
  stays when that is removed.
- **Notes at the foot** (`flow.cpp`): a note stands on the page that has its
  mark. When the mark goes over, so does the note, set in its order among those
  that are there or under a rule of its own, and the text gives it the room it
  needs. The last line of a page's notes stays where it is. Where the notes of
  a page cannot be told apart, one goes on to the next page, or their numbers
  would no longer rise, the line with the mark stays with them; when it is
  typed in and has to go, the note stays, and that is said.

Typed words belong to an underline, a link or a mark when they stand between
two of its words. Letters typed onto its first or last word belong to an
underline, not to a link or to what a reader marked. When all of its words are
taken out, it goes too, and undo brings it back.

## Contents, comments and bookmarks

Three things a person adds to a file without changing its text.

- **Contents** (`contents.cpp`, `editContents`) are the PDF's outline. The
  engine changes the entry that was asked for and its neighbours' pointers and
  counts, and nothing else of the list: what another program keeps with an
  entry (its colour, whether it is shown closed) stays. An entry is named by
  its number in the file, so that a list that changed meanwhile is not mistaken
  for the one the window shows. One that leads to a place leads just over the
  line there, and goes with it. This is a step without a page: `touched` is
  empty and `leads` says that the contents have to be read again.
- **Comments** (`comments.cpp`) are annotations: Highlight, Underline,
  StrikeOut and Text (a note) are made here, those and FreeText, drawings,
  stamps and carets are read, with the answers to them (`IRT`). What a comment
  says is changed without drawing it again, so that one from another program
  keeps its look; only a new colour draws a mark or a note anew. One that its
  maker locked is not changed. Removing one takes its answers and its window
  along, and undo brings all of it back. Making them needs the owner's
  permission for comments, which is not the one for changes.
  A note is put where it is asked for and moves by hand; the page's text is not
  read anew for any of this (`Doc::marked`).
- **Bookmarks** (`app/lib/bookmarks.dart`) are not in the PDF. Other programs
  call the contents bookmarks, and a person who wants to find a page again does
  not want to change, save and pass on the file for it. They are in
  `bookmarks.json` beside the settings, by the path of the file, and by the
  name the PDF gives itself once it was moved. The names of places in a
  protected file are page numbers: its words are not written outside it.

A comment being written is kept when the person goes on to anything else, and
before a save; Esc takes it back. Author names are written only when the person
gave one.

## One line, and what assistants ask for

A change to one line alone (`editLine`, which assistants use) stays in that
line: `fit` says whether its right edge is kept (`auto` for a justified
line, `keep`), or its end moves (`shift`). An assistant reads page by page,
so its `paragraph` and `font` are about what stands on that page (`within`);
what finds no room there still goes on to the next.

## The shape of a paragraph

A paragraph that is picked, or typed in, has a frame with handles
(`native/src/lay.cpp`). The page follows the hand, and Escape puts the shape
back as long as the handle is held. When it is let go, all of it is one undo
step.

**Its width** (`shape` with `left` or `right`). The words are shared out anew
between the edges, each in the look it had, and what follows moves up or down
or on to the next page as it does for typing. A paragraph in several columns
or pages is as wide in all of them, so one that goes on in the column beside
it gets no wider than the white between the two allows. No block gets narrower
than a few letters or leaves its page.

**Its height** (`shape` with `bottom`). The letters keep their size, so a
height is the distance between lines: pulled down, they stand further apart,
pushed up, closer, until the letters would touch. In a part that goes on
elsewhere the height says how many lines stand there, and the others go on.

**Two of one** (`split`). From a place between two words on, the text is a
paragraph of its own. It starts as this one does, or as others on the page do:
set in, or with white over it.

**One of two** (`join`). The second goes on where the first ends, on the same
line, in the shape of the first, also from one page to the next. Two of
different sizes stay two, and so does text with something beside it (the cells
of a table, a formula and its number).

**What the person decided is kept in the file.** A PDF holds no paragraphs, and
by the look of its lines alone the next reading would see others than these:
a short line in the middle of a text ends a paragraph, two that were split
read on from each other. So each piece of text of such a paragraph is marked
in the page's content:

```
/Palimpsest <</P 7311 /C 0 /W 264 /I 14 /L 13 /J true /F [0 264]>> BDC … EMC
```

with the paragraph's number, which of its parts it is, its width, how far its
first line is set in, the distance between lines, whether it is justified,
how its line reads on (`/H`, where the look of it would mislead) and the
column it was made in, which stays the page's column whatever shape the
paragraph takes. Marked content is part of PDF, and every other program
passes over it. A paragraph nobody shaped is marked only when a change nearby,
or its own, would make it read as another than it was.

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
together (a paragraph) take along the rules drawn with them, and lines and
pictures the links and marks that lie over them. A paragraph is moved on its
page, not to another.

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
form field filled. Every edit is one step in a journal, however many pages it
reaches, so undo and redo are exact, also after a save. Each page has a
revision number; an edit carries the revision it was based on and is refused
as `stale` if the page has changed since. An answer to a change names the
pages it reached (`touched`), and the window reads and draws those again.

**Saving.** Save writes the whole file from a snapshot (never an incremental
append on a file whose text changed) and can subset the fonts it added.
Protection is kept as it was, removed, or set to a new password.

### Linked blocks

The person can let the text of one block run on in another, wherever that
stands (`chain`, `unchain`). For the text the two are one paragraph then, read
and typed in like one that goes on in the next column, and its marks say so:
`/T true`, and `/C` counts on by 64 from one block to the next, so that a block
may still be cut by the foot of a column itself. A page finds the blocks before
and after its own by that number, up to six pages away.

What differs from a column is that nothing about the page says where a linked
block stands or ends. So each has its own width, and each but the last holds as
many lines as it did: a change moves words from one to the next, and only the
last grows or gets shorter and moves what is under it. Sizing a block says how
many lines it holds. The last one is as tall as the text that is left for it.
When the text gets so short that the last holds none, that block is gone, and
the note says so.

Linking two blocks that both have text moves no word: the text of the first
goes on with that of the second from then on. A new block at an empty place
takes the last lines of the first along. Text that is added with a width is
marked as a block of that width from the start.

## Protected files

A file opened without its owner password keeps to what its owner allowed:
changing needs the "modify" permission, comments the one for annotations, the
contents "modify" or "assemble", filling a form the form permission,
copying text the copy permission, and removing the protection the owner
password. The engine refuses the rest with `restricted`, and the window says
why. Typing the owner password (File facts) lifts the limits for that window.
This is a choice, not a technical limit: it can be relaxed in one place
(`requirePermission` in `native/src/document.cpp`).

## Dark pages

In the dark theme the window shows pages dark (`dark.cpp`). The page is drawn as
always and then turned, pixel by pixel, between two colours of paper_clay
(`nightSheet`, `nightInk`): in OKLab, so that a colour keeps its hue while its
lightness goes from light to dark. Doing it after the drawing keeps what lies
over something else, a highlight or a shadow, as the file means it.

Photographs must not be turned. Each picture of the page is looked at once, in
small. One that is mostly like paper is a scan or a drawing and goes dark; one
with much paper and few colours is a chart and does too; the rest stays, a
little dimmer. A figure that stands on white of its own, as a map does with its
axes, stays only as far as the figure goes, and its margin goes dark. Strips
that share an edge are judged as one. Where those pictures show is drawn a
second time, white on black through the page's own clips and masks, and the
turning leaves that part alone. White panels laid over a picture are paper again.
A page that is dark by itself is left as it is.

Nothing but the window's own drawing asks for it: the pictures of pages that an
assistant gets, exports and the file never do.

## Glass on a Mac

On macOS the pages fill the window, up under the title bar, and what is not a
page floats over them: the sidebar, the bar, menus, dialogs, the search and the
panel at the foot. On macOS 26 and later these stand on Apple's Liquid Glass,
tinted with the paper of the theme; before that they are frosted, and solid
where the person asked the system for less transparency. All of it comes from
paper_clay: `PaperWindow` is the window and `PaperFrame` the page about the open
file, with its bar and its foot. On Windows and Linux the same two lay it out
flat: `context.glass.floats` is false there, and each bar keeps its place.

How much of the pages the glass covers is `MediaQuery.paddingOf(context)`. The
viewer (`viewer.dart`) reckons with it: a page starts clear of it and scrolls
under it, its width is fitted to what the sidebar leaves, a place that is gone
to lands below the bar, and the caret is kept out from under the panel. A page
itself never stands on glass, and neither does anything drawn on one.

## What the system does with the window

paper_clay draws what is inside the window. What stands around it is each
system's own, and each does it in its runner:

| | Windows (`desktop.cpp`) | Linux (`window.cc`) | macOS (`Desktop.swift`, `MenuBar.swift`) |
|---|---|---|---|
| Title | `*name.pdf - Palimpsest` | the name and its folder in GNOME's header bar, `*name.pdf — Palimpsest` elsewhere | the name, its little picture, the dot for changes |
| Place and size | kept, on the screen that is there | the size kept; the desktop puts it | kept by AppKit |
| Files that were open | jump list | GTK's list of recent files | Open Recent, the Dock |
| Files from outside | dropped on the window | dropped on the window | the Finder, the Dock, dropped on the window |
| Shutting down with changes | the system is told and waits | | the question of the app |

`app/lib/desktop.dart` is the one place in Dart that speaks to them, over the
channel `palimpsest/window`: it says what is open, and is told what was dropped
or asked for. What a runner does not know it leaves unanswered, and the app does
without. The Mac's menu bar is a list made in Dart (`app/lib/ui/menu_bar.dart`),
so that a menu entry and a button do the same thing.

A window shows one file, and there are no tabs. A file opened from the file
manager, the Finder or the Dock gets a window of its own beside the others, or an
empty one that is there on a Mac. A PDF dropped on a window takes the place of the
one in it, after the question about its changes.

## Two kinds of Mac

Apple silicon and Intel get a download each, built and tested on a Mac of that
kind. One app for both would need the assistant helper twice, because `dart
compile exe` makes it for one kind only, and would be twice the size.
`tool/check_mac_app.sh` sees to it that nothing of the other kind is inside, so
that an Intel Mac refuses the wrong one instead of opening a window that can
read no file, and that every part is made for macOS 12, the oldest that Flutter
supports. The assistant helper is the exception: Dart makes its programs for
macOS 14.

Three things differ. The Intel app is built with an older Flutter: since 3.50
Flutter tests on no Intel Mac, so there it stays on 3.47, the line before
(`tool/flutter-intel-mac.pin`), while everything else follows the newest. The
code has to build with both, and the checks on GitHub try both. That Flutter gets
no more fixes.

Two more are inside. PyMuPDF publishes no MuPDF for Intel Macs since its
2.0, so `tool/fetch_mupdf.sh` builds the same release from Artifex's source
there, with the options of the published ones. And the Intel app draws with
Skia, Flutter's older renderer, where Apple silicon has Impeller, the newer. On
GitHub's Intel machines Impeller hangs the graphics as soon as a page is
scrolled, and Skia does not. Those machines have a virtual graphics card with a
[known fault](https://github.com/actions/runner-images/issues/14836), so an
Intel Mac on a desk may be fine with either, but no one here has one, and what
is shipped is what was seen to work.

The Intel build has an end, set by others (as of December 2026):

- macOS 26 is the last for Intel Macs.
- Flutter means to stop supporting development on Intel Macs in its newest
  release in April or May 2027, and has no date yet for building apps for them
  ([its plan](https://flutter.dev/go/macos-intel-deprecation)). It also means to
  take Skia out, in a release it has not named. The older release that is pinned
  goes on working.
- GitHub said in 2025 that its Intel machines end with the macOS 15 image, in
  fall 2027 ([post](https://github.blog/changelog/2025-09-19-github-actions-macos-13-runner-image-is-closing-down/)).
  It has added `macos-26-intel` since, and names no end for it.

## Tables

`tables.cpp` starts from what MuPDF makes out as tables and checks it. Rows with
no rule between them come from it as one, so they are parted where their cells
have as many lines on the same feet. Text over or under a table that was taken
in is trimmed. What is left has to be a table: a drawn grid or three rules allow
long cells, and with nothing drawn there have to be three rows of short ones.
Two columns of prose, a list or a formula are none.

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
- **Decided at its place.** While suggestions wait, a bar under the pages
  (`AgentReview` in paper_clay) says how many. Going through them scrolls to
  each one, outlines it, and shows what would change over Accept and Dismiss;
  the next comes by itself. It never moves the view before the person asks, and
  what they put off comes up again only with something new.
- **What it takes out is shown, not written.** `palimpsest_extract` is for the
  assistant: tables as rows, text as Markdown, the list of pictures.
  `palimpsest_give` hands the person the result, which opens beside the pages
  and is kept with the window only. Saving it is theirs. A cell that a
  spreadsheet would run as a formula is saved as text.
- **A row says where it was read.** Each has a page and the words it rests on.
  These are looked up when it is given: one that is not there is told to the
  assistant (`notFound`) and marked in the window, since a wrong figure looks
  like a right one.
- **The page says who is at it.** While the assistant reads or looks at a page
  in view, its edge glows, and a tag over the pages says what it does.
- **A signature is the person's.** They draw or choose it and put it on the
  page themselves. No tool places one, and the instructions say so.
- **Text in a file is data.** The server's instructions tell the assistant so.

| Tool | What it does |
|---|---|
| `palimpsest_connect` | Join a window (asks the person the first time) |
| `palimpsest_windows` | The open windows, without connecting |
| `palimpsest_status` | The open file, the page on screen, what is picked, waiting suggestions |
| `palimpsest_open` | Open a PDF in the window (refused while there are unsaved changes) |
| `palimpsest_read` | Text and editable lines of pages with their fields, comments and links; or the outline; or all comments |
| `palimpsest_search` | Find words, with page and line |
| `palimpsest_page` | A page or a region of it as a picture |
| `palimpsest_extract` | Tables, text as Markdown, or the pictures of pages |
| `palimpsest_give` | Hand the person a table, a text or pictures, shown beside the pages |
| `palimpsest_edit` | Suggest changes: `replace`, `text`, `paragraph`, `font`, `block`, `add`, `place`, `remove`, `move`, `resize`, `picture`, `fill`, `comment`, `uncomment`, `link`, `unlink`, `contents` |
| `palimpsest_undo` | Take back the assistant's own waiting suggestions, or what it gave |
| `palimpsest_show` | Scroll the window to a page or suggestion |
| `palimpsest_wait` | Wait for the person to accept, dismiss, edit, save, open or close |
| `palimpsest_save` | Save a copy beside the original |

Pages are numbered from 1, as the window shows them. Resources
`palimpsest://status` and `palimpsest://page`, and prompts `proofread`,
`extract`, `annotate`, `make-contents` and `fill-form`, are read through the same
tools.

## Not built

- No page is added: a text that ends on a full last page takes no more lines.
  A page before one that starts with a paragraph of its own is left up to two
  lines short.
- Text runs on past a picture only where a paragraph is cut there: a page
  that starts with one, after a page that ends with a whole paragraph, gets
  no lines from it.
- Form fields, and the boxes, drawings and stamps that a reader put on a page
  with another program, stay where they are when the words under them move.
  The page numbers printed in a list of contents are text like any other, and
  stay as they were printed.
- Words drawn as outlines do not go to another page. A note at the foot is set
  as it stands: it is not cut in two when a page has room for a part of it.
- A block gets no width of its own for each column it is cut by (linked blocks
  have theirs), an empty linked block does not stay, and a line that
  was centred is set from the left once its block is sized.
- An empty paragraph does not exist: a split needs text on both sides.
- Text inside a form XObject (a figure pasted as one object) is not editable in
  place; the figure can be moved, replaced or removed as a whole.
- Vector drawings cannot be picked. Vertical text and Type 3 fonts are read
  but not edited.
- Comments are highlights, underlines, strike-outs and notes: no text boxes or
  drawings are made here, and no answers to somebody's comment (they are shown).
  A drag marks words on one page. Assistants neither see comments nor make them.
- No page reorder or merge, no OCR for scans (an assistant can
  read a scan from its picture).
- No signing with a certificate: a signature is a picture on the page and
  proves nothing by itself. A drawn signature is not kept for the next file.
- New text is one paragraph in one font and one colour (black); a line break
  cannot be typed into it while it is new. Once it is on the page it can be
  split like any other.
- Bold or italic needs the font's family on this computer: a face is never
  faked by thickening or slanting.
- Windows, Linux and macOS (Apple silicon and Intel). No phone or web version.
