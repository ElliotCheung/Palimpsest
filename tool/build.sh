#!/usr/bin/env bash
# Linux and macOS: what tool/build.ps1 does on Windows. Builds the engine,
# checks and tests the binding (core) and the app, compiles the assistant
# helper, then builds the app with all of it inside:
#   Linux   app/build/linux/<arch>/release/bundle/palimpsest
#   macOS   app/build/macos/Build/Products/Release/Palimpsest.app
# With --package it also packs that into dist/ (a .tar.gz, or a .zip of the
# app on macOS). Both are for the kind of computer that builds them: x64 (an
# Intel Mac, on macOS) or arm64.
#
# Needs: Flutter on PATH (or FLUTTER=/path/to/flutter), CMake, a C++20
# compiler and python3. Linux also needs Flutter's own build needs
# (clang, ninja-build, pkg-config, libgtk-3-dev); macOS needs Xcode.
set -euo pipefail

skip_tests=0
skip_app=0
package=0
for arg in "$@"; do
  case "$arg" in
    --skip-tests) skip_tests=1 ;;
    --skip-app) skip_app=1 ;;
    --package) package=1 ;;
    *) echo "usage: tool/build.sh [--skip-tests] [--skip-app] [--package]" >&2; exit 2 ;;
  esac
done
if [ "$skip_app" = 1 ] && [ "$package" = 1 ]; then
  echo '--package needs the app: leave out --skip-app.' >&2
  exit 2
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
flutter="$(command -v "${FLUTTER:-flutter}" || true)"
if [ -z "$flutter" ]; then
  echo 'Flutter not found: put it on PATH, or set FLUTTER to its flutter program.' >&2
  exit 1
fi
dart="$(dirname "$flutter")/dart"
export FLUTTER_SUPPRESS_ANALYTICS=true DART_SUPPRESS_ANALYTICS=true

case "$(uname -s)" in
  Linux) os=linux; engine=libpalimpsest_native.so; helper=palimpsest-mcp ;;
  Darwin) os=macos; engine=libpalimpsest_native.dylib; helper=Palimpsest-mcp ;;
  *) echo "tool/build.sh is for Linux and macOS; on Windows run tool/build.ps1." >&2; exit 1 ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=x64 ;;
  arm64 | aarch64) arch=arm64 ;;
  *) echo "No MuPDF build is pinned for $(uname -m)." >&2; exit 1 ;;
esac

step() { printf '\n== %s\n' "$1"; }

# The engine, with MuPDF's library beside it, where the tests and the app
# look for it.
mupdf="$root/third_party/mupdf"
# Nothing, and no error, where it was not fetched yet.
find_mupdf() {
  [ ! -d "$mupdf/lib" ] ||
    find "$mupdf/lib" -maxdepth 1 \( -name 'libmupdf.so.*' -o -name 'libmupdf.dylib' \) | head -1
}
mupdf_lib="$(find_mupdf)"
if [ -z "$mupdf_lib" ] || [ ! -f "$mupdf/include/mupdf/fitz.h" ]; then
  step 'Fetch MuPDF'
  "$root/tool/fetch_mupdf.sh"
  mupdf_lib="$(find_mupdf)"
fi
step 'Engine'
cmake -S "$root/native" -B "$root/build/native" -DCMAKE_BUILD_TYPE=Release \
  "-DPALIMPSEST_MUPDF_INCLUDE=$mupdf/include" "-DPALIMPSEST_MUPDF_LIBRARY=$mupdf_lib"
cmake --build "$root/build/native" --parallel
cp -f "$mupdf_lib" "$root/build/native/"
# The tests open the engine that was just built.
export PALIMPSEST_NATIVE="$root/build/native/$engine"

step 'Binding (core)'
cd "$root/core"
"$dart" pub get
"$dart" format --output=none --set-exit-if-changed lib test
"$dart" analyze --fatal-infos
if [ "$skip_tests" = 0 ]; then "$dart" test; fi

if [ "$skip_app" = 1 ]; then exit 0; fi

step 'App'
cd "$root/app"
"$flutter" pub get
"$dart" format --output=none --set-exit-if-changed lib bin test test_screens tool
"$flutter" analyze --fatal-infos
if [ "$skip_tests" = 0 ]; then "$flutter" test; fi

# The assistant helper: a program of its own here, because a program with a
# window cannot also run without one (on Windows the app does both).
step 'Assistant helper'
mkdir -p "$root/build/helper"
"$dart" compile exe bin/palimpsest_mcp.dart -o "$root/build/helper/$helper"

step "App for $os"
# For the kind of Mac that builds it and no other: the engine is, so an app
# that started on both would open no file on the other.
if [ "$os" = macos ]; then export FLUTTER_XCODE_ARCHS="$(uname -m)"; fi
"$flutter" build "$os" --release
version="$(sed -n 's/^version: *\([0-9][0-9.]*\).*/\1/p' pubspec.yaml | head -1)"

if [ "$os" = linux ]; then
  # app/linux/CMakeLists.txt has put the engine, MuPDF and the helper in.
  bundle="$root/app/build/linux/$arch/release/bundle"
  for file in palimpsest palimpsest-mcp lib/libpalimpsest_native.so lib/libapp.so; do
    [ -e "$bundle/$file" ] || { echo "Missing from the build: $file" >&2; exit 1; }
  done
  cp -f "$root/README.md" "$bundle/README.md"
  cp -f "$root/LICENSE" "$bundle/LICENSE"
  echo "Built $bundle/palimpsest"
  if [ "$package" = 1 ]; then
    mkdir -p "$root/dist"
    archive="$root/dist/palimpsest-$version-linux-$arch.tar.gz"
    tar -czf "$archive" -C "$(dirname "$bundle")" --transform "s,^bundle,palimpsest-$version," bundle
    echo "Packed $archive"
  fi
else
  # Xcode knows nothing of the engine: put it, MuPDF and the helper into
  # the app, then sign the whole of it again (ad hoc: no Apple account).
  bundle="$root/app/build/macos/Build/Products/Release/Palimpsest.app"
  [ -d "$bundle" ] || { echo "Missing from the build: $bundle" >&2; exit 1; }
  if [ "$arch" = x64 ]; then
    # Drawn with Skia on Intel, not Impeller: docs/design.md, "Two kinds of Mac".
    plutil -replace FLTEnableImpeller -bool NO "$bundle/Contents/Info.plist"
  fi
  mkdir -p "$bundle/Contents/Frameworks"
  cp -f "$root/build/native/$engine" "$mupdf_lib" "$bundle/Contents/Frameworks/"
  cp -f "$root/build/helper/$helper" "$bundle/Contents/MacOS/$helper"
  codesign --force --sign - "$bundle/Contents/Frameworks/$engine" \
    "$bundle/Contents/Frameworks/$(basename "$mupdf_lib")" "$bundle/Contents/MacOS/$helper"
  codesign --force --deep --sign - "$bundle"
  codesign --verify --deep --strict "$bundle"
  "$root/tool/check_mac_app.sh" "$bundle"
  echo "Built $bundle"
  if [ "$package" = 1 ]; then
    mkdir -p "$root/dist"
    archive="$root/dist/Palimpsest-$version-macos-$arch.zip"
    ditto -c -k --keepParent "$bundle" "$archive"
    echo "Packed $archive"
  fi
fi
