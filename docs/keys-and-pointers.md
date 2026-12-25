# Keys and pointers

Palimpsest takes the keys and shows the mouse pointers that the programs of each
system have. Where Windows, Linux and macOS differ it follows the one it runs
on. The list in the window (F1, or Ctrl and ?) shows the keys of that system.

In the code: `app/lib/ui/keys.dart` and the shortcuts in `app/lib/ui/shell.dart`
for the window, `app/lib/ui/typing_field.dart` for the text on a page,
`app/lib/ui/pointers.dart` for the pointers. Tests: `app/test/keys_test.dart`
and `app/test/pointers_test.dart`, each once for every system.

## Keys

⌘ stands for Command, ⌥ for Option, ⌃ for Control, ⇧ for Shift.

| | Windows | Linux | macOS |
|---|---|---|---|
| Open, save, save a copy | Ctrl O, Ctrl S, Ctrl Shift S | the same | ⌘O, ⌘S, ⇧⌘S |
| Close the file, then the window | Ctrl W, Ctrl F4 | Ctrl W, Ctrl F4 | ⌘W |
| Quit | Ctrl Q, Alt F4 | Ctrl Q, Alt F4 | ⌘Q |
| Fill the screen, and back | F11 | F11 | ⌃⌘F |
| The list of keys | F1, Ctrl ? | F1, Ctrl ? | F1, ⌘? |
| Settings, search everything | Ctrl , and Ctrl K | the same | ⌘, and ⌘K |
| Sidebar | Ctrl B | Ctrl B, F9 | ⌘B, ⌃⌘S |
| A window on, back | Space, Shift Space, Page Down, Page Up | the same | the same |
| A few lines | Up, Down | the same | the same |
| Page after, page before | Right, Left, Ctrl Page Down, Ctrl Page Up | the same | →, ←, ⌥↓, ⌥↑ |
| Start and end of the file | Home, End, Ctrl Home, Ctrl End | the same | Home, End, ⌘↑, ⌘↓ |
| Go to a page | Ctrl Shift N | Ctrl L, Ctrl Shift N | ⌥⌘G, ⇧⌘N |
| Back and forward after a link | Alt Left, Alt Right | the same | ⌘[, ⌘] |
| Find, next, the one before | Ctrl F, F3, Shift F3 | the same, also Ctrl G, Ctrl Shift G | ⌘F, ⌘G, ⇧⌘G |
| Find what is selected | | | ⌘E |
| Larger, smaller | Ctrl +, Ctrl − | the same | ⌘+, ⌘− |
| Width of the window, all of a page, size on paper | Ctrl 0, Ctrl 9, Ctrl 1 | the same | ⌘0, ⌘9, ⌘1 |
| File facts | Alt Enter | Alt Enter | ⌘I |
| Undo, put back | Ctrl Z, Ctrl Y | Ctrl Z, Ctrl Shift Z | ⌘Z, ⇧⌘Z |
| Copy, cut, paste | Ctrl C, Ctrl X, Ctrl V; Ctrl Insert, Shift Delete, Shift Insert | the same | ⌘C, ⌘X, ⌘V |
| Select everything, let go | Ctrl A, Ctrl Shift A | the same | ⌘A, ⇧⌘A |
| Remove what is picked | Delete, Backspace | the same | Delete, Fn Delete |
| Its menu | Menu, Shift F10 | the same | |

While you type on a page:

| | Windows and Linux | macOS |
|---|---|---|
| Start and end of the line | Home, End | ⌘←, ⌘→, ⌃A, ⌃E |
| By words | Ctrl Left, Ctrl Right | ⌥←, ⌥→ |
| By paragraphs | Ctrl Up, Ctrl Down | ⌥↑, ⌥↓ |
| Start and end of the text | Ctrl Home, Ctrl End | ⌘↑, ⌘↓ |
| Take out a word | Ctrl Backspace, Ctrl Delete | ⌥ Delete |
| Next size of letters | Ctrl Shift >, Ctrl Shift < | ⇧⌘>, ⇧⌘< |

What holds for all of them:

- **A field has its own keys.** While words are typed in the find bar, a form or
  a question, Ctrl C, Ctrl Z, Delete and the rest are the field's and not the
  page's.
