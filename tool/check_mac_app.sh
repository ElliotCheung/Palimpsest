#!/usr/bin/env bash
# On a Mac: looks through the built app before it is packed. Every program and
# library in it has to be for this kind of Mac and no other, be made for the
# oldest macOS that the app names (LSMinimumSystemVersion), and load nothing
# that only the build machine has. The assistant helper may ask for macOS 14:
# it is Dart's own runtime with the helper in it, and Dart makes that for 14.
#   tool/check_mac_app.sh [path/to/Palimpsest.app]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:-$root/app/build/macos/Build/Products/Release/Palimpsest.app}"
kind="$(uname -m)"
oldest="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")"
bad=0
seen=0
say() { echo "${file#"$app"/}: $1" >&2; bad=1; }
while IFS= read -r -d '' file; do
  kinds="$(lipo -archs "$file" 2>/dev/null)" || continue # not a program or a library
  seen=$((seen + 1))
  [ "$kinds" = "$kind" ] || say "made for $kinds, not for $kind alone"
  needs="$(otool -l "$file" | awk '
    $1 == "cmd" { command = $2 }
    !found && ((command == "LC_BUILD_VERSION" && $1 == "minos") ||
               (command == "LC_VERSION_MIN_MACOSX" && $1 == "version")) { found = $2 }
    END { print found }')"
  most="$oldest"
  [ "${file##*/}" != Palimpsest-mcp ] || most=14.0
  if [ -z "$needs" ]; then
    say 'does not name the oldest macOS it starts on'
  elif [ "$(printf '%s\n%s\n' "$needs" "$most" | sort -V | tail -1)" != "$most" ]; then
    say "made for macOS $needs and later, not for $most"
  fi
  while IFS= read -r library; do
    case "$library" in
      /usr/lib/* | /System/* | @rpath/* | @loader_path/* | @executable_path/*) ;;
      *) say "loads $library" ;;
    esac
  done < <(otool -L "$file" | sed -n 's/^[[:space:]]\{1,\}\(.*\) (compatibility.*/\1/p')
done < <(find "$app" -type f -print0)
[ "$seen" -gt 0 ] || { echo "No program in $app" >&2; exit 1; }
[ "$bad" = 0 ] || exit 1
echo "$seen programs and libraries, all for $kind, for macOS $oldest or later (the assistant helper: 14.0)"
