#!/usr/bin/env bash
# Linux and macOS: the pinned Flutter SDK, as Flutter's own archive, checked by
# SHA-256. Puts it in $FLUTTER_SDK_ROOT/flutter (default ~/.cache/palimpsest)
# and prints the folder to add to PATH. Where Flutter publishes no archive
# (Linux on arm64) it takes the same release from Flutter's repository,
# checked by its commit.
#
# The pin is tool/flutter.pin, and on an Intel Mac tool/flutter-intel-mac.pin.
# FLUTTER_PIN=flutter-intel-mac takes that one on another computer, to see
# whether Palimpsest still builds with it.
set -euo pipefail
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) system=linux-x64 ;;
  Darwin-arm64) system=macos-arm64 ;;
  Darwin-x86_64) system=macos-x64 ;;
  *) system='' ;;
esac
if [ "$system" = macos-x64 ]; then own=flutter-intel-mac; else own=flutter; fi
pin="$(cd "$(dirname "$0")" && pwd)/${FLUTTER_PIN:-$own}.pin"
pinned() { sed -n "s/^$1=//p" "$pin"; }
version="$(pinned version)"
commit="$(pinned commit)"
sha256=''
if [ -n "$system" ]; then sha256="$(pinned "$system")"; fi
base='https://storage.googleapis.com/flutter_infra_release/releases/stable'
case "$system" in
  linux-x64) archive="linux/flutter_linux_$version-stable.tar.xz" ;;
  macos-arm64) archive="macos/flutter_macos_arm64_$version-stable.zip" ;;
  macos-x64) archive="macos/flutter_macos_$version-stable.zip" ;;
  *) archive='' ;;
esac
if [ -z "$version" ] || { [ -n "$archive" ] && [ -z "$sha256" ]; }; then
  echo "$pin names no Flutter for this computer." >&2
  exit 1
fi
home="${FLUTTER_SDK_ROOT:-$HOME/.cache/palimpsest}"
sdk="$home/flutter"
export FLUTTER_SUPPRESS_ANALYTICS=true DART_SUPPRESS_ANALYTICS=true

# The version of the SDK that is there, if one is. Another than the pinned one
# makes way for it, once the new archive is here and checked.
found=''
if [ -x "$sdk/bin/flutter" ]; then
  found="$(sed -n 's/.*"frameworkVersion": *"\([^"]*\)".*/\1/p' "$sdk/bin/cache/flutter.version.json" 2>/dev/null || true)"
  found="${found:-old}"
elif [ -e "$sdk" ]; then
  echo "$sdk is there but holds no Flutter; move it away and run this again." >&2
  exit 1
fi
make_way() {
  [ -n "$found" ] || return 0
  aside="$sdk-$found"
  [ ! -e "$aside" ] || aside="$aside-$(date +%Y%m%d-%H%M%S)"
  mv "$sdk" "$aside"
  echo "The Flutter that was here is now $aside. It can be deleted." >&2
}

if [ "$found" != "$version" ]; then
  mkdir -p "$home"
  if [ -n "$archive" ]; then
    file="$home/$(basename "$archive")"
    curl --fail --silent --show-error --location --retry 3 -o "$file" "$base/$archive"
    if command -v sha256sum >/dev/null; then
      got="$(sha256sum "$file" | cut -d' ' -f1)"
    else
      got="$(shasum -a 256 "$file" | cut -d' ' -f1)"
    fi
    if [ "$got" != "$sha256" ]; then
      echo "Flutter's archive does not match its pinned SHA-256; stopping." >&2
      exit 1
    fi
    make_way
    case "$file" in
      *.tar.xz) tar -xJf "$file" -C "$home" ;;
      *) unzip -q "$file" -d "$home" ;;
    esac
  else
    make_way
    git clone --quiet --depth 1 --branch "$version" https://github.com/flutter/flutter.git "$sdk"
    if [ "$(git -C "$sdk" rev-parse HEAD)" != "$commit" ]; then
      echo "Flutter $version is not commit $commit; stopping." >&2
      exit 1
    fi
  fi
fi
# The SDK is a git checkout that another account may own; trust it for this
# call only (no global git config change).
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*' \
  "$sdk/bin/flutter" --version >&2
echo "$sdk/bin"
