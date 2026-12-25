#!/usr/bin/env bash
# Linux and macOS: starts the built app and asks the system what it sees of it,
# which no test of the Dart code can: the title and the file behind it, the
# place it comes back to, the full screen, a file that is dragged onto it with
# the mouse, and on a Mac the menu bar and a file opened as the Finder opens it.
# It takes the mouse and the screen for a minute. Run tool/build.sh first.
#   tool/window_test.sh [folder for pictures] [Palimpsest.app]
# Linux needs xdotool, xprop, openbox and Xvfb, and brings its own screen. A Mac
# needs the leave to control the computer that System Settings gives a terminal.
# Windows: tool/window_test.ps1.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
pictures="${1:-}"
[ -z "$pictures" ] || { mkdir -p "$pictures"; pictures="$(cd "$pictures" && pwd)"; }
system="$(uname -s)"
if [ "$system" = Linux ] && [ -z "${PALIMPSEST_WINDOW_INNER:-}" ]; then
  PALIMPSEST_WINDOW_INNER=1 exec xvfb-run -a -s '-screen 0 1600x1000x24' \
    dbus-run-session -- "$0" ${pictures:+"$pictures"}
fi

work="$(cd "$(mktemp -d)" && pwd -P)"
export PALIMPSEST_SETTINGS="$work/settings.json"
unset PALIMPSEST_NATIVE
cp "$root/testdata/latex.pdf" "$root/testdata/pictures.pdf" "$root/testdata/red.png" "$work/"
started=()
end() {
  # Every copy of the app was started here, and takes its settings from here.
  for one in ${started[@]+"${started[@]}"} $(copies); do kill "$one" 2>/dev/null || true; done
}
trap end EXIT
# What is not so is said, and the rest is tried all the same.
wrong=0
fail() {
  echo "NOT RIGHT: $1" >&2
  wrong=$((wrong + 1))
  shot "failed-$wrong"
}
finish() {
  if [ "$wrong" -gt 0 ]; then
    echo "$wrong of these are not right." >&2
    exit 1
  fi
  echo "$1"
  exit 0
}
# wait_for <seconds> <what> <command…>: until it is so. A Mac at GitHub can be
# slow, and gets three times as long.
patience=1
if [ "$system" = Darwin ]; then patience=3; fi
wait_for() {
  local until=$((SECONDS + $1 * patience)) what="$2"
  shift 2
  while [ "$SECONDS" -le "$until" ]; do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 0.2
  done
  fail "$what. The window says: $(title 2>&1 || true)"
}
is() { [ "$("$1")" = "$2" ]; }

