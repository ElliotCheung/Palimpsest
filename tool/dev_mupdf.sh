#!/usr/bin/env bash
# Linux development: MuPDF's headers and library as the PyMuPDF wheel ships
# them (the same MuPDF release tool/fetch_mupdf.ps1 pins for Windows).
# Prints the two CMake settings. Needs: pip install pymupdf==2.3
set -euo pipefail
python="${1:-python3}"
dir="$("$python" -c 'import os, pymupdf; print(os.path.dirname(pymupdf.__file__))')"
lib="$(ls "$dir"/libmupdf.so.* | head -1)"
echo "-DPALIMPSEST_MUPDF_INCLUDE=$dir/mupdf-devel/include -DPALIMPSEST_MUPDF_LIBRARY=$lib"
