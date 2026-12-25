#!/usr/bin/env bash
# On a Mac: opens the built app on the files in testdata/, uses it by hand
# (paper_clay's tool/mac_pointer.swift clicks and scrolls) and takes a picture
# of each state. Glass is drawn by macOS, so test_screens/ cannot show it.
# Run tool/build.sh first.
#
#   tool/mac_pictures.sh <folder for the pictures>
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:?name a folder for the pictures}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
program="$root/app/build/macos/Build/Products/Release/Palimpsest.app/Contents/MacOS/Palimpsest"
[ -x "$program" ] || { echo "Not built: $program" >&2; exit 1; }
work="$(mktemp -d)"
clay="$(python3 - "$root/app/.dart_tool/package_config.json" <<'P'
import json, os, sys, urllib.parse
config = sys.argv[1]
for package in json.load(open(config))["packages"]:
    if package["name"] == "paper_clay":
        at = urllib.parse.urlparse(package["rootUri"])
        path = urllib.parse.unquote(at.path)
        print(path if at.scheme else os.path.join(os.path.dirname(config), path))
P
)"
swiftc -O -o "$work/pointer" "$clay/tool/mac_pointer.swift"
"$work/pointer" screen 1920 1080 || true
unset PALIMPSEST_NATIVE

pid= wide= high=
trap 'kill "$pid" 2>/dev/null || true' EXIT
# start <theme> [file in testdata]
start() {
  export PALIMPSEST_SETTINGS="$work/$1/settings.json"
  mkdir -p "$work/$1"
  echo "{\"theme\": \"$1\"}" >"$PALIMPSEST_SETTINGS"
  local file=()
  if [ -n "${2:-}" ]; then cp "$root/testdata/$2" "$work/$2"; file=("$work/$2"); fi
  "$program" ${file[@]+"${file[@]}"} >>"$out/app.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 40); do
    "$work/pointer" window "$pid" >/dev/null 2>&1 && break
    sleep 0.5
  done
  # The window comes back in the size it had, whichever that was.
  osascript -e "tell application \"System Events\" to tell (first process whose unix id is $pid)
    set frontmost to true
    set position of window 1 to {120, 60}
    set size of window 1 to {1280, 800}
  end tell" >/dev/null 2>&1 || true
  sleep 3
  read -r _ _ _ wide high < <("$work/pointer" window "$pid")
}
stop() {
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}
shot() {
  local id
  id="$("$work/pointer" window "$pid" | cut -d' ' -f1)"
  screencapture -x -o -l"$id" "$out/$1.png"
  echo "took $1 ($wide x $high)"
}
click() { "$work/pointer" click "$pid" "$1" "$2"; sleep "${3:-0.6}"; }
scroll() {
  for _ in $(seq 1 "$1"); do
    "$work/pointer" scroll "$pid" $((wide / 2 + 130)) $((high / 2)) -5
  done
  sleep 1
}
# The dark theme has one button more beside it.
larger() {
  local x=$((wide - 277))
  [ "$theme" = dark ] && x=$((x - 32))
  for _ in $(seq 1 "$1"); do click "$x" 26 0.4; done
  sleep 1
}

for theme in light dark; do
  start "$theme"; shot "$theme-1-start"; stop
  start "$theme" pages.pdf; scroll 8; shot "$theme-2-reading"; stop
  start "$theme" pictures.pdf; larger 2; scroll 4; shot "$theme-3-pictures"
  click 246 30; shot "$theme-4-no-sidebar"; stop
  start "$theme" latex.pdf
  click 395 26                                        # Edit
  click $((wide / 2 + 136)) $((high * 2 / 3)) 1.2     # a paragraph
  shot "$theme-5-editing"
  click $((wide - 134)) 26 1; shot "$theme-6-menu"
  click $((wide / 2)) $((high / 3)) 0.6               # closes it
  click $((wide - 197)) 26 1; shot "$theme-7-find"
  click 80 $((high - 34)) 1.2; shot "$theme-8-settings"
  stop
done
