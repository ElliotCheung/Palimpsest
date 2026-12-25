# What is tested

By the checks on GitHub, on Windows (x64), Linux (x64) and macOS (Apple
silicon and Intel), against the sample files in `testdata/` (pdfLaTeX, XeLaTeX with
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
- the keys and the mouse pointers of all three systems, on each of them
  (`app/test/keys_test.dart`, `app/test/pointers_test.dart`): which pointer the app
  asks for, over what and during a drag;
- what the window tells the system and hears from it (`app/test/desktop_test.dart`):
  its title, place and full screen, the Mac's menu bar entry by entry, files that
  are dropped or opened from outside, zooming about the pointer;
- the same in the built app, as the system sees it (`tool/window_test.sh`,
  `tool/window_test.ps1`): its title, where it comes back, the full screen, files
  dragged onto it with the mouse; on Windows the taskbar's list and shutting down
  with changes; on a Mac the menu bar and a file opened as the Finder opens it;
- the assistant link through `app/test/agent*` (permission, every tool, the MCP
  protocol itself), and on Linux and macOS the socket itself
  (`core/test/agent_socket_test.dart`);
- the built app: it is started with a sample PDF and asked, through its
  assistant helper, which windows are open (`tool/smoke.sh`,
  `tool/smoke.ps1`);
- both Mac downloads also on macOS 15, started and used as above, because most
  Intel Macs cannot have macOS 26;
- on Windows, the installer: installed, started, installed over while a helper
  runs, uninstalled, nothing left behind;
- on Linux, `install.sh` of the package in a folder of its own: installed, the
  menu entry checked by the desktop's own tool, removed, nothing left behind
  (`tool/install_test.sh`).

By hand: on Linux, opening a file and typing into a paragraph with real key
presses, and the pointers over words, frames, handles and a form in the built app, as
the system names them, the window's title, size, full screen and file dialog on a
virtual screen without a desktop of its own; on Windows, the author tried what is new in 0.2.0 with an installer
that the Windows check built. What is new since then the tests try with simulated
mouse and keys, on the made-up samples.

Not tested yet:

- **Use by a person on macOS, and more than a first try on Windows.** The
  checks start the app there and talk to it; on macOS pictures of the window
  were looked at (macOS 26, light and dark), and nobody has worked in it. GitHub's
  Intel Macs have an Intel processor but virtual graphics: no Intel Mac on a
  desk has run it.
- **The full screen on an Intel Mac with macOS 26.** On GitHub's, the Dock hangs
  once an app with an icon of its own has started, and it is the Dock that fills
  the screen. On the Intel Mac with macOS 15 the same app fills it.
- **How a pointer looks.** The tests know which one Palimpsest asks the system for,
  not what is seen. On a Mac those for the edges of a frame are asked for by
  code of our own, which nobody has seen at work.
- **A real Mac keyboard.** A Mac's own text system turns keys such as ⌘← into what is
  to be done; the tests send what it would say.
- The open and save dialogs on Windows and macOS (no test opens one), and fonts
  found there.
- **A touchpad's two fingers and a mouse's side buttons.** The tests send what the
  system would say.
- Files made by Microsoft Word itself (the Word-like sample is from
  LibreOffice), large files, vertical text.
- Typing with an input method (Chinese input has not been tried anywhere).
