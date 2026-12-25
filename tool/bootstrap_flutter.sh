#!/usr/bin/env bash
# Linux and macOS: the pinned Flutter SDK (the release tool/bootstrap_flutter.ps1
# pins for Windows), as Flutter's own archive, checked by SHA-256. Puts it in
# $FLUTTER_SDK_ROOT/flutter (default ~/.cache/palimpsest) and prints the
# folder to add to PATH. Where Flutter publishes no archive (Linux on arm64)
# it takes the same release from Flutter's repository, checked by its commit.
set -euo pipefail
version='3.47.9'
commit='c197ca5199e9ee5661e865596c9c07294dfab51c'
base='https://storage.googleapis.com/flutter_infra_release/releases/stable'
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    archive="linux/flutter_linux_$version-stable.tar.xz"
    sha256='25ed8c3c29d51a7353f2a944310b478af8214920639524b19c50a19e6c044c5a' ;;
  Darwin-arm64)
    archive="macos/flutter_macos_arm64_$version-stable.zip"
    sha256='6545b85938745dc5070e9faf2adf70233c1811009d87fe6d27bfcda5a04b7698' ;;
  Darwin-x86_64)
    archive="macos/flutter_macos_$version-stable.zip"
    sha256='0dc38b4038a0b002a6258696a5b327a58473c175c9e334b9f329ef7d79a4fdcd' ;;
  *) archive='' ; sha256='' ;;
esac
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