if [ "$system" = Linux ]; then
  case "$(uname -m)" in x86_64 | amd64) arch=x64 ;; *) arch=arm64 ;; esac
  program="$root/app/build/linux/$arch/release/bundle/palimpsest"
  # shellcheck disable=SC2046
  cc -o "$work/drag_file" "$root/tool/drag_file.c" $(pkg-config --cflags --libs gtk+-3.0)
  openbox >/dev/null 2>&1 &
  started+=($!)
  copies() { :; }
  window() { xdotool search --onlyvisible --class org.palimpsest | tail -1; }
  title() { xprop -id "$(window)" _NET_WM_NAME | sed -E 's/^[^"]*"(.*)"$/\1/; s/\\342\\200\\224/—/'; }
  size() { xdotool getwindowgeometry --shell "$(window)" | sed -n 's/^\(WIDTH\|HEIGHT\)=//p' | paste -sd x; }
  shot() { [ -z "$pictures" ] || import -window root "$pictures/$1.png" 2>/dev/null || true; }
  open_file() {
    "$program" "$1" >>"$work/app.log" 2>&1 &
    app=$!
    started+=("$app")
  }
  # As a person closes it: by the button of its frame.
  close() {
    xdotool windowclose "$(window)"
    wait_for 10 'the app ends with its window' ended
  }
  ended() { ! kill -0 "$app" 2>/dev/null; }
  drag() {
    "$work/drag_file" "$1" 2>/dev/null &
    local hand=$! step
    sleep 0.7
    xdotool mousemove 30 30 mousedown 1
    for step in $(seq 1 20); do
      xdotool mousemove $((30 + step * 38)) $((30 + step * 23))
      sleep 0.02
    done
    sleep 0.4
    shot "over-$(basename "$1")"
    xdotool mouseup 1
    wait "$hand" || fail "The window did not take $(basename "$1")."
  }

  open_file "$work/latex.pdf"
  wait_for 30 'the title names the file' is title 'latex.pdf — Palimpsest'
  xdotool windowsize --sync "$(window)" 900 640
  sleep 1
  kept="$(size)"
  xdotool windowfocus --sync "$(window)" key F11
  wait_for 10 'F11 fills the screen' is size 1600x1000
  xdotool key Escape
  wait_for 10 'Escape leaves the full screen' is size "$kept"
  xdotool key ctrl+q
  wait_for 10 'Ctrl Q ends it' ended
  open_file "$work/latex.pdf"
  wait_for 30 'it opens again' is title 'latex.pdf — Palimpsest'
  wait_for 5 "it has the size it had, $kept" is size "$kept"
  drag "$work/pictures.pdf"
  wait_for 10 'a PDF dropped on it is open' is title 'pictures.pdf — Palimpsest'
  drag "$work/red.png"
  wait_for 10 'a picture dropped on a page is a change' is title '*pictures.pdf — Palimpsest'
  shot dropped
  finish 'Title, size, full screen and dropped files are right.'
fi

app="${2:-$root/app/build/macos/Build/Products/Release/Palimpsest.app}"
swiftc -O -o "$work/drag_file" "$root/tool/drag_file.swift"
copies() { pgrep -f "$app/Contents/MacOS/Palimpsest( |\$)" || true; }
newest() { pgrep -n -f "$app/Contents/MacOS/Palimpsest( |\$)"; }
# ask <what of the app>: System Events answers for the copy started last.
ask() {
  osascript -e "tell application \"System Events\" to tell (first process whose unix id is $(newest)) to $1"
}
title() { ask 'get name of window 1'; }
behind() { ask 'get value of attribute "AXDocument" of window 1'; }
frame() { ask 'get {position, size} of window 1' | tr -d ' '; }
menus() { ask 'get name of every menu bar item of menu bar 1'; }
entries() { ask "get name of every menu item of menu 1 of menu bar item \"$1\" of menu bar 1"; }
mark() { ask "get value of attribute \"AXMenuItemMarkChar\" of menu item \"$2\" of menu 1 of menu bar item \"$1\" of menu bar 1"; }
marked() { [ "$(mark "$1" "$2")" != 'missing value' ]; }
choose() { ask "click menu item \"$2\" of menu 1 of menu bar item \"$1\" of menu bar 1" >/dev/null; }
edited() { [ "$(ask 'get value of attribute "AXEdited" of (first button of window 1 whose subrole is "AXCloseButton")')" = true ]; }
# The full screen brings a second window along, for the title bar above it.
full() { ask 'get value of attribute "AXFullScreen" of every window' | grep -q true; }
not_full() { ask 'get value of attribute "AXFullScreen" of every window' | grep -v true | grep -q false; }
count() { copies | wc -l | tr -d ' '; }
shot() { [ -z "$pictures" ] || screencapture -x "$pictures/$1.png" || true; }

open -n -a "$app" --env "PALIMPSEST_SETTINGS=$PALIMPSEST_SETTINGS" "$work/latex.pdf"
wait_for 60 'a file opened as the Finder does it is in the window' is title latex.pdf
echo "title: $(title)"
echo "the file behind it: $(behind)"
echo "menu bar: $(menus)"
for one in Palimpsest File Edit View Tools Go Window Help; do echo "  $one: $(entries "$one")"; done
[ "$(menus)" = 'Apple, Palimpsest, File, Edit, View, Tools, Go, Window, Help' ] || fail 'The menu bar is not whole.'
case "$(behind)" in */latex.pdf) ;; *) fail 'The title bar does not know the file.' ;; esac
shot menu-bar