- **Keys alone go to what has them.** Space presses a button that Tab went to.
  With nothing in hand it turns the pages. The arrow keys move what is picked.
- **Escape goes one step back**: it puts back what is dragged or typed, then lets
  go of what is picked, then closes the find bar, and last leaves the full
  screen on Windows and Linux.
- **Shift** while something is dragged keeps it level or straight below, but for
  the corner of a picture, whose shape it lets go.
- Both redo keys work on every system. The hints name the one that is usual there.

There is no key for printing: Palimpsest does not print.

On a Mac every key that has a menu entry is named there too
(`app/lib/ui/menu_bar.dart`). While you type in a field, the Edit menu is the
field's: Undo, Cut, Copy, Paste and Select All go to it.

## Mouse and touchpad

| | Windows and Linux | macOS |
|---|---|---|
| Larger, smaller, about the pointer | Ctrl and the wheel, two fingers spread or drawn together | ⌘ and the wheel, two fingers spread or drawn together |
| Across a page wider than the window | Shift and the wheel, two fingers | the same |
| Back and forward after a link | the back and forward buttons of a mouse | the same |
| Open a file | drop it on the window | drop it on the window or on the Dock |
| Put a picture on a page | drop it there, while the file may be changed | the same |

## Pointers

| Over | Windows and Linux | macOS |
|---|---|---|
| Words to select or type in, also between two lines, and a text field of a form | text bar | text bar |
| What a drag moves: the edge or the grip of a block, what is picked, a picture, a drawing, a note, with Alt one line | four arrows | open hand |
| The same while it is moved | four arrows | closed hand |
| The sides, the foot and the corners of a frame, the corners of a picture | two arrows, the way they go | the system's pointers for a frame |
| A link; while editing, with Ctrl or ⌘ held | pointing hand | pointing hand |
| A page while something is to be put there; the pad for a signature | cross | cross |
| A page that a text cannot run on to | not allowed | not allowed |
| Buttons, lists, boxes to tick, highlights, suggestions, empty paper | arrow | arrow |

- What a drag began with stays until the button is let go, wherever the mouse is
  meanwhile.
- A pointer never promises what cannot be done: in a file whose owner allows no
  changes nothing looks as if it could be moved or typed in.
- The pointer follows the page. It changes when the page scrolls under a mouse
  that rests, and when Ctrl, ⌘ or Alt is pressed.
- Flutter has no pointer for "can be moved" on a Mac and shows the plain arrow
  for it; nor has it one for the corner of a frame. The Mac window
  (`app/macos/Runner/MainFlutterWindow.swift`) shows the system's own for a
  frame, on macOS 15 and later. Before that a corner has the pointer of a side.

One pointer comes from paper_clay and is not as above: the rows of the search
window (Ctrl K) show the pointing hand, though they are no links.

## Where the rules come from

Read in December 2026.

- Apple: [Pointing devices](https://developer.apple.com/design/human-interface-guidelines/pointing-devices)
  and [`NSCursor`](https://developer.apple.com/documentation/appkit/nscursor) for the
  pointers, [Mac keyboard shortcuts](https://support.apple.com/en-us/102650),
  [Preview's](https://support.apple.com/guide/preview/cpprvw0003/mac) and
  Keynote's for the keys.
- Microsoft: [Mouse and pointers](https://learn.microsoft.com/en-us/windows/win32/uxguide/inter-mouse)
  ("it is imperative not to use the hand pointer for other purposes" than links)
  and [Mouse interactions](https://learn.microsoft.com/en-us/windows/apps/develop/input/mouse-interactions);
  Word's and PowerPoint's keys for text and for things on a page.
- GNOME: [Standard keyboard shortcuts](https://developer.gnome.org/hig/reference/keyboard.html).
  KDE: its standard shortcuts (`KStandardShortcut`).
- PDF programs: Preview, Acrobat, [Evince](https://help.gnome.org/users/evince/stable/shortcuts.html.en)
  and SumatraPDF. Where they differ from each other, Palimpsest keeps what it had:
  Ctrl 0 fits the width. Ctrl 2, which does it in SumatraPDF, works too.
