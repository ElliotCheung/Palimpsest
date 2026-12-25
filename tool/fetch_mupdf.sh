#!/usr/bin/env bash
# Fetches MuPDF 1.28.7, prebuilt, into third_party/mupdf on Linux and macOS:
#   lib/libmupdf.so.28.7 (Linux) or lib/libmupdf.dylib (macOS): linked by
#       the engine and shipped beside it
#   include/                MuPDF's headers
# It comes from the PyMuPDF 2.3 wheel on PyPI, which Artifex (MuPDF's maker)
# publishes: the same release tool/fetch_mupdf.ps1 pins for Windows. The
# download is checked against the SHA-256 below and refused if it differs.
# MuPDF is under the GNU AGPL 3.0: see "Licence" in README.md.
#
# There is no such wheel for Intel Macs any more (the last held 1.28.2). There
# it takes Artifex's source release of the same 1.28.7, checked the same way,
# and builds the library with the options the wheels are built with. That takes
# some minutes, once.
#
#   tool/fetch_mupdf.sh [--force]
#
# Needs curl and python3 (to unpack; nothing of the wheel is run), and Xcode on
# an Intel Mac.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
base="https://files.pythonhosted.org/packages"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    name="pymupdf-2.3-cp311-abi3-manylinux_2_28_x86_64.whl"
    url="$base/24/e7/c3361ddaba40c6608403908a8c722562966af08dbdce85d4fbdde981c21c/$name"
    sha256="2750f14124e11712b714b13a1c51ed6c501901749179587f460149c0ff3f6e22"
    library="libmupdf.so.28.7" ;;
  Linux-aarch64)
    name="pymupdf-2.3-cp311-abi3-manylinux_2_28_aarch64.whl"
    url="$base/da/c2/d5043cbf6087b151aac329b40223f71bcf897ee6f30d93a58353a80d45f4/$name"
    sha256="5044773c007da38aa8060570145ce93623fcf332fc63cf3dc3484b3d30570d67"
    library="libmupdf.so.28.7" ;;
  Darwin-arm64)
    name="pymupdf-2.3-cp311-abi3-macosx_11_0_arm64.whl"
    url="$base/fb/40/10f76e4c6696d60c53d2b272471652d3ee7cb81f1a2879fbfdc4e03d62c0/$name"
    sha256="95bab182464023035ad5cefa78b467fa53c296161e928c278645f0badc12bfae"
    library="libmupdf.dylib" ;;
  Darwin-x86_64)
    name="mupdf-1.28.7-source.tar.gz"
    url="https://github.com/ArtifexSoftware/mupdf-downloads/releases/download/1.28.7/$name"
    sha256="4052527c5064dc15033f8c2d842665afd409be520c9f52945ef703e5dec9d3ea"
    library="libmupdf.dylib" ;;
  *)
    echo "There is no MuPDF pinned for $(uname -s) on $(uname -m)." >&2
    exit 1 ;;
esac
out="$root/third_party/mupdf"
stamp="$out/version.txt"
if [ "${1:-}" != "--force" ] && [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$sha256" ]; then
  echo "MuPDF is already in $out"
  exit 0
fi
sum() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
work="$root/build/mupdf"
mkdir -p "$work"
archive="$work/$name"
if [ ! -f "$archive" ] || [ "$(sum "$archive")" != "$sha256" ]; then
  echo "Downloading $name"
  curl --fail --silent --show-error --location --retry 3 --output "$archive" "$url"
fi
if [ "$(sum "$archive")" != "$sha256" ]; then
  echo "The download does not match the pinned SHA-256; nothing was unpacked." >&2
  exit 1
fi
rm -rf "${work:?}/unpacked"
mkdir -p "$work/unpacked"
case "$name" in
  *.whl)
    # Only the library and the headers are taken out of the archive.
    python3 -I - "$archive" "$work/unpacked" "$library" <<'PY'
import sys, zipfile
archive, out, library = sys.argv[1:4]
with zipfile.ZipFile(archive) as wheel:
    wanted = [n for n in wheel.namelist()
              if n == "pymupdf/" + library or n.startswith("pymupdf/mupdf-devel/include/")]
    if "pymupdf/" + library not in wanted:
        sys.exit("The archive holds no " + library)
    wheel.extractall(out, wanted)
PY
    include="$work/unpacked/pymupdf/mupdf-devel/include"
    built="$work/unpacked/pymupdf/$library" ;;
  *.tar.gz)
    tar -xzf "$archive" -C "$work/unpacked" --strip-components 1
    echo "Building MuPDF from its source"
    # As PyMuPDF's setup.py builds it, for the oldest macOS the app starts on
    # (native/CMakeLists.txt), and without the OpenSSL that Homebrew may have
    # put on this Mac and on no other.
    if ! MACOSX_DEPLOYMENT_TARGET=12.0 make -C "$work/unpacked" -j "$(sysctl -n hw.ncpu)" libs \
      build=release shared=yes OUT=build/shared tesseract=yes barcode=yes \
      XCFLAGS=-DTOFU_CJK_EXT HAVE_LIBCRYPTO=no > "$work/build.log" 2>&1; then
      tail -40 "$work/build.log" >&2
      echo "MuPDF did not build; all of it is in $work/build.log" >&2
      exit 1
    fi
    include="$work/unpacked/include"
    built="$work/unpacked/build/shared/$library" ;;
esac
rm -rf "${out:?}"
mkdir -p "$out/lib"
mv "$include" "$out/include"
mv "$built" "$out/lib/$library"
chmod 755 "$out/lib/$library"
rm -rf "${work:?}/unpacked"
if [ "$(uname -s)" = "Darwin" ]; then
  # The library names itself by the folder it was built in. Give it a name
  # that is looked up beside whatever loads it, and sign it again, because
  # changing the name undoes its signature.
  install_name_tool -id "@rpath/$library" "$out/lib/$library"
  codesign --force --sign - "$out/lib/$library"
fi
[ -f "$out/include/mupdf/fitz.h" ] || { echo "MuPDF's headers are missing after unpacking." >&2; exit 1; }
printf '%s' "$sha256" > "$stamp"
echo "MuPDF 1.28.7 is in $out"
