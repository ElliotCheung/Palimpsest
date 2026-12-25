#!/bin/sh
# Puts Palimpsest in the app menu of the person who runs this, and under "Open
# with" for PDF files. It needs no administrator rights, and the program that
# opens PDF files by default stays the one it is.
#
#   ./install.sh            install, or update what is installed
#   ./install.sh --remove   take it out again
#
# The program goes to ~/.local/opt/palimpsest. Settings, bookmarks and the
# assistants that were set up are elsewhere (~/.config/palimpsest) and stay.
set -eu
id=org.palimpsest.palimpsest
here="$(cd "$(dirname "$0")" && pwd -P)"
share="${XDG_DATA_HOME:-$HOME/.local/share}"
program="$HOME/.local/opt/palimpsest"
command="$HOME/.local/bin/palimpsest"

# The menus and the file managers read these lists again. Not every desktop
# has both programs, and most notice by themselves.
refresh() {
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q "$share/applications" || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -t -f "$share/icons/hicolor" 2>/dev/null || true
  fi
}

# Whether it is the link that an install made.
ours() { [ -L "$1" ] && [ "$(readlink "$1")" = "$program/palimpsest" ]; }

# Only what an install put there: a folder that is not Palimpsest's own stays.
remove() {
  rm -f "$share/applications/$id.desktop" "$share/metainfo/$id.metainfo.xml"
  for icon in "$share"/icons/hicolor/*/apps/"$id.png"; do rm -f "$icon"; done
  if ours "$command"; then rm -f "$command"; fi
  if [ -x "$program/palimpsest" ] && [ -f "$program/install.sh" ]; then rm -rf "$program"; fi
}

case "${1:-}" in
  --remove)
    remove
    refresh
    echo 'Palimpsest is out of the app menu. Your settings and bookmarks are still there.'
    exit ;;
  '') ;;
  *) echo 'usage: install.sh [--remove]' >&2; exit 2 ;;
esac

if [ ! -x "$here/palimpsest" ] || [ ! -d "$here/share" ]; then
  echo 'Run this from the folder that Palimpsest was unpacked to.' >&2
  exit 1
fi
if [ "$here" = "$program" ]; then
  echo 'This copy is the one that is installed. Run install.sh from a newer one to update it.' >&2
  exit 1
fi
if [ -e "$program" ] && [ ! -f "$program/install.sh" ]; then
  echo "$program is there already and is not Palimpsest's. Nothing was changed." >&2
  exit 1
fi

# Copied whole beside the old one first, so that an update that stops half way
# leaves the old one as it was.
mkdir -p "$(dirname "$program")" "$(dirname "$command")" "$share/applications" "$share/metainfo"
rm -rf "$program.new"
cp -R "$here" "$program.new"
remove
mv "$program.new" "$program"
if [ -e "$command" ] || [ -L "$command" ]; then
  echo "$command is there already and is not this one's. It stays as it is."
else
  ln -s "$program/palimpsest" "$command"
fi
# The menu has no use for a program that is only on the PATH of a terminal.
sed "s|^Exec=palimpsest |Exec=\"$program/palimpsest\" |" "$here/share/applications/$id.desktop" \
  >"$share/applications/$id.desktop"
cp "$here/share/metainfo/$id.metainfo.xml" "$share/metainfo/"
for icon in "$here"/share/icons/hicolor/*/apps/"$id.png"; do
  size="$(basename "$(dirname "$(dirname "$icon")")")"
  mkdir -p "$share/icons/hicolor/$size/apps"
  cp "$icon" "$share/icons/hicolor/$size/apps/"
done
refresh
echo 'Palimpsest is in your app menu. To take it out: ~/.local/opt/palimpsest/install.sh --remove'
