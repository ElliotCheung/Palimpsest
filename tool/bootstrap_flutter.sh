#!/usr/bin/env bash
# Linux and macOS: the pinned Flutter SDK (the release tool/bootstrap_flutter.ps1
# pins for Windows), as Flutter's own archive, checked by SHA-256. Puts it in
# $FLUTTER_SDK_ROOT/flutter (default ~/.cache/palimpsest) and prints the
# folder to add to PATH. Where Flutter publishes no archive (Linux on arm64)
# it takes the same release from Flutter's repository, checked by its commit.
set -euo pipefail
version='3.47.5'
commit='6a19cca56475dbfba1478ee68d7bd0c2ef891da1'
base='https://storage.googleapis.com/flutter_infra_release/releases/stable'
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    archive="linux/flutter_linux_$version-stable.tar.xz"
    sha256='2132e990f236f8d22e7c6314b29a191a95b10d7cbcfec9b4e2e303d996652cbb' ;;
  Darwin-arm64)
    archive="macos/flutter_macos_arm64_$version-stable.zip"
    sha256='d4dd908b5f8f65515831b6d68ae33307a813f2b68947dded7a1994ee5ea7cead' ;;
  Darwin-x86_64)
    archive="macos/flutter_macos_$version-stable.zip"
    sha256='a7893bb0feecd8bd066f4f7e850356f896a6fc3b862e6c506d21c76691a66b72' ;;
  *) archive='' ; sha256='' ;;
esac
home="${FLUTTER_SDK_ROOT:-$HOME/.cache/palimpsest}"
sdk="$home/flutter"
export FLUTTER_SUPPRESS_ANALYTICS=true DART_SUPPRESS_ANALYTICS=true

if [ ! -x "$sdk/bin/flutter" ]; then
  if [ -e "$sdk" ]; then
    echo "$sdk is there but holds no Flutter; move it away and run this again." >&2
    exit 1
  fi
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
    case "$file" in
      *.tar.xz) tar -xJf "$file" -C "$home" ;;
      *) unzip -q "$file" -d "$home" ;;
    esac
  else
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
