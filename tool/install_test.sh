#!/usr/bin/env bash
# Linux: tries the package's install.sh in a home of its own. It installs
# Palimpsest, checks what a desktop will read, starts the installed copy the
# way the app menu does and reaches it through its assistant helper, installs
# over it, takes it out again, and fails if anything is left behind.
#   tool/install_test.sh [folder of the built app]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
case "$(uname -m)" in x86_64 | amd64) arch=x64 ;; *) arch=arm64 ;; esac
built="${1:-$root/app/build/linux/$arch/release/bundle}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export HOME="$work/a home"
unset XDG_DATA_HOME XDG_CONFIG_HOME
mkdir -p "$HOME"
id=org.palimpsest.palimpsest
entry="$HOME/.local/share/applications/$id.desktop"

"$built/install.sh"
if command -v desktop-file-validate >/dev/null; then desktop-file-validate "$entry"; fi
for file in "$entry" "$HOME/.local/share/icons/hicolor/256x256/apps/$id.png" \
  "$HOME/.local/bin/palimpsest" "$HOME/.local/opt/palimpsest/palimpsest-mcp"; do
  [ -e "$file" ] || { echo "Not installed: $file" >&2; exit 1; }
done
program="$(sed -n 's/^Exec="\(.*\)" %f$/\1/p' "$entry")"
"$root/tool/smoke.sh" "$program"

echo 'It stays.' >"$HOME/.local/opt/note.txt"
"$built/install.sh"
"$HOME/.local/opt/palimpsest/install.sh" --remove
left="$(find "$HOME/.local" -type f -o -type l | grep -v -e '/note.txt$' -e '/mimeinfo.cache$' -e '/icon-theme.cache$' -e '/recently-used.xbel$' || true)"
[ -z "$left" ] || { echo "Left behind:" >&2; echo "$left" >&2; exit 1; }
[ -f "$HOME/.local/opt/note.txt" ] || { echo 'It took what was not its own.' >&2; exit 1; }
echo 'Installed, started from the menu entry, updated and removed; nothing is left.'
