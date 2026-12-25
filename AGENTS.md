# Palimpsest: guide for agents and contributors

How to work on Palimpsest's code, for a person or a coding assistant. What Palimpsest
is and why it is built this way: [docs/design.md](docs/design.md).

This file is not for an assistant that edits a PDF with Palimpsest over MCP: the
server's own instructions (`app/lib/agent/contract.dart`) are the guide for
that work.

## Layout

| Part | Where | Notes |
|---|---|---|
| Engine | `native/src/` | C++20 on MuPDF. One entry, `palimpsest_call(op, json)`; `api.cpp` lists every op and error code |
| Binding | `core/` | `palimpsest_core`: FFI and the models. Pure Dart, no Flutter |
| Window | `app/lib/` | `session.dart` is the open file; `ui/` the pages; `agent/` the MCP server |
| Samples | `testdata/` | Made-up files only. Never add a real document |

## Rules that keep it honest

- **The engine decides.** Whether an edit is possible, permitted or stale is
  answered in `native/`, never again in Dart. The window and the assistant link
  only pass the answer on.
- **A change moves as little as it can.** Typing sets its paragraph again
  (`native/src/para.cpp`), and so does another shape, a split or a join
  (`lay.cpp`); lines the change does not reach are not rewritten, and what
  follows only makes room, whole lines at a time, from page to page where the
  text runs on (`flow.cpp`). What cannot be done cleanly is refused and said,
  not approximated.
- **What belongs to words goes with them.** A change says where each letter went
  (`Anew` and `Flow` in `para.h`), and the rules drawn with them (`along.cpp`),
  the links, what those lead to and a reader's marks (`links.cpp`) and the
  notes at the foot (`flow.cpp`) go by that. A new kind of change has to say it
  too, and nothing is left behind without a word.
- **What the person made of a paragraph is in the file** (the `/Palimpsest`
  marks, [docs/design.md](docs/design.md)). A change that writes text anew
  keeps the marks, and a mark wins over what the lines look like.
- **A substitution is said.** When a font, a width or a position is not exactly
  what the file had, the result carries a `note`, and the window shows it.
- **MuPDF errors travel by longjmp.** Keep C++ objects with destructors out of
  `fz_try` blocks, and keep the DLL on the shared C runtime (/MD).
- **Replies are malloc'd** and freed with `palimpsest_free`, on every path.
- **An assistant suggests; the person decides.** No tool changes the file, takes
  a password or writes over the original. Do not add one that does.
- **Protected files keep their owner's limits** unless the owner password was
  given (`requirePermission`).

## Commands

```bash
# Linux and macOS: engine, all tests, the assistant helper and the app
tool/build.sh            # --skip-app: engine and binding only; --package: also pack dist/
tool/smoke.sh            # start the built app and reach it through its helper
tool/window_test.sh      # what the system sees of its window; files dragged onto it
# The inner loop, once the engine is built
export PALIMPSEST_NATIVE=$PWD/build/native/libpalimpsest_native.so
(cd core && dart analyze --fatal-infos && dart test)
(cd app && flutter analyze --fatal-infos && flutter test)
# Screens, to look at: PNGs of the main states
(cd app && PALIMPSEST_SCREEN_OUT=/tmp/shots flutter test test_screens)
# The tests of the window in the Mac's layout, on any computer
(cd app && PALIMPSEST_TEST_GLASS=1 flutter test)
# On a Mac: pictures of the built app, with Apple's glass in them
tool/mac_pictures.sh /tmp/pictures
```

```powershell
# Windows (everything, and palimpsest.exe)
./tool/build.ps1
```

Format with `dart format lib bin test` before a commit; the checks fail on
unformatted code.

The two checks on GitHub (Windows; Linux and macOS) run on main, v* tags, pull
requests and by hand only; do not add a trigger for working branches, and read
a failed run's log before starting another. The Windows one also builds the
installer (`installer/palimpsest.iss`, `tool/installer.ps1`), installs it,
installs over it and uninstalls it.

## Releasing

A release is a `v*` tag on main. Write its notes as `docs/releases/<tag>.md`
first and set the version in `app/lib/version.dart`, `app/pubspec.yaml` and
`core/pubspec.yaml`; a test fails while the three differ. The tag's builds put
the installer and the packages on a **draft** release with those notes; a
person reads it and publishes it. The commit that gets the tag must not say
`[skip ci]`, or the tag starts no build.

## Three systems