# An entry of the menu bar does what the button in the window does, and the
# window's answer comes back as its tick.
marked Tools 'Edit Text and Pictures' && fail 'It says it is editing before it is.'
choose Tools 'Edit Text and Pictures'
wait_for 10 'the Tools menu switches to editing' marked Tools 'Edit Text and Pictures'

# Another file from the Finder gets a copy of its own, beside this one.
first="$(frame)"
open -a "$app" "$work/pictures.pdf"
wait_for 30 'another file has a window of its own' is count 2
wait_for 30 'and is in it' is title pictures.pdf
echo "one window at $first, the next at $(frame)"
[ "$(frame)" != "$first" ] || fail 'The second window hides the first.'
shot two-files
choose Palimpsest 'Quit Palimpsest'
wait_for 10 'Quit ends that one only' is count 1

# It comes back where it was.
ask 'set position of window 1 to {100, 70}' >/dev/null
ask 'set size of window 1 to {860, 600}' >/dev/null
sleep 1
kept="$(frame)"
choose Palimpsest 'Quit Palimpsest'
wait_for 10 'Quit ends the app' is count 0
open -n -a "$app" --env "PALIMPSEST_SETTINGS=$PALIMPSEST_SETTINGS" "$work/latex.pdf"
wait_for 30 'it opens again' is title latex.pdf
wait_for 5 "it stands where it stood, $kept" is frame "$kept"
echo "place kept: $kept"
echo "Open Recent: $(ask 'get name of every menu item of menu 1 of menu item "Open Recent" of menu 1 of menu bar item "File" of menu bar 1')"

# drop <file> <what comes of it> <command…>
drop() {
  local file="$1" what="$2"
  shift 2
  if "$work/drag_file" "$work/$file" 640 400; then
    wait_for 10 "$what" "$@"
  else
    fail "The window did not take $file."
  fi
}
drop pictures.pdf 'a PDF dropped on it is open' is title pictures.pdf
drop red.png 'a picture dropped on a page is a change, and the close button says so' edited
shot dropped

if [ -n "$pictures" ]; then
  # An open menu holds the one who opened it.
  ask 'click menu bar item "File" of menu bar 1' >/dev/null 2>&1 &
  sleep 2
  shot menu-open
  osascript -e 'tell application "System Events" to key code 53' >/dev/null || true
  wait $! || true
fi

# An entry for the window does nothing while the app is not the one in front.
front() {
  ask 'set frontmost to true' && ask 'get frontmost' | grep -q true &&
    ask 'get value of attribute "AXMain" of window 1' | grep -q true
}
wait_for 30 'it comes to the front' front
# The Dock is what makes a window fill the screen. On GitHub's Intel Mac with
# macOS 26 it hangs: it waits for the system's icon service, which does not
# answer there once an app with an icon of its own has started. Nothing can fill
# the screen then. The Intel Mac with macOS 15 has no such trouble, and the
# packed app goes through all of this there.
dock() {
  osascript -e 'tell application "System Events" to tell process "Dock" to get name of every UI element of list 1' |
    grep -q Palimpsest
}
dock_hangs() {
  local until=$((SECONDS + 60))
  while [ "$SECONDS" -le "$until" ]; do
    if dock 2>/dev/null; then return 1; fi
    sleep 1
  done
}
if [ "$(uname -m) $(sw_vers -productVersion | cut -d. -f1)" = 'x86_64 26' ] && dock_hangs; then
  finish "Menu bar, Finder, place and dropped files are right. The full screen was NOT TRIED: this Mac's Dock hangs."
fi
# Last, because the window has another size then.
asked=$SECONDS
choose View 'Enter Full Screen'
wait_for 30 'View fills the screen' full
echo "the full screen came after $((SECONDS - asked)) s"
osascript -e 'tell application "System Events" to keystroke "f" using {control down, command down}'
wait_for 30 'and its key leaves it again' not_full

finish 'Menu bar, Finder, place, dropped files and full screen are right.'