What differs between Windows, Linux and macOS is kept in few places:

- Engine: how the two ends of the assistant connection meet, `agent_pipe.cpp`
  (Windows) and `agent_socket.cpp` (Linux and macOS), under the calls in
  `agent.cpp`; and the file dialogs, `shell_win.cpp`, `shell_linux.cpp` and
  `shell_mac.mm`. The same calls and the same JSON on all three.
- App: `app/lib/host.dart` (settings folder, the program an
  assistant host starts, opening a link). Ask it; do not test `Platform` in a
  widget. A key is written `Ctrl S` everywhere; `keyName` makes a Mac's of it,
  and where a system has another key, `app/lib/ui/keys.dart` says which.
- What the system does around the window (title, place, full screen, recent files,
  dropped files, the Mac's menu bar) goes through `app/lib/desktop.dart` to
  `app/windows/runner/desktop.cpp`, `app/linux/runner/window.cc` and
  `app/macos/Runner/Desktop.swift`. A new action gets a menu entry in
  `app/lib/ui/menu_bar.dart` too.
- A widget names no mouse pointer: it takes one from `Pointers`
  (`app/lib/ui/pointers.dart`). Flutter shows the plain arrow on a Mac for some
  that it has elsewhere. The hand is for links only. New keys and pointers go
  into docs/keys-and-pointers.md, the F1 list and the tests of both.
- The assistant helper is the app itself on Windows (`--mcp`) and
  `app/bin/palimpsest_mcp.dart`, compiled beside the app, elsewhere.
- On macOS the sidebar, the bar and the panels float over the pages on glass
  (docs/design.md, "Glass on a Mac"). Ask `context.glass.floats`, lay out for
  both, and leave the pages clear of what covers them.
- macOS cannot be built or run outside a Mac: a change there is checked by the
  GitHub job, so read its log. The job keeps pictures of the window
  (`macos-arm64-pictures`, `macos-x64-pictures`).
- Apple silicon and Intel are two builds (docs/design.md, "Two kinds of Mac").
  Each holds code for its own kind only; `tool/check_mac_app.sh` checks it.
- The Intel one has an older Flutter ([docs/building.md](docs/building.md#which-flutter)):
  use nothing of Flutter's that only the newer one has.

## Interface: paper_clay first

Palimpsest's look and its way of speaking come from the shared
[`paper_clay`](https://github.com/ElliotCheung/paper_clay) package, which Imprint, Folio, Platen,
Ember and Palimpsest all build on. Its README is the reference: the four ways in and what each holds, which piece to
use when, and how the apps speak. Build on it before building anything here.

1. **Look there first.** Before writing a widget, a dialog, a colour, a gap, a text style or a
   message surface, look for it in paper_clay: `window.dart` holds the look, the pieces and the
   window (`app/lib/ui/theme.dart` passes it on to every file here), and `assistant.dart` anything an
   assistant did, asks or proposes. If it is there, use it as it is.
2. **Do not copy and adjust.** A copy here drifts, and then there are two. If a piece is close but
   not right, change it in paper_clay, with a new optional argument that leaves the other apps as
   they were. Its public API is frozen: nothing there is renamed or removed.
3. **No raw values.** Colours come from `Tokens` and `KitTokens`, sizes from `Metrics`, text styles
   from `context.body`, `context.caption`, `context.serif(…)` and the rest. A hex colour or a bare
   `fontSize` in app code means something is missing in paper_clay.
4. **New, and only Palimpsest needs it:** build it here from those tokens, and keep it here.
5. **A second app needs it too:** move it to paper_clay, with tests and a changelog line, then
   delete the copy here.
6. **Words** follow "Voice" in the paper_clay README: plain words, a button says what it does,
   always a way back, ask only before what cannot be undone, no blame, quiet when all is well,
   honest about a guess, the owner decides.
7. **Move on purpose.** `app/pubspec.yaml` pins paper_clay to a tag. Move to a newer tag in a change of
   its own, and let `flutter pub get` write `pubspec.lock`. Do not edit the lock by hand, and do
   not vendor or fork the package to get round it.

Still Palimpsest's own, until a second app needs them: the page sheet and its marks
(`app/lib/ui/page_sheet.dart`), the unseen field that takes the keys for all sheets
(`app/lib/ui/typing_field.dart`), the dialogs in `app/lib/ui/dialogs.dart` (built on
`PaperDialog`), and the assistant pieces in `app/lib/ui/assistant.dart`, which began as Folio's.
